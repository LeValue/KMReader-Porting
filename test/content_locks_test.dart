import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kmreader/core/api.dart';
import 'package:kmreader/core/app_controller.dart';
import 'package:kmreader/core/catalog_tools.dart';
import 'package:kmreader/core/content_locks.dart';
import 'package:kmreader/core/device_lock.dart';
import 'package:kmreader/core/models.dart';
import 'package:kmreader/core/store.dart';
import 'package:kmreader/features/catalog/catalog_page.dart';
import 'package:kmreader/features/local/local_library_page.dart';
import 'package:kmreader/features/offline/downloads_page.dart';
import 'package:kmreader/ui/content_lock.dart';
import 'package:kmreader/ui/device_lock_gate.dart';
import 'package:kmreader/ui/shell.dart';
import 'package:sqlite3/sqlite3.dart';

import 'device_lock_test.dart' show Auth;
import 'widget_test.dart' show FixtureRepository, MemoryVault;

void main() {
  const profile = ServerProfile(
    id: 'profile',
    name: 'Test',
    url: 'https://example.invalid',
    email: '',
    authentication: Authentication.apiKey,
  );
  final library = CatalogItem('libraries', {
    'id': 'l',
    'name': 'Private shelf',
  });
  final series = CatalogItem('series', {
    'id': 's',
    'name': 'Private series',
    'libraryId': 'l',
  });
  final book = CatalogItem('books', {
    'id': 'b',
    'name': 'Private book',
    'libraryId': 'l',
    'seriesId': 's',
    'seriesTitle': series.title,
    'media': {'pagesCount': 10},
  });
  final sibling = CatalogItem('books', {...book.json, 'id': 'other'});
  const hidden = LockAppearance(hide: true);
  const plain = LockAppearance(blur: false, maskTitle: false);
  late LocalStore store;
  late ContentLocks locks;
  setUp(() {
    store = LocalStore(sqlite3.openInMemory());
    locks = store.contentPrivacy.forProfile(profile.id);
  });
  tearDown(() => store.close());

  test(
    'book > series > library > global defaults, including temporary grants',
    () {
      locks.save(library, null);
      expect(locks.appearance(book)!.blur, isTrue);
      expect(locks.appearance(series)!.maskTitle, isTrue);
      locks.privacy.setDefaults(hidden);
      expect(locks.visible(book), isFalse);
      locks.save(series, const LockAppearance(maskTitle: false));
      locks.save(book, plain);
      expect(locks.visible(library), isFalse);
      expect(locks.visible(book), isTrue);
      expect(locks.accessible(book), isFalse);
      expect(locks.appearance(book)!.blur, isFalse);
      expect(locks.appearance(sibling)!.blur, isTrue);
      locks.save(book, null);
      locks.grant(series);
      expect(locks.accessible(sibling), isTrue);
      expect(locks.accessible(book), isFalse);
      expect(locks.appearance(book)!.maskTitle, isFalse);
      locks.grant(book);
      expect(locks.protected(book), isTrue);
      expect(locks.accessible(book), isTrue);
      locks.relock(library);
      expect(locks.accessible(book), isFalse);
      locks.privacy.relock();
      locks.remove(series);
      expect(locks.visible(book), isFalse);
      locks.remove(library);
      expect(locks.accessible(sibling), isTrue);
      expect(locks.accessible(book), isFalse);
      locks.remove(book);
      expect(locks.accessible(book), isTrue);
    },
  );

  test('rules persist by account and kind, grants never persist', () {
    locks.save(book, null);
    locks.privacy.setDefaults(hidden);
    final second = locks.privacy.forProfile('second');
    expect(second.accessible(book), isTrue);
    second.save(series, null);
    expect(second.visible(book), isFalse);
    expect(locks.accessible(CatalogItem('series', {'id': book.id})), isTrue);
    locks.grantAll();
    expect(second.accessible(book), isFalse);
    final restored = ContentPrivacy(store).forProfile(profile.id);
    expect(restored.visible(book), isFalse);
    expect(restored.hasGrants, isFalse);
    store.removeServer(profile.id);
    expect(locks.privacy.sensitive, isFalse);
    expect(ContentPrivacy(store).forProfile(profile.id).rules, isEmpty);
    expect(ContentPrivacy(store).forProfile('second').visible(book), isFalse);
  });

  test('incomplete offline links use cached book and series parents', () {
    store.cacheItems(profile.id, [
      series,
      CatalogItem('books', {'id': book.id, 'seriesId': series.id}),
    ]);
    locks.save(library, hidden);
    expect(locks.visible(CatalogItem('books', {'id': book.id})), isFalse);
    expect(locks.visible(CatalogItem('series', {'id': series.id})), isFalse);
    expect(
      locks.visible(CatalogItem('books', {'id': book.id, 'libraryId': 'new'})),
      isTrue,
    );
  });

  late FixtureRepository repository;
  late Auth auth;
  late DeviceLock device;
  Future<void> start(
    WidgetTester tester,
    Widget Function() home, {
    MockClient? client,
  }) async {
    final directory = Directory.systemTemp.createTempSync();
    repository = FixtureRepository(
      profile: profile,
      store: store,
      directory: directory,
      api: KomgaApi(
        Uri.parse(profile.url),
        authentication: profile.authentication,
        credential: '',
        client: client,
      ),
    );
    if (client == null) repository.setOffline(true);
    auth = Auth();
    device = DeviceLock(store, auth);
    addTearDown(() {
      repository.dispose();
      device.dispose();
      directory.deleteSync(recursive: true);
    });
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => DeviceLockGate(lock: device, child: child!),
        home: home(),
      ),
    );
    for (final width in [128, 256, 512, 1024]) {
      await tester.runAsync(
        () => precacheImage(
          ResizeImage.resizeIfNeeded(
            width,
            null,
            MemoryImage(FixtureRepository.bytes),
          ),
          tester.element(find.byType(Scaffold).first),
        ),
      );
    }
    await tester.pumpAndSettle();
  }

  testWidgets(
    'grid, list and accessibility hide labels, cancelled unlock blocks picking',
    (tester) async {
      store.cacheBooks(profile.id, [book]);
      locks.save(series, null);
      CatalogItem? picked;
      await start(
        tester,
        () => Scaffold(
          body: CatalogPageView(
            repository: repository,
            kind: 'books',
            onItemPicked: (item) => picked = item,
          ),
        ),
      );
      expect(find.text(book.title), findsNothing);
      expect(find.bySemanticsLabel(RegExp('Private')), findsNothing);
      expect(find.byType(ImageFiltered), findsOneWidget);
      await tester.tap(find.byTooltip('Layout'));
      await tester.pumpAndSettle();
      expect(find.text(series.title), findsNothing);
      expect(find.text(book.title), findsNothing);
      auth.answer = false;
      await tester.tap(find.text('Locked content'));
      await tester.pumpAndSettle();
      expect(picked, isNull);
      expect(locks.hasGrants, isFalse);
      auth.answer = true;
      await tester.tap(find.text('Locked content'));
      await tester.pumpAndSettle();
      expect(picked?.id, book.id);
      expect(auth.calls, 2);
      expect(find.text(book.title), findsOneWidget);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      expect(device.locked, isTrue);
      auth.answer = false;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text(book.title), findsNothing);
      expect(device.locked, isTrue);
      auth.answer = true;
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(device.locked, isFalse);
      locks.privacy.relock();
      await tester.pumpAndSettle();
      expect(find.text(book.title), findsNothing);
      locks.privacy.setDefaults(hidden);
      await tester.pumpAndSettle();
      expect(find.text('Locked content'), findsNothing);
      expect(find.byType(ImageFiltered), findsNothing);
    },
  );
  testWidgets(
    'authenticated editor and management restore a completely hidden book',
    (tester) async {
      await start(
        tester,
        () => Scaffold(
          appBar: AppBar(
            actions: [ContentLockButton(repository: repository, item: book)],
          ),
          body: ContentLockSettings(repository: repository),
        ),
      );
      Future<void> tap(String label) async {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }

      await tester.tap(find.byTooltip('Lock content'));
      await tester.pumpAndSettle();
      expect(locks.privacy.sensitive, isTrue);
      await tap('Default');
      await tap('Hide from catalogs');
      await tap('Save');
      expect(locks.visible(book), isFalse);
      expect(locks.privacy.sensitive, isFalse);
      expect(find.text(book.title), findsNothing);
      auth.answer = false;
      await tap('Unlock or edit protected content');
      expect(find.text(book.title), findsNothing);
      auth.answer = true;
      await tap('Unlock or edit protected content');
      await tap(book.title);
      await tap('Done');
      expect(locks.accessible(book), isTrue);
      await tap('Lock all again');
      expect(locks.visible(book), isFalse);
      await tap('Unlock or edit protected content');
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byTooltip('Edit content lock'),
        ),
      );
      await tester.pumpAndSettle();
      final remove = find.ancestor(
        of: find.text('Remove lock'),
        matching: find.bySubtype<TextButton>(),
      );
      expect(
        tester.getCenter(remove).dx,
        closeTo(tester.getCenter(find.byType(AlertDialog).last).dx, 0.5),
      );
      await tap('Remove lock');
      await tap('Done');
      expect(locks.protected(book), isFalse);
    },
  );
  testWidgets(
    'library rows show status only and the detail page edits the lock',
    (tester) async {
      final other = CatalogItem('libraries', {
        'id': 'public',
        'name': 'Public shelf',
      });
      locks.save(library, plain);
      late AppController app;
      await start(
        tester,
        () {
          app = AppController(
            store: store,
            directory: repository.directory,
            vault: MemoryVault(),
          );
          return AppShell(app: app, repository: repository);
        },
        client: MockClient(
          (request) async => http.Response(
            jsonEncode(
              request.url.path.endsWith('/libraries')
                  ? [library.json, other.json]
                  : {'content': [], 'last': true, 'totalElements': 0},
            ),
            200,
          ),
        ),
      );
      addTearDown(app.dispose);

      Future<void> tap(Finder finder) async {
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      await tap(find.text('Library'));
      await tap(find.text('Libraries'));
      Widget? indicator(CatalogItem item) => tester
          .widget<ListTile>(find.widgetWithText(ListTile, item.title))
          .trailing;
      expect(indicator(other), isNull);
      expect((indicator(library) as Icon).icon, Icons.lock_outline);
      expect(find.byType(ContentLockButton), findsNothing);
      await tap(find.text(other.title));
      expect(find.byTooltip('Lock content'), findsOneWidget);
      expect(auth.calls, 0);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tap(find.text(library.title));
      expect(auth.calls, 1);
      expect(find.byTooltip('Edit content lock'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect((indicator(library) as Icon).icon, Icons.lock_open_outlined);
      await tap(find.text(library.title));
      await tap(find.byTooltip('Edit content lock'));
      await tap(find.text('Remove lock'));
      expect(find.byTooltip('Lock content'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(indicator(library), isNull);
    },
  );

  testWidgets('pagination loads past a completely hidden first page', (
    tester,
  ) async {
    locks.save(library, hidden);
    final requested = <int>[];
    await start(
      tester,
      () => Scaffold(
        body: CatalogPageView(repository: repository, kind: 'books'),
      ),
      client: MockClient((request) async {
        final page = int.parse(request.url.queryParameters['page']!);
        requested.add(page);
        return http.Response(
          jsonEncode({
            'content': page == 0
                ? List.generate(40, (i) => {...book.json, 'id': 'book-$i'})
                : [
                    {
                      'id': 'public',
                      'name': 'Public book',
                      'libraryId': 'other',
                    },
                  ],
            'last': page == 1,
            'totalElements': 41,
          }),
          200,
        );
      }),
    );
    expect(requested, [0, 1]);
    expect(find.text('Public book'), findsOneWidget);
    expect(find.text(book.title), findsNothing);
  });

  testWidgets('a series action skips individually protected books', (
    tester,
  ) async {
    store.cacheBooks(profile.id, [book, sibling]);
    locks.save(book, plain);
    await start(tester, () => const Scaffold());
    await CatalogTools(repository).batchProgress([series], true);
    expect(store.progress(profile.id, book.id), isNull);
    expect(store.progress(profile.id, sibling.id)?['completed'], isTrue);
  });

  testWidgets(
    'download rows and errors follow rules without deleting the download',
    (tester) async {
      store.saveDownload(
        profile.id,
        book.book,
        'failed',
        error: 'Private error',
      );
      locks.save(library, null);
      await start(tester, () => DownloadsPage(repository: repository));
      expect(find.text('Locked content'), findsOneWidget);
      expect(find.text('Private error'), findsNothing);
      locks.privacy.setDefaults(hidden);
      await tester.pumpAndSettle();
      expect(find.text('Locked content'), findsNothing);
      expect(store.download(profile.id, book.id), isNotNull);
      locks.grant(library);
      await tester.pumpAndSettle();
      expect(find.text(book.title), findsOneWidget);
      expect(find.text('Private error'), findsOneWidget);
    },
  );

  testWidgets('changing the default leaves an explicit exception intact', (
    tester,
  ) async {
    locks.save(library, null);
    locks.save(book, plain);
    await start(tester, () => ContentLockSettings(repository: repository));
    await tester.tap(find.text('Default visibility'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hide from catalogs'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(locks.visible(sibling), isFalse);
    expect(locks.visible(book), isTrue);
    expect(locks.accessible(book), isFalse);
    expect(auth.calls, 1);
  });

  testWidgets(
    'standalone local books respect their own locks on narrow screens',
    (tester) async {
      late AppController app;
      await start(tester, () {
        app = AppController(
          store: store,
          directory: repository.directory,
          vault: MemoryVault(),
        );
        app.localLibrary.locks.save(book, hidden);
        store.db.execute('INSERT INTO local_books(id,value) VALUES(?,?)', [
          book.id,
          jsonEncode(book.json),
        ]);
        return LocalLibraryPage(app: app, standalone: true);
      });
      addTearDown(app.dispose);
      addTearDown(app.localFolders.dispose);
      addTearDown(app.localLibrary.dispose);
      tester.view.physicalSize = const Size(320, 640);
      await tester.pumpAndSettle();
      expect(find.text(book.title), findsNothing);
      expect(locks.accessible(book), isTrue);
      await tester.tap(find.byIcon(Icons.lock_outline));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Unlock all'));
      await tester.pumpAndSettle();
      expect(find.text(book.title), findsOneWidget);
      expect(find.text('Import Files'), findsOneWidget);
      expect(auth.calls, 1);
    },
  );
}
