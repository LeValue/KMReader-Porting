import 'dart:async';

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'api.dart';
import 'models.dart';
import 'content_locks.dart';
import 'store.dart';
import 'cache.dart';
import 'media_cache.dart';
import 'browse_preferences.dart';
import 'document_cache.dart';
import 'download_notifications.dart';
import 'page_formats.dart';
import 'network_preferences.dart';
import 'client_log.dart';
import 'read_list_reading.dart';
import 'server_event.dart';
import 'komf.dart';
import '../features/reader/page_upscaler.dart';
import '../features/reader/reader_ocr.dart';
import '../features/reader/bubble_detector.dart';

class Repository extends ChangeNotifier {
  Repository({
    required this.profile,
    required this.api,
    required this.store,
    required this.directory,
    this.cacheClock = DateTime.now,
    this.backgroundTransfer = false,
  }) {
    api.readNetworkPreferences = () => NetworkPreferences.fromStore(store);
  }
  final ServerProfile profile;
  bool get offlineMetadataComplete {
    final snapshot = object(
      store.setting<dynamic>('offlineCatalogSnapshot:${profile.id}'),
    );
    return snapshot.isNotEmpty &&
        snapshot['complete'] != false &&
        snapshot['inProgress'] != true;
  }

  bool get supportsSeries => true;
  bool get supportsRemoteLists => true;
  Future<Book> resolveDocumentBook(Book book, File file) async => book;
  Future<Json?> externalDocumentPosition(Book book, File file) async => null;
  Future<Json?> refreshDocumentPosition(
    Book book, {
    bool force = false,
  }) async => null;
  bool canApplyDocumentPosition(Book book, {bool force = false}) => false;
  void keepDocumentPosition(Book book, Json offer, int? position) {}
  void externalDocumentPositionApplied(Book book, Json locator) {}
  void documentPosition(Book book, Json event) {}
  void documentBookmark(Book book, int position, {required bool present}) {}
  void documentAnnotation(
    Book book,
    Json annotation, {
    required bool present,
  }) {}
  bool canDeleteDocumentAnnotation(Book book, Json annotation) => false;
  List<Json> documentAnnotations(Book book) => const [];
  final documentAnnotationChanges = ValueNotifier(0);
  bool get prefetchDownloadCover => true;
  final KomgaApi api;
  final LocalStore store;
  ContentLocks get locks => store.contentPrivacy.forProfile(profile.id);
  Timer? _lockTimer;
  Future<void>? _lockRequest;
  final lockStatus = ValueNotifier<String>('local');
  bool get supportsLockSync =>
      !backgroundTransfer &&
      profile.source == 'komga' &&
      (profile.userId != null ||
          RegExp(r'^[a-f0-9]{64}$').hasMatch(profile.id));

  Future<void> syncLocks() {
    if (!supportsLockSync || _disposed || offline) return Future.value();
    final pending = _lockRequest;
    if (pending != null) {
      return pending.then((_) async {
        if (!_disposed &&
            locks.hasPending &&
            const {'partial', 'synced'}.contains(lockStatus.value)) {
          await syncLocks();
        }
      });
    }
    return _lockRequest = _syncLocks().whenComplete(() => _lockRequest = null);
  }

  Future<void> _syncLocks() async {
    _lockTimer?.cancel();
    const path = '/kmreader-admin/v1/me/locks';
    try {
      // Verify account identity before uploading any offline edits.
      var sent = <String, dynamic>{};
      do {
        final response = object(
          await api
              .request(
                path,
                method: sent.isEmpty ? 'GET' : 'POST',
                body: sent.isEmpty ? null : {'changes': sent},
              )
              .timeout(const Duration(seconds: 6)),
        );
        if (_disposed || offline || store.accountRemoved(profile.id)) return;
        final owner = text(response['owner']);
        if (owner.isEmpty ||
            (profile.userId != null
                ? owner != profile.userId
                : ServerProfile.identity(api.base, owner) != profile.id) ||
            response['rules'] is! Map ||
            response['managed'] is! Map) {
          throw const FormatException('Unexpected lock policy');
        }
        final managedBefore = locks.managedRevision;
        locks.accept(response, sent);
        api.policySession = response['session'] as String?;
        if (managedBefore != locks.managedRevision && !_disposed) {
          refreshContent();
        }
        sent = locks.changes;
        if (sent.isEmpty) {
          lockStatus.value = response['gateway'] == true ? 'synced' : 'partial';
        }
      } while (sent.isNotEmpty && !_disposed && !offline);
    } catch (error) {
      if (_disposed) return;
      lockStatus.value =
          error is ApiFailure && (error.status == 404 || error.status == 403)
          ? 'local'
          : 'retry';
    } finally {
      if (!_disposed &&
          !offline &&
          _foreground &&
          lockStatus.value != 'local') {
        _lockTimer = Timer(
          const Duration(minutes: 1),
          () => unawaited(syncLocks()),
        );
      }
    }
  }

  late final BrowsePreferences browse = BrowsePreferences(store);
  late final MediaCache mediaCache = MediaCache(directory, store, profile.id);
  final Directory directory;
  final bool backgroundTransfer;
  VoidCallback? onDownloadQueueChanged;
  bool Function()? canTransfer;
  final _transferOwner = sha256
      .convert(List.generate(32, (_) => Random.secure().nextInt(256)))
      .toString();
  final _activeTransfers = <String, Future<void>>{};
  final _pausing = <String>{};
  bool _downloadSuspended = false;
  final DateTime Function() cacheClock;
  late final DocumentCache documents = DocumentCache(
    directory: Directory(p.join(directory.path, profile.id, 'documents')),
    server: profile.id,
    store: store,
    api: api,
  );
  late final PageUpscaler pageUpscaler = PageUpscaler(imageDirectory);
  ReaderOcr? _ocr;
  BubbleDetector? _bubbles;
  BubbleDetector get bubbles => _bubbles ??= BubbleDetector();
  ReaderOcr get ocr => _ocr ??= ReaderOcr(
    Directory(p.join(directory.path, profile.id, 'recognition')),
  );
  bool _offline = false;
  bool get offline => _offline;
  set offline(bool value) {
    if (_offline == value) return;
    _offline = value;
    store.setSetting('offline:${profile.id}', value);
    if (value) {
      pauseDownloads();
    } else {
      resumeDownloads();
    }
  }

  late final ReadListReading readLists = ReadListReading(this);
  Komf? _komf;
  Komf get komf => _komf ??= Komf(this);
  bool _syncing = false;
  bool _disposed = false;
  bool _foreground = true;
  int _coverResumeEpoch = 0;
  static const resumedCovers = '*resumed-covers*';
  StreamSubscription<ServerEvent>? _events;
  String? _lastEventId;
  bool _hadEventConnection = false, _eventsSessionExpired = false;
  final imageChanges = ValueNotifier<Set<String>>({});
  final eventNotices = ValueNotifier<String?>(null);
  late final taskQueueStatus = ValueNotifier<Json>(
    object(store.cached(profile.id, 'taskQueueStatus')),
  );
  String? _lastTaskQueue;
  Timer? _taskQueueTimer, _imageEventTimer;
  final _pendingImageEvents = <String>{};
  Future<void> _imageMaintenance = Future.value();
  int _imageOperation = 0;
  final _imageRevalidations = <String, Future<void>>{};
  final _byteVersions = <String, int>{};
  Timer? _refreshTimer, _reconnect;
  int revision = 0;
  int contentRevision = 0;
  int progressRevision = 0;
  int cacheRevision = 0;
  Timer? _cacheEvents;
  final catalogChanges = ValueNotifier<int>(0);
  final _queries = <String, Future<dynamic>>{};
  final _storedBookBatches = Expando<bool>();
  final _fetchedGenerations = Expando<int>();
  final _removalGenerations = <String, int>{};
  final _queryValues = WeightedCache<String, dynamic>(
    maxWeight: 8 * 1024 * 1024,
    weight: (value) => jsonEncode(value).length * 2,
  );
  final _queryDates = <String, DateTime>{};
  final _queryGenerations = <String, int>{};
  int _invalidationGeneration = 0;
  void _stampQuery(String key, int generation) {
    _queryDates[key] = cacheClock();
    _queryGenerations[key] = generation;
    while (_queryDates.length > 256) {
      final oldest = _queryDates.keys.first;
      _queryDates.remove(oldest);
      _queryGenerations.remove(oldest);
    }
  }

