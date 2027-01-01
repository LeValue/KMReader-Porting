import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kmreader/core/api.dart';
import 'package:kmreader/core/dns_over_https.dart';
import 'package:kmreader/core/server_dns.dart';
import 'package:kmreader/core/models.dart';

void main() {
  String? normalizeLanIp(Uri url, String? ip) =>
      normalizeServerDns(url, (mode: DnsMode.manual, value: ip)).value;
  test('private routes are opt-in and limited to HTTPS hostnames and RFC1918 addresses', () {
    final url = Uri.parse('https://library.invalid:8443/komga');
    expect(() => normalizeLanIp(url, ' '), throwsFormatException);
    expect(
      normalizeServerDns(Uri.parse('http://127.0.0.1'), systemDns),
      systemDns,
    );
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
      'subjectAltName=DNS:library.invalid,IP:127.0.0.1',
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
    var questions = 0;
    server.listen((r) async {
      if (r.uri.path == '/dns-query') {
        questions++;
        expect(r.method, 'POST');
        expect(r.headers.value('X-API-Key'), isNull);
        expect(r.headers.value('Authorization'), isNull);
        expect(r.uri.hasQuery, isFalse);
        final query = await r.expand((chunk) => chunk).toList();
        expect(query, dnsQuestion('library.invalid', 1));
        query[2] = 0x81;
        query[3] = 0x80;
        query[7] = 1;
        r.response.headers.contentType = ContentType(
          'application',
          'dns-message',
        );
        r.response.add([
          ...query,
          192,
          12,
          0,
          1,
          0,
          1,
          0,
          0,
          0,
          60,
          0,
          4,
          192,
          168,
          1,
          50,
        ]);
        await r.response.close();
        return;
      }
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
          dns: (mode: DnsMode.manual, value: '192.168.1.50'),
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
        final custom = KomgaApi(
          client.base,
          authentication: Authentication.apiKey,
          credential: 'synthetic',
          dns: (
            mode: DnsMode.custom,
            value: 'https://127.0.0.1:${server.port}/dns-query',
          ),
        );
        addTearDown(custom.close);
        expect((await custom.user())['id'], 'reader');
        expect(questions, 1);
        expect(received, hasLength(5));
        for (final uri in received) {
          expect(uri.origin, client.base.origin);
          expect(uri.path, startsWith('/komga/'));
        }
        expect(destinations, isNotEmpty);
        expect(destinations, everyElement('192.168.1.50'));
      },
      socketStartConnect: (host, port, {sourceAddress, sourcePort = 0}) {
        if (host is InternetAddress && !host.isLoopback) {
          destinations.add(host.address);
        }
        expect(port, server.port);
        return outer.run(
          () => Socket.startConnect(InternetAddress.loopbackIPv4, port),
        );
      },
    );
  }, skip: !Platform.isLinux ? 'Linux test fixture uses OpenSSL' : false);
}
