import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kmreader/core/api.dart';
import 'package:kmreader/core/models.dart';
import 'package:kmreader/core/repository.dart';
import 'package:kmreader/core/store.dart';
import 'package:kmreader/features/catalog/komga_book_management_page.dart';
import 'package:kmreader/features/settings/companion_update_tab.dart';
import 'package:kmreader/features/settings/server_management_page.dart';
import 'package:kmreader/features/settings/komga_accounts_page.dart';
import 'package:kmreader/features/settings/server_protection_page.dart';
import 'package:kmreader/features/settings/komga_upload_page.dart';
import 'package:kmreader/features/settings/library_editor.dart';
import 'package:kmreader/features/settings/settings_style.dart';
import 'package:kmreader/ui/theme.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory directory;
  late LocalStore store;
  late Repository repository;
  late List<http.Request> requests;
  late bool legacy, rollback;
  late bool automatic, enrollment, added;
  setUp(() {
    directory = Directory.systemTemp.createTempSync('komga-admin-page-');
    store = LocalStore(sqlite3.openInMemory());
    requests = [];
    legacy = rollback = false;
    automatic = enrollment = added = false;
    var version = 1;
    final api = KomgaApi(
      Uri.parse('https://example.invalid'),
      authentication: Authentication.apiKey,
      credential: 'fixture',
      client: MockClient((request) async {
        requests.add(request);
        if (!legacy && request.url.path == '/kmreader-admin/v1/update') {
          if (request.method == 'POST') {
            if (!rollback) version = jsonDecode(request.body)['revision'];
            return http.Response('{"restarting":true}', 202);
          }
          return http.Response(
            jsonEncode({
              'managed': true,
              'revision': version,
              if (request.url.queryParameters['check'] == '1') 'available': 2,
            }),
            200,
          );
        }
        final result = switch ((request.method, request.url.path)) {
          ('GET', '/api/v1/stats/server') => {
            'tasks': {'types': []},
          },
          ('GET', '/kmreader-admin/v1/access') => {
            'revision': 'abc',
            'owner': 'owner',
            'gateway': true,
            'pending': false,
            'users': [
              {
                'id': 'owner',
                'email': 'owner@example.invalid',
                'roles': ['ADMIN'],
                'grants': [],
              },
              {
                'id': 'reader',
                'email': 'reader@example.invalid',
                'roles': ['USER', 'PAGE_STREAMING'],
                'base': {'all': true, 'libraryIds': []},
                'grants': ['libraries:library'],
              },
            ],
            'libraries': {'library': 'Books'},
            'rules': {
              'libraries:library': {
                'kind': 'libraries',
                'id': 'library',
                'name': 'Books',
              },
              'series:series': {
                'kind': 'series',
                'id': 'series',
                'name': 'Volumes',
                'libraryId': 'library',
              },
            },
          },
          ('POST', '/kmreader-admin/v1/access') => {'ok': true},
          ('GET', '/kmreader-admin/v1/libraries') => {
            'libraries': [
              {'id': 'library', 'name': 'My library'},
              if (added) {'id': 'new', 'name': 'New library'},
            ],
            'max_upload_bytes': 1024 * 1024,
            if (!legacy)
              'capabilities': {
                'folders': true,
                if (enrollment || automatic) 'enrollment': true,
                if (automatic) ...{
                  'automatic_libraries': true,
                  'library_roots': ['/books'],
                },
              },
          },
          ('POST', '/kmreader-admin/v1/library-folders') => jsonDecode(
            request.body,
          ),
          ('POST', '/api/v1/libraries') => {'id': 'new'},
          ('GET', '/api/v1/libraries') => [
            {'id': 'library', 'name': 'My library'},
            {'id': 'new', 'name': 'New library'},
            {'id': 'denied', 'name': 'Unavailable'},
          ],
          ('POST', '/kmreader-admin/v1/libraries/new/enroll') => {'id': 'new'},
          ('GET', '/kmreader-admin/v1/libraries/new/folders') => {
            'folders': [],
          },
          ('GET', '/kmreader-admin/v1/libraries/library/folders') => {
            'folders': request.url.queryParameters['parent'] == null
                ? ['Series A']
                : [],
          },
          ('POST', '/kmreader-admin/v1/libraries/library/folders') => {
            'folder': jsonDecode(request.body)['name'],
          },
          ('GET', '/api/v1/libraries/library') => {'root': '/srv/library'},
          ('POST', '/api/v1/filesystem') => {
            'directories': [
              {'name': 'Series A', 'path': '/srv/library/Series A'},
              {'name': 'Other library', 'path': '/srv/other-library'},
            ],
          },
          _ => null,
        };
        return http.Response(jsonEncode(result), result == null ? 404 : 200);
      }),
    );
    repository = Repository(
      profile: const ServerProfile(
        id: 'fixture',
        name: 'Fixture',
        url: 'https://example.invalid',
        email: '',
        authentication: Authentication.apiKey,
        admin: true,
      ),
      api: api,
      directory: directory,
      store: store,
    );
  });
  tearDown(() {
    repository.dispose();
    store.close();
    directory.deleteSync(recursive: true);
  });

  testWidgets('companion confirms installation and checks the live revision', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 620));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: CompanionUpdateTab(repository: repository)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Installed on server · r1'), findsOneWidget);
    expect(find.text('Available on GitHub · r2'), findsOneWidget);
    await tester.tap(find.text('Install update'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(requests, hasLength(1));
    await tester.tap(find.text('Install update'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Install update'),
      ),
    );
    await tester.pumpAndSettle();
    expect(requests.map((r) => r.method), ['GET', 'POST', 'GET']);
    expect(jsonDecode(requests[1].body), {'revision': 2});
    expect(requests.last.url.query, isEmpty);
    expect(find.text('Installed on server · r2'), findsOneWidget);
    expect(find.text('The service is up to date.'), findsOneWidget);
    expect(find.text('Install update'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a failed restart reports rollback and never repeats the update',
    (tester) async {
      rollback = true;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: CompanionUpdateTab(repository: repository)),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install update'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Install update'),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(
          'The previous version is still active. The update was not applied.',
        ),
        findsOneWidget,
      );
      expect(find.text('Installed on server · r1'), findsOneWidget);
      expect(requests.map((r) => r.method), ['GET', 'POST', 'GET']);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('old service offers one-time setup without posting', (
    tester,
  ) async {
    legacy = true;
    await tester.pumpWidget(
      MaterialApp(home: ServerManagementPage(repository: repository)),
    );
    await tester.pumpAndSettle();
    expect(find.text('Server administration'), findsOneWidget);
    await tester.tap(find.text('kmreader-admin'));
    await tester.pumpAndSettle();
    expect(find.text('Server setup instructions'), findsOneWidget);
    expect(find.text('Install update'), findsNothing);
    expect(
      requests.where((r) => r.url.path.endsWith('/update')).single.method,
      'GET',
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('admin creates a restricted reader at mobile width', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 740));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(Brightness.dark),
        home: KomgaAccountsPage(repository: repository),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Your account · Administrator'), findsOneWidget);
    await tester.tap(find.byTooltip('Create account'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), 'new@example.invalid');
    await tester.enterText(find.byType(TextField).at(1), 'synthetic');
    await tester.enterText(find.byType(TextField).at(2), 'synthetic');
    await tester.pumpAndSettle();
    await tester.dragUntilVisible(
      find.text('All libraries'),
      find.byType(ListView),
      const Offset(0, -180),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('All libraries'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    final body = jsonDecode(
      requests.singleWhere((r) => r.method == 'POST').body,
    );
    expect(body['action'], 'create');
    expect(body['allLibraries'], true);
    expect(body['roles'], ['USER', 'PAGE_STREAMING']);
    expect(body['grants'], isEmpty);
    expect(body['revision'], 'abc');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('server rules have their own editor at mobile width', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 780));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(home: ServerProtectionPage(repository: repository)),
    );
    await tester.pumpAndSettle();
    expect(find.text('Search accounts'), findsNothing);
    await tester.tap(find.text('Volumes'));
    await tester.pumpAndSettle();
    expect(find.text('Everyone'), findsOneWidget);
    final choices = find.byType(DropdownButton<String>);
    await tester.tap(choices.first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Require unlock').last);
    await tester.pumpAndSettle();
    await tester.tap(choices.last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Free access').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    final body = jsonDecode(
      requests.singleWhere((r) => r.method == 'POST').body,
    );
    expect(body, {
      'revision': 'abc',
      'action': 'protect',
      'kind': 'series',
      'id': 'series',
      'mode': 'lock',
      'exceptions': {'reader': 'free'},
    });
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('selected access edits only the chosen reader', (tester) async {
    await tester.binding.setSurfaceSize(const Size(850, 1080));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(home: KomgaAccountsPage(repository: repository)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('reader@example.invalid'));
    await tester.pumpAndSettle();
    expect(find.text('Protected content'), findsNothing);
    expect(find.text('Series · Volumes'), findsNothing);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    final body = jsonDecode(
      requests.singleWhere((r) => r.method == 'POST').body,
    );
    expect(body['id'], 'reader');
    expect(body['action'], 'update');
    expect(body['grants'], ['libraries:library']);
    expect(body.containsKey('password'), isFalse);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'unavailable target never silently selects a different destination',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: KomgaUploadPage(repository: repository, initialLibrary: 'new'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Update kmreader-admin'), findsOneWidget);
      expect(requests, hasLength(1));
      expect(find.text('Series A'), findsNothing);
      automatic = added = true;
      await tester.tap(find.byTooltip('Refresh libraries'));
      await tester.pumpAndSettle();
      expect(find.text('New library'), findsOneWidget);
      expect(
        requests.last.url.path,
        '/kmreader-admin/v1/libraries/new/folders',
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'creating a library prepares the suggested folder before the Komga POST',
    (tester) async {
      automatic = true;
      await tester.pumpWidget(
        MaterialApp(home: LibraryEditor(repository: repository)),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, 'My collection');
      await tester.pumpAndSettle();
      expect(find.text('/books/My collection'), findsOneWidget);
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      final posts = requests.where((r) => r.method == 'POST').toList();
      expect(posts.map((r) => r.url.path), [
        '/kmreader-admin/v1/library-folders',
        '/api/v1/libraries',
      ]);
      for (final request in posts) {
        expect(jsonDecode(request.body)['root'], '/books/My collection');
      }
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'choosing a new directory defers creation and preserves the custom path',
    (tester) async {
      automatic = true;
      await tester.pumpWidget(
        MaterialApp(home: LibraryEditor(repository: repository)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Browse'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('New folder'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField).last, 'Custom');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(TextField).first,
        'Other display name',
      );
      await tester.pumpAndSettle();
      expect(find.text('/books/Custom'), findsOneWidget);
      expect(requests.map((r) => r.url.path), [
        '/kmreader-admin/v1/libraries',
        '/api/v1/filesystem',
      ]);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'older enrollment service accepts missing destinations before offering them',
    (tester) async {
      enrollment = true;
      await tester.pumpWidget(
        MaterialApp(
          home: KomgaUploadPage(repository: repository, initialLibrary: 'new'),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        requests.last.url.path,
        '/kmreader-admin/v1/libraries/new/folders',
      );
      expect(find.text('New library'), findsOneWidget);
      expect(find.text('Unavailable'), findsNothing);
      expect(requests.where((r) => r.method == 'POST').map((r) => r.url.path), [
        '/kmreader-admin/v1/libraries/new/enroll',
        '/kmreader-admin/v1/libraries/denied/enroll',
      ]);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'compact dark destination keeps navigation, empty state and creation separate',
    (tester) async {
      automatic = true;
      await tester.binding.setSurfaceSize(const Size(340, 740));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: settingsTheme(appTheme(Brightness.dark)),
          home: KomgaUploadPage(repository: repository),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Series A'));
      await tester.pumpAndSettle();
      expect(
        tester.getBottomLeft(find.text('No subfolders')).dy + 16,
        lessThan(tester.getTopLeft(find.text('New folder')).dy),
      );
      await tester.tap(find.byTooltip('Library root'));
      await tester.pumpAndSettle();
      added = true;
      await tester.tap(find.byTooltip('Refresh libraries'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('My library'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('New library').last);
      await tester.pumpAndSettle();
      expect(
        requests.last.url.path,
        '/kmreader-admin/v1/libraries/new/folders',
      );
      expect(find.text('Series A'), findsNothing);
      expect(requests.every((r) => r.method == 'GET'), isTrue);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'opening upload page only loads destinations and cannot upload without file selection',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(home: KomgaUploadPage(repository: repository)),
      );
      await tester.pumpAndSettle();
      expect(find.text('Series folder'), findsOneWidget);
      expect(find.text('Series A'), findsOneWidget);
      expect(find.text('Choose files'), findsOneWidget);
      expect(requests.map((r) => r.method).toList(), ['GET', 'GET']);
      final button = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Upload to Komga'),
      );
      expect(button.onPressed, isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('a folder is created from the selected library', (tester) async {
    await tester.pumpWidget(
      MaterialApp(home: KomgaUploadPage(repository: repository)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('New folder'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).last, 'New series');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('New series'), findsOneWidget);
    final created = requests.singleWhere((r) => r.method == 'POST');
    expect(jsonDecode(created.body), {'name': 'New series', 'parent': ''});
    expect(requests.last.url.queryParameters['parent'], 'New series');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('older upload companion can list folders through Komga', (
    tester,
  ) async {
    legacy = true;
    await tester.pumpWidget(
      MaterialApp(home: KomgaUploadPage(repository: repository)),
    );
    await tester.pumpAndSettle();
    expect(find.text('Series A'), findsOneWidget);
    expect(find.text('Other library'), findsNothing);
    expect(jsonDecode(requests.last.body), {
      'path': '/srv/library',
      'showFiles': false,
    });
    await tester.tap(find.text('New folder'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).last, 'New series');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(
      find.text('Folder will be created with the first upload.'),
      findsOneWidget,
    );
    expect(requests.length, 3);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a long upload list scrolls while the send button stays fixed', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1024, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    store.setSetting('komgaUpload:fixture', [
      for (var i = 0; i < 50; i++)
        {
          'operation': {
            'id': 'operation-$i',
            'library': 'library',
            'folder': 'Series A',
            'filename': 'Volume $i.cbz',
            'size': 1024,
          },
          'receipt': {'status': 'uploaded', 'scan_requested': true},
        },
    ]);
    await tester.pumpWidget(
      MaterialApp(home: KomgaUploadPage(repository: repository)),
    );
    await tester.pumpAndSettle();
    final send = find.widgetWithText(FilledButton, 'Upload to Komga');
    final queue = find.byKey(const ValueKey('komga-upload-queue'));
    final scrollable = find.descendant(
      of: queue,
      matching: find.byType(Scrollable),
    );
    final buttonRect = tester.getRect(send);
    expect(buttonRect.bottom, lessThan(700));
    expect(tester.getSize(queue).height, lessThanOrEqualTo(420));
    await tester.scrollUntilVisible(
      find.text('Volume 49.cbz'),
      340,
      scrollable: scrollable,
    );
    expect(tester.getRect(send), buttonRect);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'delete names the volume and cancelling confirmation never contacts server',
    (tester) async {
      final book = CatalogItem('books', {
        'id': 'book',
        'metadata': {'title': 'Selected volume'},
      });
      await tester.pumpWidget(
        MaterialApp(
          home: KomgaBookManagementPage(repository: repository, item: book),
        ),
      );
      await tester.tap(find.text('Delete from Komga'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Selected volume\n\n'), findsOneWidget);
      expect(find.textContaining('every user'), findsOneWidget);
      expect(requests, isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(requests, isEmpty);
      expect(find.text('Manage on Komga'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