  final _bytes = WeightedCache<String, Uint8List>(
    maxWeight: 32 * 1024 * 1024,
    weight: (value) => value.length,
  );
  final _imageRequests = ImageRequests();
  final _pageTypes = Expando<Map<int, String>>();
  final _pageConversions = <String, Future<Uint8List>>{};
  String _pagePath(String id, int number) {
    final base = '/api/v1/books/${Uri.encodeComponent(id)}/pages/$number';
    final metadataPath = '/api/v1/books/${Uri.encodeComponent(id)}/pages';
    final key = jsonEncode([metadataPath, 'GET', null, null]);
    var data = _queryValues[key];
    if (data == null) {
      data = store.cached(profile.id, key);
      if (data != null) _queryValues.put(key, data);
    }
    if (data is! List) return base;
    final types = _pageTypes[data] ??= {
      for (final entry in data.map(object))
        integer(entry['number']): text(entry['mediaType']),
    };
    final type = types[number];
    return type != null && type.isNotEmpty && !portablePageMediaType(type)
        ? '$base?convert=png'
        : base;
  }

  Future<Uint8List> _compatiblePage(
    String id,
    int number,
    Uint8List bytes, {
    bool speculative = false,
  }) {
    if (portablePageBytes(bytes)) return SynchronousFuture(bytes);
    final base = '/api/v1/books/${Uri.encodeComponent(id)}/pages/$number';
    return _pageConversions.putIfAbsent(base, () async {
      try {
        Uint8List converted;
        try {
          converted = await _image(
            '$base?convert=png',
            speculative: speculative,
          );
        } on ApiFailure catch (error) {
          if (error.offline) {
            throw const ApiFailure(
              'Reconnect once to convert this page for offline reading.',
              offline: true,
            );
          }
          rethrow;
        }
        if (!portablePageBytes(converted)) {
          throw const ApiFailure(
            'The server could not convert this page to a supported image format.',
          );
        }
        if (_disposed) return converted;
        _bytes.put(base, converted);
        for (final file in [
          cachedFile(base),
          if (await pageFile(id, number).exists()) pageFile(id, number),
        ]) {
          await file.parent.create(recursive: true);
          final partial = File('${file.path}.convert.part');
          await partial.writeAsBytes(converted);
          await partial.rename(file.path);
        }
        return converted;
      } finally {
        _pageConversions.remove(base);
      }
    });
  }

  DateTime _invalidated = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _cacheTrim;
  DateTime _lastTrim = DateTime.fromMillisecondsSinceEpoch(0);
  Directory get imageDirectory =>
      Directory(p.join(directory.path, profile.id, 'cache'));
  void _scheduleTrim() {
    if (_disposed ||
        _cacheTrim != null ||
        DateTime.now().difference(_lastTrim) < const Duration(minutes: 1)) {
      return;
    }
    _cacheTrim = Timer(const Duration(seconds: 2), () async {
      _cacheTrim = null;
      _lastTrim = DateTime.now();
      try {
        await mediaCache.trim();
      } on FileSystemException {
        /* Caching must not interrupt reading. */
      }
    });
  }

  Future<void> clearImageCache({
    MediaCacheKind? kind,
    bool allAccounts = false,
  }) async {
    _bytes.clear();
    _byteVersions.clear();
    await mediaCache.trim(kind: kind, clear: true, allAccounts: allAccounts);
    changed();
  }

  String? syncFailure;
  final Map<String, Json> conflicts = {};
  Timer? _eventReconnect;
  final Map<String, double> downloading = {};
  final Set<String> _cancelled = {};
  final _downloadQueue = <Book>[];
  final _downloadTasks = <String, Completer<void>>{};
  final _downloadAborts = <String, Completer<void>>{};
  int get downloadConcurrency =>
      (store.setting<int>('downloadConcurrency') ?? 2).clamp(1, 3);
  void setDownloadConcurrency(int value) {
    store.setSetting('downloadConcurrency', value.clamp(1, 3));
    _pumpDownloads();
    changed();
  }

  bool queued(String id) =>
      _downloadQueue.any((b) => b.id == id) ||
      !downloading.containsKey(id) &&
          [
            'queued',
            'downloading',
            'paused',
          ].contains(store.download(profile.id, id)?['status']);
  int get pendingCount => store.pendingCount(profile.id);
  bool get closed => _disposed;
  bool get foreground => _foreground;
  void _cancelEvents() {
    final subscription = _events;
    _events = null;
    if (subscription != null) {
      unawaited(subscription.cancel().catchError((Object _) {}));
    }
  }

  String fileKey(String key) => sha256.convert(utf8.encode(key)).toString();
  File cachedFile(String key) => mediaCache.file(key);
  Directory bookDirectory(String id) =>
      Directory(p.join(directory.path, profile.id, 'books', fileKey(id)));
  File pageFile(String id, int page) =>
      File(p.join(bookDirectory(id).path, 'page-$page'));
  File bookFile(Book book) => File(
    p.join(
      bookDirectory(book.id).path,
      'source.${book.format == 'comic' ? 'archive' : book.format}',
    ),
  );
  void changed() {
    if (!_disposed) {
      revision++;
      notifyListeners();
    }
  }

  void refreshContent() {
    if (_disposed) return;
    if (readLists.enabled && !offline) unawaited(readLists.sync());
    _invalidated = cacheClock();
    _invalidationGeneration++;
    contentRevision++;
    catalogChanges.value++;
    changed();
  }

  late final Set<String> _removed =
      (store.setting<List<dynamic>>('removed:${profile.id}') ?? [])
          .whereType<String>()
          .toSet();
  bool catalogItemRemoved(String kind, String id) =>
      _removed.contains('$kind:$id');
  void rememberItem(CatalogItem item) {
    if (_disposed) return;
    final key = item.kind == 'books'
        ? 'book:${item.id}'
        : 'detail:${item.kind}:${item.id}';
    store.cache(profile.id, key, item.json);
    _queryValues.put(key, item.json);
    _stampQuery(key, _invalidationGeneration);
  }

  void removeCatalogItem(String kind, String id) {
    if (_disposed) return;
    _removed.add('$kind:$id');
    _removalGenerations['$kind:$id'] = _invalidationGeneration + 1;
    store.offlineCatalog.remove(profile.id, kind, id);
    store.setSetting('removed:${profile.id}', _removed.toList());
    final key = kind == 'books' ? 'book:$id' : 'detail:$kind:$id';
    store.deleteCache(profile.id, key);
    _queryValues.remove(key);
    _queryDates.remove(key);
    _queryGenerations.remove(key);
    refreshContent();
  }

  void localCatalogChanged() {
    if (_disposed) return;
    contentRevision++;
    catalogChanges.value++;
    changed();
  }

  Future<dynamic> get(
    String path, {
    String method = 'GET',
    dynamic body,
    Map<String, dynamic>? query,
    bool cacheFirst = false,
    bool force = false,
    String? cacheKey,
  }) async {
    final key = cacheKey ?? jsonEncode([path, method, body, query]);
    final memory = _queryValues[key];
    final cached = memory ?? store.cached(profile.id, key);
    if (memory == null && cached != null) _queryValues.put(key, cached);
    if (offline) {
      if (cached != null) return cached;
      throw const ApiFailure(
        'This content has not been saved for offline use.',
        offline: true,
      );
    }
    Future<dynamic> fetch({
      bool background = false,
    }) => _queries.putIfAbsent(key, () async {
      final generation = _invalidationGeneration;
      try {
        final value = await api.request(
          path,
          method: method,
          body: body,
          query: query,
        );
        if (value is Map || value is List) {
          _fetchedGenerations[value] = generation;
        }
        if (_disposed ||
            key.startsWith('book:') &&
                _removed.contains('books:${key.substring(5)}') ||
            key.startsWith('detail:') && _removed.contains(key.substring(7))) {
          return value;
        }
        final different = background && jsonEncode(cached) != jsonEncode(value);
        store.cache(profile.id, key, value);
        _queryValues.put(key, value);
        _stampQuery(key, generation);
        if (different) {
          cacheRevision++;
          _cacheEvents ??= Timer(const Duration(milliseconds: 50), () {
            _cacheEvents = null;
            if (!_disposed) catalogChanges.value++;
          });
        }
        return value;
      } finally {
        _queries.remove(key);
      }
    });
    if (cacheFirst && cached != null && !force) {
      final date = _queryDates[key] ?? store.cachedAt(profile.id, key);
      final generation = _queryGenerations[key];
      final invalid = generation != null
          ? generation != _invalidationGeneration
          : date == null || !date.isAfter(_invalidated);
      if (date == null ||
          invalid ||
          date.isAfter(cacheClock()) ||
          cacheClock().difference(date) > const Duration(seconds: 30)) {
        unawaited(fetch(background: true).catchError((Object _) => cached));
      }
      return cached;
    }
    try {
      return await fetch();
    } on ApiFailure catch (e) {
      if (!e.offline && (e.status == null || e.status! < 500)) rethrow;
      if (cached != null) return cached;
      rethrow;
    }
  }

