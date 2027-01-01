import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'server_dns.dart';
import 'page_motion.dart';

typedef Json = Map<String, dynamic>;

List<String> serverSort(String kind, String value) =>
    value.split('|').map((part) {
      final pieces = part.split(',');
      final field = kind == 'books'
          ? ({
                  'metadata.titleSort': 'metadata.title',
                  'created': 'createdDate',
                  'lastModified': 'lastModifiedDate',
                }[pieces.first] ??
                pieces.first)
          : pieces.first;
      return [field, ...pieces.skip(1)].join(',');
    }).toList();
Object sortQuery(String kind, String value) {
  final fields = serverSort(kind, value);
  return fields.length == 1 ? fields.single : fields;
}

String sortFields(String kind, String value) => serverSort(kind, value)
    .map((part) {
      final end = part.lastIndexOf(',');
      return end < 0 ? part : part.substring(0, end);
    })
    .join('|');

Json object(dynamic value) =>
    value is Map ? Map<String, dynamic>.from(value) : {};
int integer(dynamic value, [int fallback = 0]) =>
    value is num ? value.toInt() : fallback;
String text(dynamic value, [String fallback = '']) =>
    value is String ? value : fallback;

Uri normalizeServerUrl(String input) {
  var value = input.trim();
  if (!value.contains('://')) value = 'https://$value';
  final uri = Uri.tryParse(value);
  if (uri == null ||
      !['http', 'https'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    throw const FormatException(
      'Enter an HTTP or HTTPS server address without credentials, query, or fragment.',
    );
  }
  return uri.replace(path: uri.path.replaceFirst(RegExp(r'/+$'), ''));
}

enum Authentication { password, apiKey }

class ServerProfile {
  const ServerProfile({
    required this.id,
    required this.name,
    required this.url,
    required this.email,
    required this.authentication,
    this.admin = false,
    this.apiKeyId,
    this.managedKey = false,
    this.userId,
    this.source = 'komga',
    this.isProtected = false,
    this.credentialSlot,
    this.dns = systemDns,
  });
  final String id, name, url, email;
  final Authentication authentication;
  final bool admin;
  final String? apiKeyId;
  final bool managedKey;
  final String? userId;
  final String source;
  final bool isProtected;
  final String? credentialSlot;
  final ServerDns dns;
  String get credentialKey => credentialSlot ?? id;
  bool get isKindle => source == 'kindle';
  factory ServerProfile.fromJson(Json j) => ServerProfile(
    id: j['id'],
    name: j['name'],
    url: j['url'],
    email: j['email'],
    authentication: Authentication.values.byName(j['authentication']),
    admin: j['admin'] == true,
    apiKeyId: j['apiKeyId'] as String?,
    managedKey: j['managedKey'] == true,
    userId: j['userId'] as String?,
    source: j['source'] == 'kindle' ? 'kindle' : 'komga',
    isProtected: j['protected'] == true,
    credentialSlot: j['credentialSlot'] as String?,
    dns: readServerDns(j),
  );
  Json toJson() => {
    'id': id,
    'name': name,
    'url': url,
    'email': email,
    'authentication': authentication.name,
    'admin': admin,
    'apiKeyId': apiKeyId,
    'managedKey': managedKey,
    'userId': userId,
    if (isKindle) 'source': source,
    if (isProtected) 'protected': true,
    if (credentialSlot != null) 'credentialSlot': credentialSlot,
    if (dns.mode != DnsMode.system) 'dnsMode': dns.mode.name,
    if (dns.mode == DnsMode.manual) 'lanIp': dns.value,
    if (dns.mode == DnsMode.custom) 'dohEndpoint': dns.value,
  };
  static String identity(Uri url, String userId) =>
      sha256.convert(utf8.encode('$url\n$userId')).toString();
}

class Book {
  Book(this.json);
  final Json json;
  String get id => text(json['id']);
  String get seriesId => text(json['seriesId']);
  String get libraryId => text(json['libraryId']);
  String get title => text(metadata['title'], text(json['name']));
  String get seriesTitle => text(json['seriesTitle']);
  String get number => text(metadata['number']);
  Json get metadata => object(json['metadata']);
  Json get media => object(json['media']);
  Json get progress => object(json['readProgress']);
  int get pages => integer(media['pagesCount']);
  bool get estimatedPages => media['pagesCountEstimated'] == true;
  String get pageCountLabel =>
      pages > 0 ? '${estimatedPages ? '~' : ''}$pages' : '—';
  int get page => integer(progress['page']);
  bool get completed => progress['completed'] == true;
  String get format =>
      text(media['mediaType']).toLowerCase().contains('pdf') ||
          text(media['mediaProfile']).toLowerCase() == 'pdf' ||
          text(json['name']).toLowerCase().endsWith('.pdf')
      ? 'pdf'
      : text(media['mediaType']).toLowerCase().contains('epub') ||
            text(media['mediaProfile']).toLowerCase() == 'epub' ||
            text(json['name']).toLowerCase().endsWith('.epub')
      ? 'epub'
      : 'comic';
  double get fraction => completed
      ? 1
      : pages == 0
      ? 0
      : (page / pages).clamp(0, 1);
  Book withProgress(Json? progress) =>
      Book({...json, 'readProgress': progress});
}

class CatalogItem {
  CatalogItem(this.kind, this.json, {this.readListId});
  final String? readListId;
  final String kind;
  final Json json;
  String get id => text(json['id']);
  String get title =>
      text(object(json['metadata'])['title'], text(json['name']));
  String get subtitle => kind == 'books'
      ? text(json['seriesTitle'])
      : '${integer(json[kind == 'collections' ? 'seriesCount' : 'booksCount'], (json[kind == 'collections' ? 'seriesIds' : 'bookIds'] as List?)?.length ?? 0)}';
  String get thumbnail => '/api/v1/$kind/${Uri.encodeComponent(id)}/thumbnail';
  Book get book => Book(json);
}

class CatalogPage {
  CatalogPage(this.items, this.last, this.total);
  final List<CatalogItem> items;
  final bool last;
  final int total;
  factory CatalogPage.parse(String kind, dynamic data) {
    final j = object(data);
    final values = data is List ? data : (j['content'] as List? ?? []);
    return CatalogPage(
      values.map((v) => CatalogItem(kind, object(v))).toList(),
      data is List || j['last'] == true,
      integer(j['totalElements'], values.length),
    );
  }
}

enum ReadingMode { paged, vertical, webtoon }

enum ReadingDirection { ltr, rtl }

class ReaderPreferences {
  const ReaderPreferences({
    this.mode = ReadingMode.paged,
    this.direction = ReadingDirection.ltr,
    this.spread = false,
    this.rotation = 0,
    this.background = 'black',
    this.fit = 'contain',
    this.tapMode = 'default',
    this.tapInversion = 'auto',
    this.preload = 'balanced',
    this.animate = true,
    this.transition = 'cover',
    this.motion = const PageMotion(),
    this.splitWide = 'none',
    this.useSeriesDirection = true,
    this.borderCrop = 'disabled',
    this.doubleTapZoom = 2,
    this.soloCover = false,
    this.pageLayout = 'single',
    this.showPageNumber = true,
    this.showPageShadow = false,
    this.controlsGradient = true,
    this.showProgress = false,
    this.showTapHints = false,
    this.doubleTapEnabled = true,
    this.webtoonWidth = 100,
    this.tapScroll = 80,
    this.liveText = false,
    this.imageContextMenu = true,
    this.extendIntoCutout = false,
  });
  final ReadingMode mode;
  final ReadingDirection direction;
  final bool spread;
  final int rotation;
  final String background, fit;
  final String tapMode, tapInversion, preload;
  final bool animate;
  final String transition;
  final PageMotion motion;
  final String splitWide;
  final bool useSeriesDirection;
  final String borderCrop;
  final double doubleTapZoom;
  final bool soloCover;
  final String pageLayout;
  final bool showPageNumber;
  final bool showPageShadow;
  final bool controlsGradient;
  final bool showProgress;
  final bool showTapHints;
  final bool doubleTapEnabled;
  final double webtoonWidth;
  final double tapScroll;
  final bool liveText;
  final bool imageContextMenu;
  final bool extendIntoCutout;
  factory ReaderPreferences.fromJson(Json j) => ReaderPreferences(
    mode: ReadingMode.values.firstWhere(
      (v) => v.name == j['mode'],
      orElse: () => ReadingMode.paged,
    ),
    direction: j['direction'] == 'rtl'
        ? ReadingDirection.rtl
        : ReadingDirection.ltr,
    spread: j['spread'] == true,
    rotation: integer(j['rotation']),
    background: text(j['background'], 'black'),
    fit: text(j['fit'], 'contain'),
    tapMode: text(j['tapMode'], 'default'),
    tapInversion: text(j['tapInversion'], 'auto'),
    preload: text(j['preload'], 'balanced'),
    animate: j['animate'] != false,
    motion: PageMotion.fromJson(j),
    transition: ['cover', 'slide', 'curl'].contains(j['transition'])
        ? j['transition'] as String
        : j.containsKey('animate')
        ? 'slide'
        : 'cover',
    splitWide: text(j['splitWide'], 'none'),
    useSeriesDirection: j['useSeriesDirection'] != false,
    borderCrop: ['conservative', 'aggressive'].contains(j['borderCrop'])
        ? j['borderCrop'] as String
        : 'disabled',
    doubleTapZoom:
        (j['doubleTapZoom'] is num
                ? (j['doubleTapZoom'] as num).toDouble()
                : 2.0)
            .clamp(1, 8),
    soloCover: j['soloCover'] == true,
    pageLayout: text(j['pageLayout'], 'single'),
    showPageNumber: j['showPageNumber'] != false,
    showPageShadow: j['showPageShadow'] == true,
    controlsGradient: j['controlsGradient'] != false,
    showProgress: j['showProgress'] == true,
    showTapHints: j['showTapHints'] == true,
    doubleTapEnabled: j['doubleTapEnabled'] != false,
    webtoonWidth:
        (j['webtoonWidth'] is num && (j['webtoonWidth'] as num).isFinite
                ? (j['webtoonWidth'] as num).toDouble()
                : 100.0)
            .clamp(50, 100),
    tapScroll:
        (j['tapScroll'] is num && (j['tapScroll'] as num).isFinite
                ? (j['tapScroll'] as num).toDouble()
                : 80.0)
            .clamp(25, 100),
    liveText: j['liveText'] == true,
    imageContextMenu: j['imageContextMenu'] != false,
    extendIntoCutout: j['extendIntoCutout'] == true,
  );
  Json toJson() => {
    'mode': mode.name,
    'direction': direction.name,
    'spread': spread,
    'rotation': rotation,
    'background': background,
    'fit': fit,
    'tapMode': tapMode,
    'tapInversion': tapInversion,
    'preload': preload,
    'animate': animate,
    'transition': transition,
    ...motion.toJson(),
    'splitWide': splitWide,
    'useSeriesDirection': useSeriesDirection,
    'borderCrop': borderCrop,
    'doubleTapZoom': doubleTapZoom,
    'soloCover': soloCover,
    'pageLayout': pageLayout,
    'showPageNumber': showPageNumber,
    'showPageShadow': showPageShadow,
    'controlsGradient': controlsGradient,
    'showProgress': showProgress,
    'showTapHints': showTapHints,
    'doubleTapEnabled': doubleTapEnabled,
    'webtoonWidth': webtoonWidth,
    'tapScroll': tapScroll,
    'liveText': liveText,
    'imageContextMenu': imageContextMenu,
    'extendIntoCutout': extendIntoCutout,
  };
  ReaderPreferences copy({
    ReadingMode? mode,
    ReadingDirection? direction,
    bool? spread,
    int? rotation,
    String? background,
    String? fit,
    String? tapMode,
    String? tapInversion,
    String? preload,
    bool? animate,
    String? transition,
    PageMotion? motion,
    String? splitWide,
    bool? useSeriesDirection,
    String? borderCrop,
    double? doubleTapZoom,
    bool? soloCover,
    String? pageLayout,
    bool? showPageNumber,
    bool? showPageShadow,
    bool? controlsGradient,
    bool? showProgress,
    bool? showTapHints,
    bool? doubleTapEnabled,
    double? webtoonWidth,
    double? tapScroll,
    bool? liveText,
    bool? imageContextMenu,
    bool? extendIntoCutout,
  }) => ReaderPreferences(
    mode: mode ?? this.mode,
    direction: direction ?? this.direction,
    spread: spread ?? this.spread,
    rotation: rotation ?? this.rotation,
    background: background ?? this.background,
    fit: fit ?? this.fit,
    tapMode: tapMode ?? this.tapMode,
    tapInversion: tapInversion ?? this.tapInversion,
    preload: preload ?? this.preload,
    animate: animate ?? this.animate,
    transition: transition ?? this.transition,
    motion: motion ?? this.motion,
    splitWide: splitWide ?? this.splitWide,
    useSeriesDirection: useSeriesDirection ?? this.useSeriesDirection,
    borderCrop: borderCrop ?? this.borderCrop,
    doubleTapZoom: doubleTapZoom ?? this.doubleTapZoom,
    soloCover: soloCover ?? this.soloCover,
    pageLayout:
        pageLayout ??
        (spread == null
            ? this.pageLayout
            : spread
            ? 'dual-forced'
            : 'single'),
    showPageNumber: showPageNumber ?? this.showPageNumber,
    showPageShadow: showPageShadow ?? this.showPageShadow,
    controlsGradient: controlsGradient ?? this.controlsGradient,
    showProgress: showProgress ?? this.showProgress,
    showTapHints: showTapHints ?? this.showTapHints,
    doubleTapEnabled: doubleTapEnabled ?? this.doubleTapEnabled,
    webtoonWidth: webtoonWidth ?? this.webtoonWidth,
    tapScroll: tapScroll ?? this.tapScroll,
    liveText: liveText ?? this.liveText,
    imageContextMenu: imageContextMenu ?? this.imageContextMenu,
    extendIntoCutout: extendIntoCutout ?? this.extendIntoCutout,
  );
}

ReaderPreferences seriesReaderPreferences(
  ReaderPreferences preferences,
  Json metadata,
) {
  if (!preferences.useSeriesDirection) return preferences;
  return switch (text(metadata['readingDirection']).trim().toUpperCase()) {
    'LEFT_TO_RIGHT' => preferences.copy(
      direction: ReadingDirection.ltr,
      mode: ReadingMode.paged,
    ),
    'RIGHT_TO_LEFT' => preferences.copy(
      direction: ReadingDirection.rtl,
      mode: ReadingMode.paged,
    ),
    'VERTICAL' => preferences.copy(
      direction: ReadingDirection.ltr,
      mode: ReadingMode.vertical,
    ),
    'WEBTOON' => preferences.copy(
      direction: ReadingDirection.ltr,
      mode: ReadingMode.webtoon,
    ),
    _ => preferences,
  };
}
