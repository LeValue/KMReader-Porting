import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kmreader/core/api.dart';
import 'package:kmreader/core/content_locks.dart';
import 'package:kmreader/core/models.dart';
import 'package:kmreader/core/repository.dart';
import 'package:kmreader/core/store.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  final book = CatalogItem('books', {
    'id': 'b',
    'name': 'Private',
    'libraryId': 'l',
    'seriesId': 's',
  });
  final library = CatalogItem('libraries', {'id': 'l', 'name': 'Library'});
  const hidden = LockAppearance(hide: true);
  const plain = LockAppearance(maskTitle: false, blur: false);
  const account = ServerProfile(
    id: 'profile',
    name: 'A',
    url: 'https://example.invalid',
    email: '',
    userId: 'owner',
    authentication: Authentication.apiKey,
  );
  late Json server;
  late int writes;
  setUp(() {
    writes = 0;
    server = {
      'owner': 'owner',
      'rules': <String, dynamic>{},
      'managed': <String, dynamic>{},
      'gateway': true,
      'session': 'session',
    };
  });
  Repository device() {
    final store = LocalStore(sqlite3.openInMemory())..saveServer(account);
    final folder = Directory.systemTemp.createTempSync();
    final repo = Repository(
      profile: account,
      store: store,
      directory: folder,
      api: KomgaApi(
        Uri.parse(account.url),
        authentication: Authentication.apiKey,
        credential: 'test',
        client: MockClient((request) async {
          expect(request.url.path, '/kmreader-admin/v1/me/locks');
          if (request.method == 'POST') {
            writes++;
            final delta = object(jsonDecode(request.body)['changes']);
            for (final e in delta.entries) {
              if (e.key == 'defaults') {
                server['defaults'] = e.value;
              } else if (e.value == null) {
                server['rules'].remove(e.key);
              } else {
                server['rules'][e.key] = e.value;
              }
            }
          }
          return http.Response(jsonEncode(server), 200);
        }),
      ),
    );
    addTearDown(() {
      repo.dispose();
      store.close();
      folder.deleteSync(recursive: true);
    });
    return repo;
  }

  test(
    'two devices merge individual offline edits and never sync an unlock',
    () async {
      final a = device(), b = device();
      a.locks
        ..setDefaults(hidden)
        ..save(library, null);
      b.locks.save(book, plain);
      await a.syncLocks();
      a.locks.grantAll();
      await b.syncLocks();
      expect(b.locks.visible(library), false);
      expect(b.locks.accessible(book), false);
      expect(b.locks.appearance(book)!.maskTitle, false);
      expect(b.locks.hasPending, false);
      expect(b.api.headers['X-KMReader-Session'], 'session');
      b.locks.grant(book);
      await b.syncLocks();
      expect(b.locks.accessible(book), true);
      b.locks.remove(book);
      await b.syncLocks();
      await a.syncLocks();
      expect(a.locks.direct(book), null);
      expect(writes, 3);
    },
  );

  test(
    'a server restriction survives personal removal, grantAll and restart',
    () async {
      final a = device();
      server['managed'] = {
        'libraries:l': {'kind': 'libraries', 'id': 'l', 'mode': 'lock'},
      };
      await a.syncLocks();
      a.locks
        ..save(library, plain)
        ..remove(library);
      expect(a.locks.accessible(book), false);
      a.locks.grant(book);
      expect(a.locks.accessible(book), true);
      server['managed']['libraries:l']['mode'] = 'hide';
      await a.syncLocks();
      a.locks
        ..save(book, plain)
        ..grantAll()
        ..grant(book);
      expect(a.locks.denied(book), true);
      expect(a.locks.visible(book), false);
      expect(a.locks.accessible(book), false);
      final restored = ContentPrivacy(a.store).forProfile('profile');
      expect(restored.denied(book), true);
      expect(restored.hasGrants, false);
      server['managed'] = {};
      await a.syncLocks();
      expect(a.locks.denied(book), false);
      expect(a.locks.accessible(book), false);
    },
  );

  test('a malformed policy never clears an existing denial', () async {
    final a = device();
    server['managed'] = {
      'libraries:l': {'kind': 'libraries', 'id': 'l', 'mode': 'hide'},
    };
    await a.syncLocks();
    a.locks.save(book, plain);
    server['managed'] = {
      'libraries:l': {'id': 'l', 'mode': 'lock'},
    };
    await a.syncLocks();
    expect(a.locks.denied(book), true);
    expect(a.locks.hasPending, true);
    expect(a.lockStatus.value, 'retry');
  });

  test(
    'offline updates stay pending when the upstream identity changes',
    () async {
      final repo = device();
      repo.locks.save(book, null);
      server['owner'] = 'another';
      await repo.syncLocks();
      expect(writes, 0);
      expect(repo.locks.hasPending, true);
      expect(repo.locks.accessible(book), false);
    },
  );
}