  Book overlay(Book book) {
    final local = store.progress(profile.id, book.id);
    if (local == null) return book;
    final remoteDate = DateTime.tryParse(text(book.progress['lastModified']));
    final localDate = DateTime.tryParse(text(local['lastModified']));
    if (remoteDate != null &&
        localDate != null &&
        remoteDate.isAfter(localDate) &&
        !store.isPending(profile.id, book.id)) {
      return book;
    }
    if (local['reset'] == true) return book.withProgress(null);
    if (local['kind'] == 'epub') {
      final total = object(
        object(object(local['progression'])['locator'])['locations'],
      )['totalProgression'];
      if (total is! num || !total.isFinite) return book;
      return book.withProgress({
        'page': total >= 1
            ? book.pages
            : (total * book.pages).floor().clamp(
                1,
                book.pages > 0 ? book.pages : 1,
              ),
        'completed': total >= 1,
        'lastModified': local['lastModified'],
      });
    }
    return book.withProgress(local);
  }

  Future<CatalogPage> catalog(
    String kind, {
    int page = 0,
    String? search,
    String sort = 'metadata.titleSort,asc',
    Json? condition,
    String? path,
    bool force = false,
    int size = 40,
    String? libraryId,
    List<String>? libraryIds,
  }) async {
    final onDeck = path == '/api/v1/books/ondeck';
    if (libraryIds != null && libraryIds.isNotEmpty) {
      condition = {
        'allOf': [
          ?condition,
          {
            'anyOf': [
              for (final id in libraryIds.toSet().toList()..sort())
                {
                  'libraryId': {'operator': 'is', 'value': id},
                },
            ],
          },
        ],
      };
    }
    if (offline &&
        ['books', 'series', 'collections', 'readlists'].contains(kind)) {
      final smart = RegExp(r'^/api/v1/smart-lists/([^/]+)/(books|series)$')
          .firstMatch(path ?? '');
      final smartId = smart == null ? null : Uri.decodeComponent(smart[1]!);
      if (smartId != null && _removed.contains('smart-lists:$smartId')) {
        throw const ApiFailure(
          'This smart list is no longer available.',
          offline: true,
        );
      }
      try {
        var offlinePath = path;
        var offlineCondition = condition;
        var offlineSearch = search;
        if (smart != null && smartId != null && smart[2] == kind) {
          final list = object(
            store.cached(profile.id, 'detail:smart-lists:$smartId'),
          );
          final saved = object(list['search']);
          if (list['search'] is Map &&
              list['target'] == (kind == 'books' ? 'BOOK' : 'SERIES') &&
              (saved['condition'] == null || saved['condition'] is Map) &&
              (saved['fullTextSearch'] == null ||
                  saved['fullTextSearch'] is String) &&
              saved.keys.every(
                (key) => key == 'condition' || key == 'fullTextSearch',
              )) {
            offlinePath = null;
            offlineCondition = {
              'allOf': [
                if (saved['condition'] is Map) object(saved['condition']),
                ?condition,
              ],
            };
            offlineSearch = [
              text(saved['fullTextSearch']),
              search ?? '',
            ].join(' ').trim();
          }
        }
        final result = store.offlineCatalog.query(
          profile.id,
          kind,
          page: page,
          size: size,
          search: offlineSearch,
          condition: offlineCondition,
          path: offlinePath,
          sort: sort,
          libraryId: libraryId,
        );
        return CatalogPage(
          result.items
              .where((item) => !_removed.contains('$kind:${item.id}'))
              .map(
                (item) => kind == 'books'
                    ? CatalogItem(kind, overlay(item.book).json)
                    : item,
              )
              .toList(),
          result.last,
          result.total,
        );
      } on ApiFailure {
        if (path == null) rethrow; /* Saved special server lists use the exact cached response below. */
      }
    }
    String? readStatus(Json? condition) {
      if (condition == null) return null;
      final status = object(condition['readStatus']);
      if (status['operator'] == 'is') return text(status['value']);
      for (final child in condition['allOf'] as List? ?? []) {
        final found = readStatus(object(child));
        if (found != null) return found;
      }
      return null;
    }

    final searchEndpoint =
        path == null ||
        path.startsWith('/api/v1/smart-lists/') &&
            (path.endsWith('/books') || path.endsWith('/series'));
    final data = await get(
      path ?? '/api/v1/$kind/list',
      method: searchEndpoint ? 'POST' : 'GET',
      body: searchEndpoint
          ? {
              'condition': ?condition,
              if (search != null && search.isNotEmpty) 'fullTextSearch': search,
            }
          : null,
      query: {
        'page': page,
        'size': size,
        if (path?.contains('/readlists/') == true &&
            path?.endsWith('/books') == true)
          'read_status': readStatus(condition),
        if (libraryIds != null && libraryIds.isNotEmpty)
          'library_id': libraryIds.toSet().toList()..sort()
        else
          'library_id': ?libraryId,
        if (!onDeck &&
            !(path?.contains('/readlists/') == true &&
                path?.endsWith('/books') == true))
          'sort': sortQuery(kind, sort),
        if (path != null && !onDeck && search != null && search.isNotEmpty)
          'search': search,
      },
      cacheFirst: true,
      force: force,
    );
    final parsed = CatalogPage.parse(kind, data);
    // A fresh server list can restore an item whose Added event was missed.
    // Cached/in-flight responses from before deletion cannot clear tombstones.
    final fetched = data is Map || data is List
        ? _fetchedGenerations[data]
        : null;
    if (fetched != null) _restoreListedItems(parsed.items, fetched);
    final kept = parsed.items
        .where((item) => !_removed.contains('$kind:${item.id}'))
        .toList();
    final result = CatalogPage(
      kept,
      parsed.last,
      (parsed.total - (parsed.items.length - kept.length)).clamp(0, 1 << 31),
    );
    if (const {'series', 'collections', 'readlists'}.contains(kind) &&
        data is Object &&
        _storedBookBatches[data] != true) {
      store.cacheItems(profile.id, result.items);
      _storedBookBatches[data] = true;
    }
    if (kind != 'books') return result;
    if ((data is Map || data is List) && _storedBookBatches[data] != true) {
      store.cacheBooks(profile.id, result.items);
      _storedBookBatches[data] = true;
    }
    return CatalogPage(
      result.items.map((v) {
        return CatalogItem(kind, overlay(v.book).json);
      }).toList(),
      result.last,
      result.total,
    );
  }

  void _restoreListedItems(Iterable<CatalogItem> items, int generation) {
    var restored = false;
    for (final item in items) {
      final token = '${item.kind}:${item.id}';
      if (generation >= (_removalGenerations[token] ?? 0) &&
          _removed.remove(token)) {
        _removalGenerations.remove(token);
        restored = true;
      }
    }
    if (restored) store.setSetting('removed:${profile.id}', _removed.toList());
  }

  bool metadataIndexing = false;
  int metadataIndexed = 0;
  bool _cancelMetadata = false;
  String? metadataIndexError;
  void cancelMetadataIndex() {
    _cancelMetadata = true;
  }

