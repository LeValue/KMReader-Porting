import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kmreader/core/api.dart';
import 'package:kmreader/core/komga_lan.dart';
import 'package:kmreader/core/models.dart';

void main() {
  test('private routes are opt-in and limited to HTTPS hostnames and RFC1918 addresses', () {
    final url = Uri.parse('https://library.invalid:8443/komga');
    expect(normalizeLanIp(url, ' '), isNull);
    expect(normalizeLanIp(Uri.parse('http://127.0.0.1'), null), isNull);
    for (final ip in [
      '192.168.0.1',
      '10.1.2.3',
      '172.16.0.1',
      '172.31.255.254',
    ]) {
      expect(normalizeLanIp(url, ip), ip);
    }
    for (final ip in [
      '127.0.0.1',
      '169.254.0.1',
      '172.15.0.1',
      '172.32.0.1',
      '8.8.8.8',
      '192.168.1.1:443',
      '::1',
      'localhost',
      '10.0.0.300',
      '10.0.0.1/path',
    ]) {
      expect(() => normalizeLanIp(url, ip), throwsFormatException);
    }
    for (final site in ['http://library.invalid', 'https://192.168.1.50']) {
      expect(
        () => normalizeLanIp(Uri.parse(site), '10.1.2.3'),
        throwsFormatException,
      );
    }
  });

  test('private route preserves HTTPS identity and refuses a mismatched certificate', () async {
    final tmp = await Directory.systemTemp.createTemp('kmreader-lan-');
    addTearDown(() => tmp.delete(recursive: true));
    final result = await Process.run('openssl', [
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-days',
      '1',
      '-subj',
      '/CN=library.invalid',
      '-addext',
      'subjectAltName=DNS:library.invalid',
      '-keyout',
      'server.key',
      '-out',
      'server.pem',
    ], workingDirectory: tmp.path);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    final cert = File('${tmp.path}/server.pem').readAsBytesSync();
    final tls = SecurityContext()
      ..useCertificateChainBytes(cert)
      ..usePrivateKey('${tmp.path}/server.key');
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      tls,
    );
    addTearDown(() => server.close(force: true));
    final received = <Uri>[];
    server.listen((r) async {
      received.add(r.requestedUri);
      expect(r.headers.value('X-API-Key'), 'synthetic');
      await r.drain<void>();
      r.response.write(jsonEncode({'id': 'reader'}));
      await r.response.close();
    });
    final outer = Zone.current;
    final destinations = <String>[];
    await IOOverrides.runZoned(
      () async {
        KomgaApi api(String host) => KomgaApi(
          Uri.parse('https://$host:${server.port}/komga'),
          authentication: Authentication.apiKey,
          credential: 'synthetic',
          lanIp: '192.168.1.50',
        );
        final untrusted = api('library.invalid');
        addTearDown(untrusted.close);
        await expectLater(untrusted.user(), throwsA(isA<ApiFailure>()));
        SecurityContext.defaultContext.setTrustedCertificatesBytes(cert);
        final wrong = api('other.invalid');
        addTearDown(wrong.close);
        await expectLater(wrong.user(), throwsA(isA<ApiFailure>()));
        expect(received, isEmpty);
        final client = api('library.invalid');
        addTearDown(client.close);
        expect((await client.user())['id'], 'reader');
        await client.request('/kmreader-admin/v1/libraries');
        await client.bytes('/api/v1/books/example/thumbnail');
        await client.uploadFile(
          '/kmreader-admin/v1/uploads/example',
          bytes: Stream.value([1, 2]),
          length: 2,
          progress: (_) {},
        );
        expect(received, hasLength(4));
        for (final uri in received) {
          expect(uri.origin, client.base.origin);
          expect(uri.path, startsWith('/komga/'));
        }
        expect(destinations, isNotEmpty);
        expect(destinations, everyElement('192.168.1.50'));
      },
      socketStartConnect: (host, port, {sourceAddress, sourcePort = 0}) {
        destinations.add((host as InternetAddress).address);
        expect(port, server.port);
        return outer.run(
          () => Socket.startConnect(InternetAddress.loopbackIPv4, port),
        );
      },
    );
  }, skip: !Platform.isLinux ? 'Linux test fixture uses OpenSSL' : false);
}
