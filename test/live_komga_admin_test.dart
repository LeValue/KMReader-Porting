import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:kmreader/core/api.dart';
import 'package:kmreader/core/catalog_tools.dart';
import 'package:kmreader/core/komga_accounts.dart';
import 'package:kmreader/core/komga_library_admin.dart';
import 'package:kmreader/core/models.dart';
import 'package:kmreader/core/repository.dart';
import 'package:kmreader/core/store.dart';
import 'package:kmreader/features/settings/library_editor.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  final env = Platform.environment;
  test(
    'real Komga 1.30: upload via same-origin proxy, metadata, cover, duplicate and deletion',
    () async {
      final base = env['KMREADER_ADMIN_URL']!;
      final directory = Directory.systemTemp.createTempSync(
        'komga-admin-client-',
      );
      final store = LocalStore(sqlite3.openInMemory());
      store.setSetting('enableReadListSync', false);
      final api = KomgaApi(
        Uri.parse(base),
        authentication: Authentication.password,
        credential: base64Encode(
          utf8.encode(
            '${env['KMREADER_ADMIN_EMAIL']}:${env['KMREADER_ADMIN_PASSWORD']}',
          ),
        ),
      );
      final repo = Repository(
        profile: ServerProfile(
          id: 'synthetic-admin',
          name: 'Disposable',
          url: base,
          email: '',
          authentication: Authentication.password,
          admin: true,
        ),
        api: api,
        directory: directory,
        store: store,
      );
      final admin = KomgaLibraryAdmin(repo);
      try {
        final root = env['KMREADER_ADMIN_ROOT']!;
        final installed = object(
          await api.request('$komgaUploadPrefix/update'),
        );
        expect(installed['managed'], isTrue);
        expect(installed['revision'], greaterThan(0));
        final service = await admin.uploadLibraries();
        expect(service['libraries'], isEmpty);
        expect(object(service['capabilities'])['automatic_libraries'], isTrue);
        expect(Directory(root).existsSync(), isFalse);
        await admin.ensureLibraryFolder(root);
        expect(Directory(root).existsSync(), isTrue);
        final dto = object(
          await api.request(
            '/api/v1/libraries',
            method: 'POST',
            body: {
              ...defaultLibrary(),
              'name': 'Synthetic uploads',
              'root': root,
              'scanInterval': 'DISABLED',
              'convertToCbz': false,
            },
          ),
        );
        final library = dto['id'] as String;
        expect((await admin.uploadLibraries())['libraries'], [
          containsPair('id', library),
        ]);
        await admin.createFolder(library, '', 'Publisher');
        await admin.createFolder(library, 'Publisher', 'New Series');
        expect((await admin.komgaFolders(library, 'Publisher'))['folders'], [
          'New Series',
        ]);
        expect((await admin.folders(library, 'Publisher'))['folders'], [
          'New Series',
        ]);
        final file = XFile(env['KMREADER_ADMIN_FIXTURE']!);
        final operation = {
          'id': 'd31831ef-6589-4d67-a434-dc32b4874e28',
          'library': library,
          'folder': 'Publisher/New Series',
          'filename': 'Uploaded.cbz',
          'size': await file.length(),
          'sha256': await KomgaLibraryAdmin.digest(file),
          'deferScan': true,
        };
        final receipt = await admin.upload(
          file,
          operation,
          (_) {},
          Completer<void>().future,
        );
        expect(receipt['status'], 'uploaded');
        expect(receipt['scan_requested'], false);
        final second = {
          ...operation,
          'id': '0b4a8db6-aabb-4b92-9443-aab07e09ac44',
          'filename': 'Second.cbz',
        };
        expect(
          (await admin.upload(
            file,
            second,
            (_) {},
            Completer<void>().future,
          ))['status'],
          'uploaded',
        );
        await admin.scanBatch(library, [
          operation['id'] as String,
          second['id'] as String,
        ]);
        expect(
          (await admin.uploadStatus(second['id'] as String))['scan_requested'],
          true,
        );
        expect(
          (await admin.uploadStatus(operation['id'] as String))['sha256'],
          operation['sha256'],
        );
        final target = File(
          '${env['KMREADER_ADMIN_ROOT']}/Publisher/New Series/Uploaded.cbz',
        );
        expect(await target.readAsBytes(), await file.readAsBytes());
        CatalogItem? book;
        for (var attempt = 0; attempt < 120; attempt++) {
          final page = await api.catalog('books');
          if (page.items.length == 2 &&
              page.items.every(
                (item) => item.book.media['status'] == 'READY',
              )) {
            book = page.items.firstWhere(
              (item) => text(item.book.json['name']).startsWith('Uploaded'),
            );
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
        expect(
          book,
          isNotNull,
          reason: 'Komga must index and analyze the uploaded comic',
        );
        final selected = book!;
        final before = object(
          (await api.request('/api/v1/books/${selected.id}'))['metadata'],
        );
        await CatalogTools(repo).updateMetadata('books', selected.id, {
          'title': 'Edited remotely',
          'titleLock': true,
          'tags': ['remote-test'],
          'tagsLock': true,
        }, original: before);
        expect(
          (await api.request(
            '/api/v1/books/${selected.id}',
          ))['metadata']['title'],
          'Edited remotely',
        );
        final changedCovers = <String>{};
        repo.imageChanges.addListener(
          () => changedCovers.addAll(repo.imageChanges.value),
        );
        await admin.cover(
          'books',
          selected.id,
          XFile(env['KMREADER_ADMIN_COVER']!),
          Completer<void>().future,
        );
        expect(
          changedCovers,
          contains('/api/v1/books/${selected.id}/thumbnail'),
        );
        expect(
          changedCovers,
          contains(
            '/api/v1/series/${selected.book.json['seriesId']}/thumbnail',
          ),
        );
        final posters = await api.request(
          '/api/v1/books/${selected.id}/thumbnails',
        ) as List;
        expect(
          posters.any(
            (value) =>
                value['selected'] == true && value['type'] == 'USER_UPLOADED',
          ),
          true,
        );
        final response = await api.send(
          '/api/v1/books/${selected.id}/thumbnail',
          extra: {'Accept': 'image/*'},
        );
        final cover = image.decodeImage(await response.stream.toBytes())!;
        final pixel = cover.getPixel(cover.width ~/ 2, cover.height ~/ 2);
        expect(pixel.b, greaterThan(200));
        expect(pixel.r, lessThan(50));
        final seriesId = text(selected.book.json['seriesId']);
        await admin.cover(
          'series',
          seriesId,
          XFile(env['KMREADER_ADMIN_COVER']!),
          Completer<void>().future,
        );
        final seriesPosters =
            await api.request('/api/v1/series/$seriesId/thumbnails') as List;
        expect(
          seriesPosters.any(
            (value) =>
                value['selected'] == true && value['type'] == 'USER_UPLOADED',
          ),
          true,
        );
        // Restore document art without deleting it, then remove only the
        // synthetic uploaded images. A series without an override inherits art.
        for (final (kind, id) in [
          ('books', selected.id),
          ('series', seriesId),
        ]) {
          final available = await admin.covers(kind, id);
          final uploaded = available.singleWhere(
            (row) => row['type'] == 'USER_UPLOADED',
          );
          final originals = available.where(
            (row) => row['type'] != 'USER_UPLOADED',
          );
          if (originals.isNotEmpty) {
            final original = originals.first;
            await admin.selectCover(kind, id, text(original['id']));
            expect(
              (await admin.covers(
                kind,
                id,
              )).singleWhere((row) => row['id'] == original['id'])['selected'],
              true,
            );
            await expectLater(
              admin.removeCover(kind, id, text(original['id'])),
              throwsA(isA<ApiFailure>()),
            );
          }
          await admin.removeCover(kind, id, text(uploaded['id']));
          expect(
            (await admin.covers(
              kind,
              id,
            )).where((row) => row['type'] == 'USER_UPLOADED'),
            isEmpty,
          );
          final current = await api.send(
            '/api/v1/$kind/$id/thumbnail',
            extra: {'Accept': 'image/*'},
          );
          final restored = image.decodeImage(await current.stream.toBytes())!;
          final restoredPixel = restored.getPixel(
            restored.width ~/ 2,
            restored.height ~/ 2,
          );
          expect(restoredPixel.r, greaterThan(200));
          expect(restoredPixel.b, lessThan(50));
          expect(await target.readAsBytes(), await file.readAsBytes());
        }
        for (final kind in ['collections', 'readlists']) {
          final entry = object(
            await api.request(
              '/api/v1/$kind',
              method: 'POST',
              body: {
                'name': 'Synthetic cover group',
                'ordered': true,
                if (kind == 'collections')
                  'seriesIds': [seriesId]
                else
                  'bookIds': [selected.id],
              },
            ),
          );
          final item = CatalogItem(kind, entry);
          await repo.refreshCover(item);
          expect(repo.imageChanges.value, {item.thumbnail});
          expect(
            image.decodeImage(await repo.image(item.thumbnail)),
            isNotNull,
          );
          expect(await target.readAsBytes(), await file.readAsBytes());
        }
        // A separate client calls only native Komga APIs, like the original reader.
        final accounts = KomgaAccounts(repo);
        final readerEmail = 'reader@example.invalid';
        final secret = env['KMREADER_ADMIN_PASSWORD']!;
        final reader = KomgaApi(
          Uri.parse(base),
          authentication: Authentication.password,
          credential: base64Encode(utf8.encode('$readerEmail:$secret')),
        );
        final permissions = {
          'roles': ['USER', 'PAGE_STREAMING', 'FILE_DOWNLOAD'],
          'allLibraries': true,
          'libraryIds': <String>[],
        };
        KomgaApi? existingKey;
        try {
          await accounts.change(await accounts.load(), 'create', {
            ...permissions,
            'email': readerEmail,
            'password': secret,
            'grants': [],
          });
          final user = ((await accounts.load())['users'] as List)
              .map(object)
              .singleWhere((u) => u['email'] == readerEmail);
          expect((await reader.catalog('books')).items, hasLength(2));
          final key = object(
            await reader.request(
              '/api/v2/users/me/api-keys',
              method: 'POST',
              body: {'comment': 'Disposable reader'},
            ),
          );
          existingKey = KomgaApi(
            Uri.parse(base),
            authentication: Authentication.apiKey,
            credential: text(key['key']),
          );
          expect((await existingKey.catalog('books')).items, hasLength(2));
          if ((await accounts.load())['gateway'] == true) {
            final me = (await api.user())['id'];
            Future<void> mode(String opt) async {
              await accounts.change(await accounts.load(), 'protect', {
                'kind': 'books',
                'id': selected.id,
                'mode': 'lock',
                'exceptions': {me: 'free', user['id']: opt},
              });
            }

            await mode('lock');
            expect((await reader.catalog('books')).items, hasLength(1));
            expect((await existingKey.catalog('books')).items, hasLength(1));
            final path = '/api/v1/books/${selected.id}/file';
            await expectLater(reader.bytes(path), throwsA(isA<ApiFailure>()));
            reader.policySession = (await reader.request(
              '/kmreader-admin/v1/me/locks',
            ))['session'];
            expect((await reader.catalog('books')).items, hasLength(2));
            expect((await reader.bytes(path)).isNotEmpty, isTrue);
            await mode('hide');
            reader.policySession = (await reader.request(
              '/kmreader-admin/v1/me/locks',
            ))['session'];
            await expectLater(reader.bytes(path), throwsA(isA<ApiFailure>()));
            expect((await reader.catalog('books')).items, hasLength(1));
            await mode('free');
            expect((await existingKey.catalog('books')).items, hasLength(2));
            await accounts.change(await accounts.load(), 'remove', {
              'key': 'books:${selected.id}',
            });
          }
          await accounts.change(await accounts.load(), 'protect', {
            'kind': 'series',
            'id': seriesId,
          });
          expect((await reader.catalog('books')).items, isEmpty);
          final protected = await accounts.load();
          expect(protected['pending'], isFalse);
          final originalSeries = object(
            (await api.request('/api/v1/series/$seriesId'))['metadata'],
          );
          await CatalogTools(repo).updateMetadata('series', seriesId, {
            'sharingLabels': ['ordinary'],
            'sharingLabelsLock': false,
          }, original: originalSeries);
          expect((await accounts.load())['pending'], isFalse);
          expect((await reader.catalog('series')).items, isEmpty);
          expect((await existingKey.catalog('books')).items, isEmpty);
          for (final path in [
            '/api/v1/books/${selected.id}',
            '/api/v1/books/${selected.id}/file',
            '/api/v1/books/${selected.id}/pages/1',
            '/api/v1/books/${selected.id}/thumbnail',
            '/api/v1/series/$seriesId',
            '/api/v1/series/$seriesId/thumbnail',
            '/kmreader-admin/v1/access',
          ]) {
            await expectLater(
              reader.bytes(path),
              throwsA(
                isA<ApiFailure>().having(
                  (e) => e.status,
                  'denied $path',
                  anyOf(403, 404),
                ),
              ),
              reason: path,
            );
          }
          await accounts.change(await accounts.load(), 'protect', {
            'kind': 'libraries',
            'id': library,
          });
          expect(await reader.request('/api/v1/libraries'), isEmpty);
          await accounts.change(await accounts.load(), 'update', {
            ...permissions,
            'id': user['id'],
            'grants': ['libraries:$library'],
          });
          expect(await reader.request('/api/v1/libraries'), hasLength(1));
          expect((await reader.catalog('books')).items, isEmpty);
          await accounts.change(await accounts.load(), 'update', {
            ...permissions,
            'id': user['id'],
            'grants': '*',
          });
          expect((await reader.catalog('books')).items, hasLength(2));
          expect((await existingKey.catalog('books')).items, hasLength(2));
          await accounts.change(await accounts.load(), 'remove', {
            'key': 'libraries:$library',
          });
          await accounts.change(await accounts.load(), 'remove', {
            'key': 'series:$seriesId',
          });
          final metadata = object(
            (await api.request('/api/v1/series/$seriesId'))['metadata'],
          );
          expect(metadata['sharingLabels'], ['ordinary']);
          await accounts.password(user['id'], '${secret}changed');
          await accounts.change(await accounts.load(), 'delete', {
            'id': user['id'],
          });
          expect((await accounts.load())['users'], hasLength(1));
        } finally {
          existingKey?.close();
          reader.close();
        }
        final duplicate = {
          ...operation,
          'id': 'c1f965d9-388e-44ed-b49f-5dbac75c6469',
        };
        await expectLater(
          admin.upload(file, duplicate, (_) {}, Completer<void>().future),
          throwsA(isA<ApiFailure>()),
        );
        expect(await target.readAsBytes(), await file.readAsBytes());
        await admin.deleteBook(selected.id);
        for (
          var attempt = 0;
          attempt < 120 && await target.exists();
          attempt++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
        expect(
          await target.exists(),
          false,
          reason:
              'The native Komga deletion task must remove the original file',
        );
      } finally {
        repo.dispose();
        store.close();
        directory.deleteSync(recursive: true);
      }
    },
    skip: env['KMREADER_KOMGA_ADMIN_TEST'] != '1',
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