  Future<void> prepareOfflineCatalog() async {
    if (metadataIndexing || offline || _disposed) return;
    metadataIndexing = true;
    final snapshotKey = 'offlineCatalogSnapshot:${profile.id}';
    store.setSetting(snapshotKey, {
      ...object(store.setting<dynamic>(snapshotKey)),
      'inProgress': true,
      'complete': false,
    });
    metadataIndexed = 0;
    _cancelMetadata = false;
    metadataIndexError = null;
    changed();
    final generation = _invalidationGeneration;
    bool stopped() => _disposed || _cancelMetadata || offline;
    const changedCatalog = ApiFailure(
      'The catalog changed during preparation. Try again.',
    );
    try {
      const librariesPath = '/api/v1/libraries';
      final libraries = await api.request(librariesPath);
      if (stopped()) return;
      if (libraries is! List) throw changedCatalog;
      final librariesKey = jsonEncode([librariesPath, 'GET', null, null]);
      store.cache(profile.id, librariesKey, libraries);
      _queryValues.put(librariesKey, libraries);
      _stampQuery(librariesKey, generation);
      final seenByKind = <String, Set<String>>{};
      for (final kind in ['series', 'books', 'collections', 'readlists']) {
        final seen = seenByKind[kind] = <String>{};
        int? total;
        for (var page = 0; ; page++) {
          if (stopped()) return;
          // The snapshot must use fresh server pages and raw book metadata.
          final chunk = await api.catalog(
            kind,
            page: page,
            size: 200,
            path: ['collections', 'readlists'].contains(kind)
                ? '/api/v1/$kind'
                : null,
            sort: kind == 'books' || kind == 'series'
                ? 'metadata.titleSort,asc'
                : 'name,asc',
          );
          if (stopped()) return;
          total ??= chunk.total;
          if (generation != _invalidationGeneration ||
              chunk.total != total ||
              chunk.items.any(
                (item) => item.id.isEmpty || !seen.add(item.id),
              ) ||
              seen.length > total ||
              (chunk.last ? seen.length != total : chunk.items.isEmpty)) {
            throw changedCatalog;
          }
          _restoreListedItems(chunk.items, generation);
          store.cacheItems(
            profile.id,
            chunk.items.where((item) => !_removed.contains('$kind:${item.id}')),
          );
          metadataIndexed += chunk.items.length;
          changed();
          if (chunk.last) break;
        }
      }
      if (stopped()) return;
      if (generation != _invalidationGeneration) throw changedCatalog;
      store.transaction(() {
        for (final entry in seenByKind.entries) {
          final obsolete = store.db.select(
            'SELECT id FROM catalog_records WHERE server=? AND kind=?',
            [profile.id, entry.key],
          );
          for (final row in obsolete) {
            final id = row['id'] as String;
            if (!entry.value.contains(id)) {
              store.offlineCatalog.remove(profile.id, entry.key, id);
            }
          }
        }
        store.setSetting(snapshotKey, {
          'modified': DateTime.now().toUtc().toIso8601String(),
          'items': metadataIndexed,
          'inProgress': false,
          'complete': true,
        });
      });
      localCatalogChanged();
    } catch (error) {
      if (!_disposed) {
        metadataIndexError = error is FormatException
            ? changedCatalog.message
            : error.toString();
      }
    } finally {
      metadataIndexing = false;
      if (!_disposed) {
        final snapshot = object(store.setting<dynamic>(snapshotKey));
        if (snapshot['inProgress'] == true) {
          store.setSetting(snapshotKey, {...snapshot, 'inProgress': false});
          localCatalogChanged();
        } else {
          changed();
        }
      }
    }
  }

  Future<Book> book(String id) async {
    Book result;
    if (offline) {
      final value =
          store.cached(profile.id, 'book:$id') ??
          store.download(profile.id, id)?['book'];
      if (value == null) {
        throw const ApiFailure(
          'This book is not available offline.',
          offline: true,
        );
      }
      result = Book(object(value));
    } else {
      try {
        result = Book(
          object(
            await get(
              '/api/v1/books/${Uri.encodeComponent(id)}',
              cacheFirst: true,
              cacheKey: 'book:$id',
            ),
          ),
        );
      } on ApiFailure catch (e) {
        if (!e.offline) rethrow;
        final cached = store.cached(profile.id, 'book:$id');
        if (cached == null) rethrow;
        result = Book(object(cached));
      }
    }
    return overlay(result);
  }

