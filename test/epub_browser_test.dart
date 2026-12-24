import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kmreader/core/api.dart';
import 'package:kmreader/core/models.dart';
import 'package:kmreader/core/repository.dart';
import 'package:kmreader/core/store.dart';
import 'package:kmreader/features/reader/epub_document.dart';
import 'package:kmreader/features/reader/epub_host.dart';
import 'package:kmreader/features/reader/epub_session.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/epub_fixture.dart';

void main() {
  // Capture the real transport before widget-test HTTP overrides are installed.
  final client = HttpClient();
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDownAll(client.close);
  late Directory directory;
  setUp(() => directory = Directory.systemTemp.createTempSync('epub-browser-'));
  tearDown(() => directory.deleteSync(recursive: true));
  test('Kindle Unicode positions survive restore, reflow and page navigation', () async {
    final text =
        '😀 old words. ${List.filled(500, 'Accenti città e navigazione. ').join()}';
    final document = EpubDocument.open(
      fixture(
        directory,
        resources: {
          'OPS/one.xhtml': utf8.encode(
            '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Positions</title></head><body><p id="mapped" data-kmreader-kindle-position="100" data-kmreader-kindle-length="${text.runes.length}">$text</p></body></html>',
          ),
          'OPS/two.xhtml': utf8.encode(
            '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Second chapter</title></head><body><p id="mapped-next" data-kmreader-kindle-position="20000" data-kmreader-kindle-length="${text.runes.length}">$text</p></body></html>',
          ),
        },
      ).path,
    );
    final host = await EpubHost.open(
      document,
      filePath: '${directory.path}/browser.epub',
    );
    try {
      final result = await Process.run('python3', [
        'tool/kindle_reader_smoke.py',
        host.reader.toString(),
        jsonEncode({
          'url': host.publication.toString(),
          'preferences': const EpubPreferences().toJson(),
          'nonce': 'synthetic-kindle',
          'direction': 'ltr',
          'href': 'one.xhtml',
          'kindlePositions': true,
          'kindleResume': {'id': 'mapped', 'position': 100, 'offset': 2},
        }),
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    } finally {
      await host.close();
      document.close();
    }
  }, skip: Platform.environment['KMREADER_BROWSER_TEST'] != '1');
  test('publication host serves only token-scoped archive resources', () async {
    final document = EpubDocument.open(fixture(directory).path);
    final host = await EpubHost.open(
      document,
      filePath: '${directory.path}/browser.epub',
    );
    addTearDown(() async {
      await host.close();
      document.close();
    });
    final request = await client.getUrl(host.publication);
    final response = await request.close();
    expect(response.statusCode, 200);
    expect(
      await utf8.decoder.bind(response).join(),
      contains('Browser fixture'),
    );
    expect(
      response.headers.value('Content-Security-Policy'),
      contains("connect-src 'self'"),
    );
    for (final suffix in [
      '../book/OPS/one.xhtml',
      'book/../../outside',
      'book/unknown.xhtml',
    ]) {
      final denied = await (await client.getUrl(host.base.resolve(suffix)))
          .close();
      expect(denied.statusCode, 404);
      await denied.drain<void>();
    }
    final bootstrap = await (await client.getUrl(host.reader)).close();
    expect(await utf8.decoder.bind(bootstrap).join(), contains('epub.min.js'));
  });
  test('responsive artwork stays aligned in forward and reverse curl textures', () async {
    final file = fixture(
      directory,
      resources: {
        'OPS/one.xhtml': utf8.encode('''
<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Artwork</title>
<style>
figure{width:65%;margin:0;break-after:column} img,svg{width:100%;height:auto}
@media(min-resolution:2dppx){figure{margin-left:43px}}
</style></head><body>
<figure><picture><source media="(min-resolution:2dppx)" srcset="pink.svg"/>
<img src="blue.svg" alt="Synthetic rectangle"/></picture></figure>
<figure><svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 132">
<image href="blue.svg" width="240" height="132"/></svg></figure>
<p>${List.filled(120, 'Synthetic text follows the illustrations.').join(' ')}</p>
<figure style="break-before:column;break-after:auto"><img src="pink.svg" alt="Chapter-end illustration"/></figure>
</body></html>
'''),
        for (final (name, color) in [('pink', '#c700b0'), ('blue', '#006ed2')])
          'OPS/$name.svg': utf8.encode(
            '<svg xmlns="http://www.w3.org/2000/svg" width="240" height="132"><rect width="240" height="132" fill="$color"/></svg>',
          ),
      },
    );
    final host = await EpubHost.openFile(file.path);
    try {
      final result = await Process.run('python3', [
        'tool/epub_artwork_smoke.py',
        host.reader.toString(),
        jsonEncode({
          'url': host.publication.toString(),
          'preferences': EpubPreferences.fromJson({
            'theme': 'white',
            'transition': 'curl',
            'columns': 1,
          }).toJson(),
          'nonce': 'artwork',
          'direction': 'ltr',
          'href': 'one.xhtml',
        }),
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    } finally {
      await host.close();
    }
  }, skip: Platform.environment['KMREADER_BROWSER_TEST'] != '1');
  test('browser session persists user CFI navigation but excludes reflow and incognito', () async {
    final store = LocalStore(sqlite3.openInMemory());
    const profile = ServerProfile(
      id: 'browser',
      name: 'Fixture',
      url: 'https://example.invalid',
      email: '',
      authentication: Authentication.apiKey,
    );
    final repository = Repository(
      profile: profile,
      api: KomgaApi(
        Uri.parse(profile.url),
        authentication: profile.authentication,
        credential: '',
      ),
      store: store,
      directory: directory,
    )..setOffline(true);
    final book = Book({
      'id': 'browser',
      'name': 'browser.epub',
      'media': {'mediaProfile': 'EPUB'},
    });
    final session = await EpubSession.open(
      repository,
      book,
      fixture(directory),
    );
    var notifications = 0;
    session.addListener(() => notifications++);
    session.receive({'type': 'ready'});
    expect(notifications, 1);
    session.receive({'type': 'ready'});
    session.receive({'type': 'layout', 'active': false});
    session.receive({'type': 'tap', 'x': .5, 'y': .5});
    expect(
      notifications,
      1,
      reason: 'Input and duplicate reports must not rebuild the reader',
    );
    session.receive({
      'type': 'position',
      'href': 'one.xhtml',
      'cfi': 'epubcfi(/6/2!/4/2)',
      'page': 2,
      'pages': 20,
      'progression': .1,
      'changed': false,
    });
    session.save();
    expect(repository.pendingCount, 0);
    session.receive({
      'type': 'position',
      'href': 'one.xhtml',
      'cfi': 'epubcfi(/6/2!/4/8)',
      'page': 3,
      'pages': 20,
      'progression': .2,
      'changed': true,
    });
    session.receive({
      'type': 'position',
      'href': 'one.xhtml',
      'cfi': 'reflow-only',
      'progression': .18,
      'changed': false,
    });
    session.save();
    expect(repository.pendingCount, 1);
    final saved = object(store.cached(profile.id, session.key));
    expect(saved['cfi'], 'epubcfi(/6/2!/4/8)');
    expect(
      object(
        object(store.progress(profile.id, book.id)!['progression'])['locator'],
      )['locations'],
      containsPair('fragments', ['epubcfi(/6/2!/4/8)']),
    );
    session.setPreferences(
      EpubPreferences.fromJson({
        ...session.preferences.toJson(),
        'fontSize': 26,
      }),
    );
    expect(object(store.cached(profile.id, session.key))['cfi'], saved['cfi']);
    await session.close();
    final private = await EpubSession.open(
      repository,
      book,
      fixture(directory),
      incognito: true,
    );
    private.receive({
      'type': 'position',
      'href': 'two.xhtml',
      'cfi': 'private',
      'progression': .9,
      'changed': true,
    });
    await private.close();
    expect(object(store.cached(profile.id, session.key))['cfi'], saved['cfi']);
    repository.dispose();
    store.close();
  });
  for (final width in [390, 411, 1044]) {
    for (final flow in ['paged', 'scrolled']) {
      test(
        'vertical CJK EPUB $flow flow preserves navigation at $width pixels',
        () async {
          final file = verticalEpubFixture(directory);
          final doc = EpubDocument.open(file.path);
          final host = await EpubHost.open(doc, filePath: file.path);
          try {
            final result = await Process.run('python3', [
              'tool/epub_layout_smoke.py',
              host.reader.toString(),
              jsonEncode({
                'url': host.publication.toString(),
                'preferences': EpubPreferences.fromJson({'flow': flow})
                    .toJson(),
                'nonce': 'vertical',
                'direction': 'rtl',
                'language': 'ja',
                'kind': 'vertical',
                'viewport': {
                  'width': width,
                  'height': width == 1044
                      ? 720
                      : width == 411
                      ? 700
                      : 780,
                },
                'href': 'one.xhtml',
              }),
            ]);
            expect(
              result.exitCode,
              0,
              reason: '${result.stdout}\n${result.stderr}',
            );
          } finally {
            await host.close();
            doc.close();
          }
        },
        skip: Platform.environment['KMREADER_BROWSER_TEST'] != '1',
      );
    }
  }
  for (final flow in ['paged', 'scrolled']) {
    test('mixed EPUB $flow preserves both section layouts on reflow', () async {
      final file = fixedLayoutFixture(directory, mixed: true);
      final host = await EpubHost.openFile(file.path);
      try {
        final result = await Process.run('python3', [
          'tool/epub_layout_smoke.py',
          host.reader.toString(),
          jsonEncode({
            'url': host.publication.toString(),
            'nonce': 'mixed-layout',
            'kind': 'mixed',
            'direction': 'ltr',
            'href': 'one.xhtml',
            'preferences': EpubPreferences.fromJson({'flow': flow}).toJson(),
          }),
        ]);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      } finally {
        await host.close();
      }
    }, skip: Platform.environment['KMREADER_BROWSER_TEST'] != '1');
    test(
      'fixed-layout EPUB $flow flow preserves authored typography and navigation',
      () async {
        final file = fixedLayoutFixture(directory);
        final doc = EpubDocument.open(file.path);
        final host = await EpubHost.open(doc, filePath: file.path);
        try {
          final result = await Process.run('python3', [
            'tool/epub_layout_smoke.py',
            host.reader.toString(),
            jsonEncode({
              'url': host.publication.toString(),
              'preferences': EpubPreferences.fromJson({'flow': flow}).toJson(),
              'nonce': 'fixed-layout',
              'direction': 'ltr',
              'href': 'one.xhtml',
            }),
          ]);
          expect(
            result.exitCode,
            0,
            reason: '${result.stdout}\n${result.stderr}',
          );
        } finally {
          await host.close();
          doc.close();
        }
      },
      skip: Platform.environment['KMREADER_BROWSER_TEST'] != '1',
    );
  }
  for (final width in [390, 1044]) {
    for (final direction in ['ltr', 'rtl']) {
      test(
        'retained EPUB geometry matches the original mapper after reflow at $width pixels ($direction)',
        () async {
          final file = fixture(
            directory,
            paragraphCount: 1400,
            readingDirection: direction,
          );
          final document = EpubDocument.open(file.path);
          final host = await EpubHost.open(document, filePath: file.path);
          try {
            final result = await Process.run('python3', [
              'tool/epub_mapping_smoke.py',
              host.reader.toString(),
              jsonEncode({
                'url': host.publication.toString(),
                'preferences': const EpubPreferences().toJson(),
                'nonce': 'mapping',
                'direction': direction,
                'href': 'one.xhtml',
                'viewport': {
                  'width': width,
                  'height': width == 390 ? 780 : 720,
                },
              }),
            ]);
            // ignore: avoid_print
            print(result.stdout);
            expect(
              result.exitCode,
              0,
              reason: '${result.stdout}\n${result.stderr}',
            );
          } finally {
            await host.close();
            document.close();
          }
        },
        skip: Platform.environment['KMREADER_BROWSER_TEST'] != '1',
      );
    }
    test(
      'long default EPUB serializes rapid navigation and keeps visible text at $width pixels',
      () async {
        final file = fixture(directory, paragraphCount: 1400);
        final document = EpubDocument.open(file.path);
        final host = await EpubHost.open(document, filePath: file.path);
        try {
          final result = await Process.run('python3', [
            'tool/epub_performance_smoke.py',
            host.reader.toString(),
            jsonEncode({
              'url': host.publication.toString(),
              'preferences': const EpubPreferences().toJson(),
              'nonce': 'performance',
              'direction': 'ltr',
              'href': 'one.xhtml',
              'viewport': {'width': width, 'height': width == 390 ? 780 : 720},
            }),
          ]);
          // ignore: avoid_print
          print(result.stdout);
          expect(
            result.exitCode,
            0,
            reason: '${result.stdout}\n${result.stderr}',
          );
        } finally {
          await host.close();
          document.close();
        }
      },
      skip: Platform.environment['KMREADER_BROWSER_TEST'] != '1',
    );
  }
  test(
    'backward native-density curl reuses prepared text',
    () async {
      final file = fixture(directory);
      final document = EpubDocument.open(file.path);
      final host = await EpubHost.open(document, filePath: file.path);
      try {
        final result = await Process.run('python3', [
          'tool/epub_reverse_ready_smoke.py',
          host.reader.toString(),
          jsonEncode({
            'url': host.publication.toString(),
            'preferences': const EpubPreferences().toJson(),
            'nonce': 'reverse',
            'direction': 'ltr',
            'href': 'one.xhtml',
          }),
        ]);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      } finally {
        await host.close();
        document.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
    skip: Platform.environment['KMREADER_BROWSER_TEST'] != '1',
  );
  test(
    'fractional Android pixel grids preserve front and underlying glyph alignment',
    () async {
      final file = fixture(directory);
      final document = EpubDocument.open(file.path);
      final host = await EpubHost.open(document, filePath: file.path);
      try {
        final result = await Process.run('python3', [
          'tool/epub_pixel_alignment_smoke.py',
          host.reader.toString(),
          jsonEncode({
            'url': host.publication.toString(),
            'preferences': const EpubPreferences().toJson(),
            'nonce': 'fractional',
            'direction': 'ltr',
            'href': 'one.xhtml',
          }),
        ]);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      } finally {
        await host.close();
        document.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
    skip: Platform.environment['KMREADER_BROWSER_TEST'] != '1',
  );
  for (final direction in ['ltr', 'rtl']) {
    test(
      'chapter drags preserve mouse alignment and subsequent navigation ($direction)',
      () async {
        final file = fixture(directory, readingDirection: direction);
        final document = EpubDocument.open(file.path);
        final host = await EpubHost.open(document, filePath: file.path);
        try {
          final result = await Process.run('python3', [
            'tool/epub_chapter_drag_smoke.py',
            host.reader.toString(),
            jsonEncode({
              'url': host.publication.toString(),
              'preferences': EpubPreferences.fromJson({
                'theme': 'white',
                'transition': 'slide',
                'followGesture': true,
              }).toJson(),
              'nonce': 'chapter-drag',
              'direction': direction,
              'href': 'one.xhtml',
            }),
          ]);
          expect(
            result.exitCode,
            0,
            reason: '${result.stdout}\n${result.stderr}',
          );
        } finally {
          await host.close();
          document.close();
        }
      },
      timeout: const Timeout(Duration(minutes: 2)),
      skip: Platform.environment['KMREADER_BROWSER_TEST'] != '1',
    );
  }
  for (final (width, direction) in [
    (390, 'ltr'),
    (393, 'ltr'),
    (591, 'ltr'),
    (1044, 'ltr'),
    (390, 'rtl'),
  ]) {
    test(
      'compact EPUB snapshots preserve every visible pixel at $width pixels ($direction)',
      () async {
        final file = fixture(
          directory,
          paragraphCount: 1400,
          readingDirection: direction,
          chapterMarkers: true,
        );
        final host = await EpubHost.openFile(file.path);
        try {
          final result = await Process.run('python3', [
            'tool/epub_snapshot_smoke.py',
            host.reader.toString(),
            jsonEncode({
              'url': host.publication.toString(),
              'preferences': EpubPreferences.fromJson({
                'theme': 'white',
                'fontSize': 19,
              }).toJson(),
              'nonce': 'snapshots',
              'deviceScaleFactor': width == 393 ? 3 : 1,
              'direction': direction,
              'href': 'one.xhtml',
              'viewport': {'width': width, 'height': width < 800 ? 844 : 720},
            }),
          ]);
          expect(
            result.exitCode,
            0,
            reason: '${result.stdout}\n${result.stderr}',
          );
        } finally {
          await host.close();
        }
      },
      skip: Platform.environment['KMREADER_BROWSER_TEST'] != '1',
    );
    test(
      'EPUB compositor sheets and interactive gestures preserve pixels and progress at $width pixels ($direction)',
      () async {
        final file = fixture(
          directory,
          paragraphCount: 1400,
          readingDirection: direction,
        );
        final document = EpubDocument.open(file.path);
        final host = await EpubHost.open(document, filePath: file.path);
        try {
          final result = await Process.run('python3', [
            'tool/epub_motion_smoke.py',
            host.reader.toString(),
            jsonEncode({
              'url': host.publication.toString(),
              'preferences': EpubPreferences.fromJson({'theme': 'black'})
                  .toJson(),
              'nonce': 'motion',
              'direction': direction,
              'href': 'one.xhtml',
              'viewport': {'width': width, 'height': width == 390 ? 780 : 720},
            }),
          ]);
          expect(
            result.exitCode,
            0,
            reason: '${result.stdout}\n${result.stderr}',
          );
        } finally {
          await host.close();
          document.close();
        }
      },
      timeout: const Timeout(Duration(minutes: 2)),
      skip: Platform.environment['KMREADER_BROWSER_TEST'] != '1',
    );
  }
  for (final (width, direction) in [
    (390, 'ltr'),
    (1044, 'ltr'),
    (390, 'rtl'),
  ]) {
    test(
      'EPUB first curl reuses idle textures and commits only after release at $width ($direction)',
      () async {
        final file = fixture(
          directory,
          paragraphCount: 1400,
          readingDirection: direction,
        );
        final document = EpubDocument.open(file.path);
        final host = await EpubHost.open(document, filePath: file.path);
        try {
          final result = await Process.run('python3', [
            'tool/epub_curl_readiness_smoke.py',
            host.reader.toString(),
            jsonEncode({
              'url': host.publication.toString(),
              'preferences': EpubPreferences.fromJson({'theme': 'white'})
                  .toJson(),
              'nonce': 'readiness',
              'direction': direction,
              'href': 'one.xhtml',
              'viewport': {'width': width, 'height': width == 390 ? 780 : 720},
            }),
          ]);
          expect(
            result.exitCode,
            0,
            reason: '${result.stdout}\n${result.stderr}',
          );
        } finally {
          await host.close();
          document.close();
        }
      },
      skip: Platform.environment['KMREADER_BROWSER_TEST'] != '1',
    );
  }
  test(
    'EPUB animation failures recover visible text and saved-CFI reopen',
    () async {
      final file = fixture(directory, paragraphCount: 1400);
      final document = EpubDocument.open(file.path);
      final host = await EpubHost.open(document, filePath: file.path);
      try {
        final result = await Process.run('python3', [
          'tool/epub_recovery_smoke.py',
          host.reader.toString(),
          jsonEncode({
            'url': host.publication.toString(),
            'preferences': EpubPreferences.fromJson({'theme': 'white'})
                .toJson(),
            'nonce': 'recovery',
            'direction': 'ltr',
            'href': 'one.xhtml',
            'viewport': {'width': 390, 'height': 780},
          }),
        ]);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      } finally {
        await host.close();
        document.close();
      }
    },
    skip: Platform.environment['KMREADER_BROWSER_TEST'] != '1',
  );
  test('shipped browser engine paginates, reflows, searches and restores footnotes', () async {
    final doc = EpubDocument.open(fixture(directory).path);
    final host = await EpubHost.open(
      doc,
      filePath: '${directory.path}/browser.epub',
    );
    try {
      final result = await Process.run('python3', [
        'tool/epub_browser_smoke.py',
        host.reader.toString(),
        jsonEncode({
          'url': host.publication.toString(),
          'preferences': const EpubPreferences().toJson(),
          'nonce': 'fixture',
          'direction': 'ltr',
          'href': 'one.xhtml',
          'footnote': host.base.resolve('book/OPS/notes.xhtml#note').toString(),
        }),
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    } finally {
      await host.close();
      doc.close();
    }
  }, skip: Platform.environment['KMREADER_BROWSER_TEST'] != '1');
}