  Future<Uint8List> image(String path, {bool refresh = false}) =>
      _image(path, refresh: refresh);
  Future<void> _imageFileOperation(
    String path,
    int version,
    Uint8List bytes,
    int epoch,
  ) async {
    await mediaCache.migrate();
    final resource = 'media:${fileKey(path)}';
    final owner = '$_transferOwner-${++_imageOperation}';
    var leased = false;
    Timer? heartbeat;
    try {
      while (!leased) {
        if (_disposed || store.accountRemoved(profile.id)) return;
        leased = store.claimTransfer(profile.id, resource, owner);
        if (!leased) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
      heartbeat = Timer.periodic(const Duration(seconds: 5), (timer) {
        try {
          store.refreshTransfer(profile.id, resource, owner);
        } catch (_) {
          timer.cancel();
        }
      });
      if (_disposed ||
          store.imageVersion(profile.id, path) != version ||
          mediaCache.epoch(profile.id, MediaCache.kind(path)) != epoch) {
        return;
      }
      final file = cachedFile(path);
      await file.parent.create(recursive: true);
      final partial = File(
        '${file.path}.${fileKey(owner).substring(0, 16)}.part',
      );
      try {
        await partial.writeAsBytes(bytes);
        await partial.rename(file.path);
        if (mediaCache.epoch(profile.id, MediaCache.kind(path)) != epoch) {
          await file.delete();
          return;
        }
        if (!_disposed) store.markImageStored(profile.id, path, version);
      } on FileSystemException {
        /* An optional cache write must not interrupt a displayed image. */
      } finally {
        if (await partial.exists()) await partial.delete();
      }
    } on FileSystemException {
      // Storage availability must not discard an image received successfully.
    } finally {
      heartbeat?.cancel();
      if (leased) {
        try {
          store.releaseTransfer(profile.id, resource, owner);
        } catch (_) {}
      }
    }
  }

  Future<void> refreshCover(CatalogItem item) async {
    if (_disposed || offline) {
      throw const ApiFailure('Reconnect to refresh covers.', offline: true);
    }
    if (profile.source != 'komga' ||
        ![
          'books',
          'series',
          'collections',
          'readlists',
          'smart-lists',
        ].contains(item.kind)) {
      throw const ApiFailure('This content does not support cover refresh.');
    }
    await image(item.thumbnail, refresh: true);
    if (!_disposed) imageChanges.value = {item.thumbnail};
  }

  Future<void> invalidateImage(String path) async {
    if (_disposed) return;
    store.advanceImageVersion(profile.id, path);
    _bytes.remove(path);
    _byteVersions.remove(path);
  }

  void _queueImageEvent(String path) {
    _pendingImageEvents.add(path);
    _imageEventTimer ??= Timer(const Duration(milliseconds: 150), () {
      _imageEventTimer = null;
      final paths = _pendingImageEvents.toSet();
      _pendingImageEvents.clear();
      _imageMaintenance = _imageMaintenance
          .then((_) async {
            await Future.wait(paths.map(invalidateImage));
            if (!_disposed) imageChanges.value = paths;
          })
          .catchError((Object _) {});
    });
  }

  void _revalidateImage(String path, Json state) {
    final cover = MediaCache.kind(path) == MediaCacheKind.covers;
    final validated = integer(state['validated']);
    final expiration = cover
        ? Duration(
            days: (store.setting<int>('coverCacheExpirationDays') ?? 7).clamp(
              1,
              90,
            ),
          )
        : const Duration(minutes: 30);
    final fresh =
        (!cover || validated >= _coverResumeEpoch) &&
        DateTime.now().millisecondsSinceEpoch - validated <
            expiration.inMilliseconds;
    if (_disposed ||
        !_foreground ||
        offline ||
        _imageRevalidations.containsKey(path) ||
        fresh) {
      return;
    }
    final version = integer(state['generation']);
    final epoch = mediaCache.epoch(profile.id, MediaCache.kind(path));
    final future = _imageRequests
        .run('validate:$version:$path', () async {
          if (_disposed ||
              !_foreground ||
              offline ||
              store.imageVersion(profile.id, path) != version) {
            return;
          }
          final result = await api.mediaBytes(
            path,
            etag: state['etag'] as String?,
            modified: state['modified'] as String?,
          );
          if (_disposed || store.imageVersion(profile.id, path) != version) {
            return;
          }
          if (result.notModified) {
            store.imageValidated(
              profile.id,
              path,
              version,
              etag: result.etag,
              modified: result.modified,
            );
            return;
          }
          final bytes = result.bytes!;
          store.advanceImageVersion(profile.id, path);
          final next = store.imageVersion(profile.id, path);
          await _imageFileOperation(path, next, bytes, epoch);
          if (_disposed ||
              store.imageVersion(profile.id, path) != next ||
              mediaCache.epoch(profile.id, MediaCache.kind(path)) != epoch) {
            return;
          }
          store.imageValidated(
            profile.id,
            path,
            next,
            etag: result.etag,
            modified: result.modified,
          );
          _bytes.put(path, bytes);
          _byteVersions[path] = next;
          imageChanges.value = {path};
          _scheduleTrim();
        }, speculative: true)
        .catchError((Object _) {})
        .whenComplete(() => _imageRevalidations.remove(path));
    _imageRevalidations[path] = future;
  }

  Future<Uint8List> _image(
    String path, {
    bool refresh = false,
    bool speculative = false,
  }) {
    if (_disposed) {
      return Future.error(
        const ApiFailure('The server connection was closed.'),
      );
    }
    if (refresh) {
      store.advanceImageVersion(profile.id, path);
      _bytes.remove(path);
      _byteVersions.remove(path);
    }
    final epoch = mediaCache.epoch(profile.id, MediaCache.kind(path));
    final state = store.imageState(profile.id, path);
    final version = integer(state['generation']);
    final cached = _bytes[path];
    if (!refresh &&
        cached != null &&
        (offline || (_byteVersions[path] ?? 0) == version)) {
      _revalidateImage(path, state);
      return SynchronousFuture(cached);
    }
    return _imageRequests.run('$epoch:$version:$path', () async {
      await mediaCache.migrate();
      final file = cachedFile(path);
      final storedVersion = store.storedImageVersion(profile.id, path);
      if (!refresh &&
          (offline || storedVersion == version) &&
          await file.exists()) {
        try {
          final bytes = await file.readAsBytes();
          unawaited(
            file.setLastModified(DateTime.now()).catchError((Object _) => file),
          );
          if (!_disposed &&
              store.imageVersion(profile.id, path) == version &&
              mediaCache.epoch(profile.id, MediaCache.kind(path)) == epoch) {
            _bytes.put(path, bytes);
            _byteVersions[path] = storedVersion;
            _revalidateImage(path, state);
          }
          return bytes;
        } on FileSystemException {
          /* A concurrent trim can remove the entry. */
        }
      }
      if (offline) {
        throw const ApiFailure('Image unavailable offline.', offline: true);
      }
      final result = await api.mediaBytes(path);
      final bytes = result.bytes;
      if (bytes == null) {
        throw const ApiFailure('Unexpected empty image response.');
      }
      if (!_disposed) {
        await _imageFileOperation(path, version, bytes, epoch);
        if (!_disposed &&
            store.imageVersion(profile.id, path) == version &&
            mediaCache.epoch(profile.id, MediaCache.kind(path)) == epoch) {
          store.imageValidated(
            profile.id,
            path,
            version,
            etag: result.etag,
            modified: result.modified,
          );
          _bytes.put(path, bytes);
          _byteVersions[path] = version;
          if (_byteVersions.length > 512) {
            _byteVersions.removeWhere((key, _) => !_bytes.containsKey(key));
          }
          _scheduleTrim();
        }
      }
      return bytes;
    }, speculative: speculative);
  }

  Future<Uint8List> page(String id, int page) async {
    final path = '/api/v1/books/${Uri.encodeComponent(id)}/pages/$page';
    final conversion = _pageConversions[path];
    if (conversion != null) return conversion;
    final memory = _bytes[path] ?? _bytes['$path?convert=png'];
    if (memory != null) return _compatiblePage(id, page, memory);
    final file = pageFile(id, page);
    if (await file.exists()) {
      final bytes = await file.readAsBytes();
      _bytes.put(path, bytes);
      return _compatiblePage(id, page, bytes);
    }
    return _compatiblePage(id, page, await image(_pagePath(id, page)));
  }

  Future<Uint8List> refreshPage(String id, int number) async {
    final path = '/api/v1/books/${Uri.encodeComponent(id)}/pages/$number';
    final pending = _pageConversions[path];
    if (pending != null) {
      try {
        await pending;
      } catch (_) {}
    }
    await invalidateImage(path);
    await invalidateImage('$path?convert=png');
    return _compatiblePage(
      id,
      number,
      await _image(_pagePath(id, number), refresh: true),
    );
  }

  Future<Uint8List> prefetchPage(String id, int number) async {
    if (await pageFile(id, number).exists()) return page(id, number);
    final bytes = await _image(_pagePath(id, number), speculative: true);
    return _compatiblePage(id, number, bytes, speculative: true);
  }

  void setProgress(Book book, int page, {bool? completed, bool reset = false}) {
    if (_disposed) return;
    if (page < 1 && !reset && completed != true ||
        page > book.pages && book.pages > 0) {
      return;
    }
    store.recordProgress(profile.id, book.id, {
      'page': page,
      'completed': completed ?? (book.pages > 0 && page == book.pages),
      'lastModified': DateTime.now().toUtc().toIso8601String(),
      if (completed == true ||
          completed == null && book.pages > 0 && page == book.pages)
        'readDate': DateTime.now().toUtc().toIso8601String(),
      if (reset) 'reset': true,
    });
    progressRevision++;
    catalogChanges.value++;
    changed();
    unawaited(sync());
  }

  void markBooks(Iterable<Book> books, bool read) {
    if (_disposed) return;
    final timestamp = DateTime.now().toUtc().toIso8601String();
    store.recordProgressBatch(profile.id, {
      for (final book in books)
        book.id: {
          'page': read ? book.pages : 0,
          'completed': read,
          if (read) 'readDate': timestamp,
          'lastModified': timestamp,
          if (!read) 'reset': true,
        },
    });
    progressRevision++;
    catalogChanges.value++;
    changed();
    unawaited(sync());
  }

  void setEpubProgress(
    Book book,
    String href,
    double progression,
    double total, {
    String? cfi,
    bool fromServer = false,
  }) {
    if (_disposed) return;
    var device = store.setting<String>('deviceId');
    if (device == null) {
      device = sha256
          .convert(List.generate(32, (_) => Random.secure().nextInt(256)))
          .toString();
      store.setSetting('deviceId', device);
    }
    final timestamp = DateTime.now().toUtc().toIso8601String();
    store.recordProgress(profile.id, book.id, {
      'kind': 'epub',
      'lastModified': timestamp,
      'progression': {
        'modified': timestamp,
        'device': {
          'id': device,
          'name': 'KMReader ${Platform.operatingSystem}',
        },
        'locator': {
          'href': href,
          'type': 'application/xhtml+xml',
          'locations': {
            'fragments': <String>[if (cfi != null && cfi.isNotEmpty) cfi],
            'progression': progression,
            'totalProgression': total,
          },
        },
      },
    }, pending: !fromServer);
    progressRevision++;
    catalogChanges.value++;
    changed();
    if (!fromServer) unawaited(sync());
  }

  Future<Json> _epubProgression(String book, Json value) async {
    final key = 'positions:$book';
    var data = store.cached(profile.id, key);
    if (data == null) {
      data = await api.request(
        '/api/v1/books/${Uri.encodeComponent(book)}/positions',
        extra: {'Accept': 'application/vnd.readium.position-list+json'},
      );
      store.cache(profile.id, key, data);
    }
    final requested = object(value['locator']);
    final href = Uri.decodeComponent(text(requested['href']).split('#').first);
    final positions =
        (object(data)['positions'] as List? ?? []).map(object).where((v) {
          final candidate = Uri.decodeComponent(text(v['href']));
          return candidate == href || href.endsWith('/$candidate');
        }).toList()..sort(
          (a, b) => ((object(a['locations'])['progression'] as num?) ?? 0)
              .compareTo((object(b['locations'])['progression'] as num?) ?? 0),
        );
    if (positions.isEmpty) {
      throw const ApiFailure(
        'This chapter has no valid server reading positions.',
      );
    }
    final desired =
        (object(requested['locations'])['progression'] as num?)?.toDouble() ??
        0;
    final minimum =
        (object(positions.first['locations'])['progression'] as num?)
            ?.toDouble() ??
        0;
    final maximum =
        (object(positions.last['locations'])['progression'] as num?)
            ?.toDouble() ??
        0;
    final progression = desired.clamp(minimum, maximum);
    final selected = positions.lastWhere(
      (v) =>
          ((object(v['locations'])['progression'] as num?) ?? 0) <= progression,
      orElse: () => positions.first,
    );
    return {
      ...value,
      'locator': {
        ...selected,
        'locations': {
          ...object(selected['locations']),
          'fragments': object(selected['locations'])['fragments'] ?? <String>[],
          'progression': progression,
        },
      },
    };
  }

  Future<void> sync({bool force = false}) async {
    if (_syncing || offline || _disposed) return;
    _syncing = true;
    syncFailure = null;
    try {
      for (final row in store.pending(profile.id)) {
        final value = object(row['value']);
        try {
          final epub = value['kind'] == 'epub';
          final progression = epub
              ? await _epubProgression(
                  row['book'],
                  object(value['progression']),
                )
              : null;
          final path = '/api/v1/books/${Uri.encodeComponent(row['book'])}';
          Json remote = {};
          try {
            final result = object(
              await api.request(
                epub ? '$path/progression' : path,
                extra: epub
                    ? {'Accept': 'application/vnd.readium.progression+json'}
                    : null,
              ),
            );
            remote = epub ? result : object(result['readProgress']);
          } on ApiFailure catch (e) {
            if (e.status != 404) rethrow;
          }
          final remoteTime = DateTime.tryParse(
            text(remote[epub ? 'modified' : 'lastModified']),
          );
          final localTime = DateTime.tryParse(text(value['lastModified']));
          final ahead = epub
              ? ((object(
                              object(remote['locator'])['locations'],
                            )['totalProgression']
                            as num?) ??
                        0) >
                    ((object(
                              object(progression?['locator'])['locations'],
                            )['totalProgression']
                            as num?) ??
                        0)
              : integer(remote['page']) > integer(value['page']) ||
                    remote['completed'] == true && value['completed'] != true;
          if (!force &&
              ahead &&
              remoteTime != null &&
              localTime != null &&
              remoteTime.isAfter(localTime)) {
            conflicts[row['book']] = remote;
            syncFailure = 'Newer reading progress exists on the server. Resolve it in Settings.';
            continue;
          }
          if (epub) {
            await api.request(
              '$path/progression',
              method: 'PUT',
              body: progression,
            );
          } else {
            await api.request(
              '/api/v1/books/${Uri.encodeComponent(row['book'])}/read-progress',
              method: value['reset'] == true ? 'DELETE' : 'PATCH',
              body: value['reset'] == true
                  ? null
                  : {
                      if (integer(value['page']) > 0) 'page': value['page'],
                      'completed': value['completed'],
                    },
            );
          }
          if (_disposed) return;
          store.acknowledge(profile.id, row['book'], row['revision']);
          conflicts.remove(row['book']);
        } catch (e) {
          syncFailure = e.toString();
          break;
        }
      }
    } finally {
      _syncing = false;
      changed();
    }
    if (store.pending(profile.id).isNotEmpty &&
        !_disposed &&
        !offline &&
        conflicts.isEmpty) {
      _reconnect?.cancel();
      _reconnect = Timer(const Duration(seconds: 15), () => unawaited(sync()));
    }
  }

  void acceptServerProgress() {
    for (final entry in conflicts.entries) {
      final old = store.progress(profile.id, entry.key);
      final remote = old?['kind'] == 'epub'
          ? {
              'kind': 'epub',
              'progression': entry.value,
              'lastModified': entry.value['modified'],
            }
          : entry.value;
      store.recordProgress(profile.id, entry.key, remote);
      final row = store
          .pending(profile.id)
          .firstWhere((v) => v['book'] == entry.key);
      store.acknowledge(profile.id, entry.key, row['revision']);
    }
    conflicts.clear();
    syncFailure = null;
    refreshContent();
  }

  void setOffline(bool value) {
    final sourceChanged = _offline != value;
    _offline = value;
    store.setSetting('offline:${profile.id}', value);
    if (offline) {
      _lockTimer?.cancel();
      pauseDownloads();
      _eventReconnect?.cancel();
      _cancelEvents();
    } else {
      unawaited(syncLocks());
      unawaited(sync());
      listen();
      resumeDownloads();
    }
    onDownloadQueueChanged?.call();
    if (sourceChanged) {
      localCatalogChanged();
    } else {
      changed();
    }
  }

  Future<void> applyEventPreferences() async {
    _eventsSessionExpired = false;
    _eventReconnect?.cancel();
    _refreshTimer?.cancel();
    _imageEventTimer?.cancel();
    _pendingImageEvents.clear();
    final previous = _events;
    _events = null;
    await previous?.cancel();
    if (!_disposed) {
      listen();
      changed();
    }
  }

  void _markOfflineCatalogStale() {
    final key = 'offlineCatalogSnapshot:${profile.id}';
    final snapshot = object(store.setting<dynamic>(key));
    if (snapshot.isNotEmpty && snapshot['complete'] != false) {
      store.setSetting(key, {...snapshot, 'complete': false});
    }
  }

  void _reconcileLiveCatalog() {
    _markOfflineCatalogStale();
    _coverResumeEpoch = DateTime.now().millisecondsSinceEpoch;
    imageChanges.value = const {resumedCovers};
    refreshContent();
    unawaited(sync());
  }

  /// Suspend live catalog traffic, leaving explicit transfers and outbox intact.
  void setForeground(bool value) {
    if (_disposed || value == _foreground) return;
    _foreground = value;
    _komf?.setForeground(value);
    if (profile.isKindle) return;
    if (!value) {
      _lockTimer?.cancel();
      _eventReconnect?.cancel();
      _refreshTimer?.cancel();
      _cancelEvents();
    } else {
      unawaited(syncLocks());
      if (!offline &&
          !_eventsSessionExpired &&
          store.setting<bool>('enableSSE') != false &&
          store.setting<bool>('enableSSEAutoRefresh') != false) {
        _reconcileLiveCatalog();
        _hadEventConnection = false;
      }
      listen();
    }
  }

  void listen() {
    if (!_foreground ||
        _disposed ||
        offline ||
        _events != null ||
        _eventsSessionExpired ||
        store.setting<bool>('enableSSE') == false) {
      return;
    }
    var connectedNotice = false;
    _events = api
        .serverEvents(lastEventId: _lastEventId)
        .listen(
          (event) {
            if (!_foreground || _disposed) return;
            if (!connectedNotice) {
              connectedNotice = true;
              if (_hadEventConnection &&
                  store.setting<bool>('enableSSEAutoRefresh') != false) {
                _refreshTimer?.cancel();
                _refreshTimer = Timer(
                  const Duration(milliseconds: 600),
                  _reconcileLiveCatalog,
                );
              }
              _hadEventConnection = true;
              if (store.setting<bool>('enableSSENotify') == true) {
                eventNotices.value = 'Connected';
              }
            }
            _lastEventId = event.id ?? _lastEventId;
            final type = event.type;
            final data = event.object;
            if ((type.startsWith('ReadProgress') || type == 'SessionExpired') &&
                data?['userId'] != null &&
                profile.userId != null &&
                data!['userId'] != profile.userId) {
              return;
            }
            if (type == 'SessionExpired') {
              _eventsSessionExpired = true;
              eventNotices.value = 'Session expired. Reconnect your account.';
              final expired = _events;
              _events = null;
              _eventReconnect?.cancel();
              unawaited(expired?.cancel());
              return;
            }
            if (type == 'TaskQueueStatus') {
              if (data == null) return;
              final encoded = jsonEncode(data);
              if (encoded == _lastTaskQueue) return;
              _lastTaskQueue = encoded;
              if (integer(taskQueueStatus.value['count']) > 0 &&
                  integer(data['count']) == 0 &&
                  store.setting<bool>('enableSSENotify') == true) {
                eventNotices.value = 'Tasks completed';
              }
              taskQueueStatus.value = data;
              _taskQueueTimer ??= Timer(const Duration(milliseconds: 300), () {
                _taskQueueTimer = null;
                if (!_disposed) {
                  store.cache(
                    profile.id,
                    'taskQueueStatus',
                    taskQueueStatus.value,
                  );
                }
              });
              return;
            }
            if (store.setting<bool>('enableSSEAutoRefresh') == false) return;
            if (type.startsWith('Thumbnail')) {
              if (data == null || data['selected'] == false) return;
              final (kind, id) = type.startsWith('ThumbnailBook')
                  ? ('books', text(data['bookId']))
                  : type.startsWith('ThumbnailSeriesCollection')
                  ? ('collections', text(data['collectionId']))
                  : type.startsWith('ThumbnailSeries')
                  ? ('series', text(data['seriesId']))
                  : type.startsWith('ThumbnailReadList')
                  ? ('readlists', text(data['readListId']))
                  : type.startsWith('ThumbnailSmartList')
                  ? ('smart-lists', text(data['smartListId']))
                  : ('', '');
              if (kind.isNotEmpty && id.isNotEmpty) {
                _queueImageEvent(
                  '/api/v1/$kind/${Uri.encodeComponent(id)}/thumbnail',
                );
              }
              return;
            }
            final change = catalogEventChange(type, data);
            if (change == null) return;
            if (type.endsWith('ThumbnailChanged') && change.id.isNotEmpty) {
              _queueImageEvent(
                '/api/v1/${change.kind}/${Uri.encodeComponent(change.id)}/thumbnail',
              );
              return;
            }
            if (!type.startsWith('ReadProgress')) _markOfflineCatalogStale();
            if (change.id.isNotEmpty) {
              final token = '${change.kind}:${change.id}';
              if (change.deleted) {
                _removalGenerations[token] = ++_invalidationGeneration;
                _removed.add(token);
                store.setSetting('removed:${profile.id}', _removed.toList());
                store.offlineCatalog.remove(profile.id, change.kind, change.id);
                final key = change.kind == 'books'
                    ? 'book:${change.id}'
                    : 'detail:${change.kind}:${change.id}';
                store.deleteCache(profile.id, key);
                _queryValues.remove(key);
                _queryDates.remove(key);
                _queryGenerations.remove(key);
              } else if (_removed.remove(token)) {
                _removalGenerations.remove(token);
                store.setSetting('removed:${profile.id}', _removed.toList());
              }
            }
            _refreshTimer?.cancel();
            _refreshTimer = Timer(
              const Duration(milliseconds: 600),
              refreshContent,
            );
          },
          onError: (Object error) {
            _events = null;
            if (!_foreground ||
                _disposed ||
                offline ||
                _eventsSessionExpired ||
                store.setting<bool>('enableSSE') == false) {
              return;
            }
            if (store.setting<bool>('enableSSENotify') == true) {
              eventNotices.value = 'Connection lost';
            }
            _eventReconnect?.cancel();
            _eventReconnect = Timer(const Duration(seconds: 10), listen);
          },
          onDone: () {
            _events = null;
            if (!_foreground ||
                _disposed ||
                offline ||
                _eventsSessionExpired ||
                store.setting<bool>('enableSSE') == false) {
              return;
            }
            if (store.setting<bool>('enableSSENotify') == true) {
              eventNotices.value = 'Connection lost';
            }
            _eventReconnect?.cancel();
            _eventReconnect = Timer(const Duration(seconds: 10), listen);
          },
        );
  }

  Future<void> download(Book book) {
    if (_disposed) {
      return Future.error(
        const ApiFailure('The server connection was closed.'),
      );
    }
    final existing = _downloadTasks[book.id];
    if (existing != null) return existing.future;
    final task = Completer<void>();
    _downloadTasks[book.id] = task;
    _downloadQueue.add(book);
    if (!store.transferring(profile.id, book.id)) {
      store.saveDownload(profile.id, book, 'queued');
    }
    onDownloadQueueChanged?.call();
    changed();
    _pumpDownloads();
    return task.future;
  }

  void pauseDownloads() {
    _downloadSuspended = true;
    for (final book in _downloadTasks.keys.toList()) {
      _pausing.add(book);
      _cancelled.add(book);
      final abort = _downloadAborts[book];
      if (abort != null && !abort.isCompleted) abort.complete();
    }
    changed();
  }

  final _reading = <String, int>{};
  final _readerCleanups = <Future<void>>{};
  Future<void> get readerCleanupSettled => Future.wait(_readerCleanups);
  void readerOpened(String id) =>
      _reading.update(id, (count) => count + 1, ifAbsent: () => 1);
  void readerClosed(Book book, {required bool incognito}) {
    final remaining = (_reading[book.id] ?? 1) - 1;
    if (remaining > 0) {
      _reading[book.id] = remaining;
      return;
    }
    _reading.remove(book.id);
    if (incognito ||
        _disposed ||
        store.setting<bool>('offlineAutoDeleteRead') != true) {
      return;
    }
    late Future<void> work;
    // Run after descendants have saved their locator and released native views.
    work = Future<void>(() async {
      for (var attempt = 0; attempt < 20; attempt++) {
        if (_disposed ||
            _reading.containsKey(book.id) ||
            store.accountRemoved(profile.id) ||
            !overlay(book).completed ||
            store.download(profile.id, book.id)?['status'] != 'ready') {
          return;
        }
        try {
          await removeDownload(book.id);
          return;
        } on FileSystemException catch (error) {
          if (!Platform.isWindows ||
              ![5, 32, 33].contains(error.osError?.errorCode)) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        } catch (_) {
          break;
        }
      }
      if (!_disposed) {
        ClientLog.instance.add(
          'warning',
          'downloads',
          'Automatic cleanup retained a busy or unavailable download',
        );
      }
    }).whenComplete(() => _readerCleanups.remove(work));
    _readerCleanups.add(work);
  }

  Future<void> stopDownloadWork() async {
    final active = <Future<void>>[
      ..._readerCleanups,
      ..._activeTransfers.values.map(
        (future) => future.then<void>((_) {}, onError: (Object _) {}),
      ),
      _imageRequests.settled,
      _imageMaintenance,
      ..._imageRevalidations.values,
      documents.settled,
      pageUpscaler.settled,
      if (_ocr != null) _ocr!.settled,
      if (_bubbles != null) _bubbles!.settled,
      ..._pageConversions.values.map(
        (future) => future.then<void>((_) {}, onError: (Object _) {}),
      ),
    ];
    dispose();
    await Future.wait(active);
  }

  bool get downloadQueuePaused =>
      store.setting<bool>('downloadQueuePaused:${profile.id}') == true;

  void setDownloadQueuePaused(bool paused) {
    if (_disposed || profile.isKindle || paused == downloadQueuePaused) return;
    store.setSetting('downloadQueuePaused:${profile.id}', paused);
    if (paused) {
      pauseDownloads();
    } else {
      resumeDownloads();
    }
    onDownloadQueueChanged?.call();
    changed();
  }

  void resumeDownloads() {
    if (downloadQueuePaused) return;
    _downloadSuspended = false;
    for (final row in store.downloads(profile.id)) {
      if (['queued', 'downloading', 'paused'].contains(row['status'])) {
        unawaited(
          download(Book(object(row['book']))).catchError((Object _) {}),
        );
      }
    }
    _pumpDownloads();
  }

  void _pumpDownloads() {
    if (_disposed ||
        offline ||
        _downloadSuspended ||
        downloadQueuePaused ||
        !(canTransfer?.call() ?? true)) {
      return;
    }
    while (_activeTransfers.length < downloadConcurrency &&
        _downloadQueue.isNotEmpty) {
      final book = _downloadQueue.removeAt(0);
      // Read by id independently of mutations to the pending queue.
      final completion = _downloadTasks[book.id];
      if (completion == null) continue;
      var paused = false;
      final future = _downloadBook(book)
          .then<void>(
            (_) {
              if (!completion.isCompleted) completion.complete();
            },
            onError: (Object error, StackTrace stack) {
              if (error is _TransferPaused && !_disposed) {
                paused = true;
                _downloadQueue.add(book);
              } else if (!completion.isCompleted) {
                completion.completeError(error, stack);
              }
            },
          )
          .whenComplete(() {
            _activeTransfers.remove(book.id);
            if (!paused) _downloadTasks.remove(book.id);
            if (!_disposed) onDownloadQueueChanged?.call();
            _pumpDownloads();
          });
      _activeTransfers[book.id] = future;
    }
  }

  Future<void> _transferLease(Book book) async {
    while (true) {
      if (_disposed ||
          _cancelled.contains(book.id) ||
          store.accountRemoved(profile.id)) {
        throw const ApiFailure('Download cancelled.');
      }
      if (store.claimTransfer(profile.id, book.id, _transferOwner)) return;
      if (backgroundTransfer) throw const TransferBusy();
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  Future<void> _downloadBook(Book book) async {
    _cancelled.remove(book.id);
    _pausing.remove(book.id);
    var leased = false;
    Timer? heartbeat;
    var lastStored = DateTime.fromMillisecondsSinceEpoch(0);
    void fraction() {
      if (!_disposed &&
          DateTime.now().difference(lastStored).inMilliseconds >= 300) {
        store.downloadFraction(profile.id, book.id, downloading[book.id] ?? 0);
        lastStored = DateTime.now();
      }
    }

    final abort = Completer<void>();
    _downloadAborts[book.id] = abort;
    try {
      await _transferLease(book);
      leased = true;
      if (store.download(profile.id, book.id)?['status'] == 'ready' &&
          await bookFile(book).exists()) {
        return;
      }
      if (_disposed) throw const ApiFailure('Download cancelled.');
      downloading[book.id] = 0;
      store.saveDownload(profile.id, book, 'downloading');
      changed();
      heartbeat = Timer.periodic(const Duration(milliseconds: 500), (timer) {
        if (_disposed) return;
        final row = store.download(profile.id, book.id);
        if (store.accountRemoved(profile.id) || row?['status'] == 'cancelled') {
          _cancelled.add(book.id);
          if (!abort.isCompleted) abort.complete();
        } else if (timer.tick % 10 == 0) {
          store.refreshTransfer(profile.id, book.id, _transferOwner);
        }
      });
      try {
        if (prefetchDownloadCover) {
          await Future.any([
            image('/api/v1/books/${Uri.encodeComponent(book.id)}/thumbnail'),
            abort.future.then<Uint8List>(
              (_) => throw const ApiFailure('Download cancelled.'),
            ),
          ]);
        }
      } catch (_) {}
      if (_cancelled.contains(book.id) || _disposed) {
        throw const ApiFailure('Download cancelled.');
      }
      if (!await bookFile(book).exists()) {
        await api.download(
          '/api/v1/books/${Uri.encodeComponent(book.id)}/file',
          bookFile(book),
          progress: (count, total) {
            downloading[book.id] = total == null || total == 0
                ? 0
                : count / total * .5;
            fraction();
            changed();
          },
          cancelled: () => _cancelled.contains(book.id),
          abortTrigger: abort.future,
        );
      }
      if (book.format == 'comic') {
        try {
          await get(
            '/api/v1/books/${Uri.encodeComponent(book.id)}/pages',
            cacheFirst: true,
          );
        } catch (_) {
          /* Page dimensions are optional; page downloads still work. */
        }
        var lastNotification = DateTime.fromMillisecondsSinceEpoch(0);
        for (var i = 1; i <= book.pages; i++) {
          if (_cancelled.contains(book.id) || _disposed) {
            throw const ApiFailure('Download cancelled.');
          }
          final page = pageFile(book.id, i);
          if (!await page.exists()) {
            await api.download(
              _pagePath(book.id, i),
              page,
              cancelled: () => _cancelled.contains(book.id),
              abortTrigger: abort.future,
            );
          }
          final header = await page
              .openRead(0, 16)
              .fold<List<int>>([], (all, chunk) => all..addAll(chunk));
          if (!portablePageBytes(header)) await this.page(book.id, i);
          downloading[book.id] = .5 + .5 * i / book.pages;
          if (DateTime.now().difference(lastNotification).inMilliseconds >=
                  100 ||
              i == book.pages) {
            fraction();
            changed();
            lastNotification = DateTime.now();
          }
        }
      }
      var size = 0;
      if (_cancelled.contains(book.id) || _disposed) {
        throw const ApiFailure('Download cancelled.');
      }
      await for (final file in bookDirectory(book.id).list()) {
        if (file is File &&
            !file.path.endsWith('.part') &&
            !file.path.endsWith('.part.json')) {
          size += await file.length();
        }
      }
      if (!_disposed) {
        store.saveDownload(profile.id, book, 'ready', size: size);
        if (!backgroundTransfer) {
          unawaited(
            DownloadNotifications.show(
              store,
              profile,
              book.id,
              completed: true,
            ),
          );
        }
      }
    } catch (e) {
      if (!_disposed &&
          (store.accountRemoved(profile.id) ||
              store.download(profile.id, book.id)?['status'] == 'cancelled')) {
        _pausing.remove(book.id);
        _cancelled.add(book.id);
      }
      if (!_disposed && leased) {
        final status = _pausing.contains(book.id)
            ? 'paused'
            : _cancelled.contains(book.id)
            ? 'cancelled'
            : 'failed';
        store.saveDownload(profile.id, book, status, error: e.toString());
        if (!backgroundTransfer && status == 'failed') {
          unawaited(
            DownloadNotifications.show(
              store,
              profile,
              book.id,
              completed: false,
            ),
          );
        }
      }
      if (_pausing.contains(book.id)) throw const _TransferPaused();
      rethrow;
    } finally {
      heartbeat?.cancel();
      if (leased) {
        try {
          store.releaseTransfer(profile.id, book.id, _transferOwner);
        } catch (_) {
          /* A closed foreground profile leaves a bounded lease for recovery. */
        }
      }
      _pausing.remove(book.id);
      downloading.remove(book.id);
      _downloadAborts.remove(book.id);
      changed();
    }
  }

  void cancelDownload(String id) {
    _pausing.remove(id);
    _cancelled.add(id);
    final abort = _downloadAborts[id];
    if (abort != null && !abort.isCompleted) abort.complete();
    final active = _activeTransfers.containsKey(id);
    _downloadQueue.removeWhere((b) => b.id == id);
    final task = active ? null : _downloadTasks.remove(id);
    if (task != null && !task.isCompleted) {
      task.completeError(const ApiFailure('Download cancelled.'));
    }
    final row = store.download(profile.id, id);
    if (row != null &&
        ['queued', 'downloading', 'paused'].contains(row['status'])) {
      store.saveDownload(profile.id, Book(object(row['book'])), 'cancelled');
    }
    onDownloadQueueChanged?.call();
    changed();
  }

  Future<void> removeDownload(String id) async {
    if (downloading.containsKey(id) || _downloadQueue.any((b) => b.id == id)) {
      throw const ApiFailure('Cancel the active download first.');
    }
    for (var i = 0; store.transferring(profile.id, id) && i < 10; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (store.transferring(profile.id, id)) {
      throw const ApiFailure('Wait for the active download to stop.');
    }
    final dir = bookDirectory(id);
    if (await dir.exists()) await dir.delete(recursive: true);
    store.deleteDownload(profile.id, id);
    onDownloadQueueChanged?.call();
    changed();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _lockTimer?.cancel();
    lockStatus.dispose();
    _komf?.dispose();
    _ocr?.close();
    if (_bubbles != null) unawaited(_bubbles!.close());
    documents.close();
    pageUpscaler.close();
    _cacheEvents?.cancel();
    _cacheTrim?.cancel();
    _taskQueueTimer?.cancel();
    _imageEventTimer?.cancel();
    _disposed = true;
    _cancelEvents();
    _refreshTimer?.cancel();
    _reconnect?.cancel();
    _eventReconnect?.cancel();
    _cancelled.addAll(downloading.keys);
    for (final abort in _downloadAborts.values) {
      if (!abort.isCompleted) abort.complete();
    }
    for (final book in _downloadQueue) {
      final task = _downloadTasks.remove(book.id);
      if (task != null && !task.isCompleted) {
        task.completeError(
          const ApiFailure('The server connection was closed.'),
        );
      }
    }
    _downloadQueue.clear();
    _imageRequests.close();
    _bytes.clear();
    _queryValues.clear();
    _queryDates.clear();
    _queryGenerations.clear();
    imageChanges.dispose();
    eventNotices.dispose();
    taskQueueStatus.dispose();
    catalogChanges.dispose();
    documentAnnotationChanges.dispose();
    browse.dispose();
    api.close();
    super.dispose();
  }
}

class TransferBusy implements Exception {
  const TransferBusy();
}

class _TransferPaused implements Exception {
  const _TransferPaused();
}
