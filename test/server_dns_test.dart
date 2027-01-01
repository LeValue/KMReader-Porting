import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kmreader/core/dns_over_https.dart';
import 'package:kmreader/core/komga_lan.dart';
import 'package:kmreader/core/models.dart';
import 'package:kmreader/core/server_dns.dart';

void main() {
  final base = Uri.parse('https://library.invalid:25643/komga');
  final ip = InternetAddress('192.168.1.70');
  test(
    'legacy profiles preserve system or manual DNS, all policies round trip',
    () {
      final legacy = ServerProfile(
        id: 'one',
        name: 'test',
        url: base.toString(),
        email: '',
        authentication: Authentication.apiKey,
      ).toJson();
      expect(legacy.containsKey('dnsMode'), isFalse);
      expect(ServerProfile.fromJson(legacy).dns, systemDns);
      expect(ServerProfile.fromJson({...legacy, 'lanIp': ip.address}).dns, (
        mode: DnsMode.manual,
        value: ip.address,
      ));
      for (final mode in DnsMode.values) {
        final profile = ServerProfile.fromJson({
          ...legacy,
          'dnsMode': mode.name,
          'lanIp': ip.address,
          'dohEndpoint': 'https://dns.invalid/query',
        });
        final json = profile.toJson();
        expect(json.containsKey('lanIp'), mode == DnsMode.manual);
        expect(json.containsKey('dohEndpoint'), mode == DnsMode.custom);
        expect(ServerProfile.fromJson(json).dns, profile.dns);
      }
    },
  );
  test('local names, literal addresses and HTTP stay on system DNS', () {
    for (final uri in [
      'http://example.org',
      'https://server',
      'https://127.0.0.1',
      'https://[::1]',
      'https://x.local',
      'https://x.lan',
      'https://x.home.arpa',
      'https://x.example.ts.net',
    ]) {
      expect(canUseAutomaticDns(Uri.parse(uri)), false, reason: uri);
    }
    expect(canUseAutomaticDns(base), true);
  });
  test('custom endpoints require HTTPS and reject credentials, queries and fragments', () {
    for (final endpoint in [
      '',
      'http://dns.invalid',
      'https://user:pass@dns.invalid',
      'https://dns.invalid/#x',
      'https://dns.invalid?q=test',
      'https://dns.invalid:70000',
    ]) {
      expect(
        () => normalizeServerDns(base, (mode: DnsMode.custom, value: endpoint)),
        throwsFormatException,
      );
    }
  });
  test(
    'automatic prefers system DNS without sharing an available hostname',
    () async {
      final r = KomgaResolver(
        base,
        automaticDns,
        systemLookup: (name) async => [ip],
        httpsLookup: (_, _) => fail('unexpected DoH query'),
      );
      expect(await r.resolve(), [ip]);
    },
  );
  test(
    'automatic tries Google after a filter or failed lookup and honors expiry',
    () async {
      var now = DateTime(2026);
      var local = 0, remote = 0;
      final r = KomgaResolver(
        base,
        automaticDns,
        now: () => now,
        systemLookup: (name) async {
          expect(name, base.host);
          if (++local == 1) throw const SocketException('DNS failure');
          return [
            InternetAddress('0.0.0.0'),
            InternetAddress.loopbackIPv4,
            InternetAddress('::'),
          ];
        },
        httpsLookup: (endpoint, host) async {
          expect(endpoint.toString(), 'https://dns.google/dns-query');
          expect(host, base.host);
          remote++;
          return (addresses: [ip], ttl: 4);
        },
      );
      await Future.wait(List.generate(8, (_) => r.resolve()));
      expect(await r.resolve(), [ip]);
      expect([local, remote], [1, 1]);
      now = now.add(const Duration(seconds: 4));
      expect(await r.resolve(), [ip]);
      expect([local, remote], [2, 2]);
      r.invalidate();
      await r.resolve();
      expect(remote, 3);
    },
  );
  test(
    'explicit DoH only uses selected resolver and never caches failures',
    () async {
      for (final mode in [DnsMode.cloudflare, DnsMode.google, DnsMode.custom]) {
        var attempts = 0;
        final url = switch (mode) {
          DnsMode.cloudflare => 'https://cloudflare-dns.com/dns-query',
          DnsMode.google => 'https://dns.google/dns-query',
          _ => 'https://resolver.invalid:4443/dns',
        };
        final r = KomgaResolver(
          base,
          (mode: mode, value: mode == DnsMode.custom ? url : null),
          systemLookup: (_) => fail('unexpected system DNS'),
          httpsLookup: (u, h) async {
            expect(u.toString(), url);
            if (attempts++ == 0) throw const SocketException('unavailable');
            return (addresses: [ip], ttl: 0);
          },
        );
        await expectLater(r.resolve(), throwsA(isA<SocketException>()));
        await r.resolve();
        await r.resolve();
        expect(attempts, 3);
      }
    },
  );
  test('compressed DNS answers follow the right alias, TTL and HTTP age', () {
    final q = dnsQuestion(base.host, 1)
      ..[2] = 129
      ..[3] = 128
      ..[7] = 3;
    final alias = [3, 97, 98, 99, 192, 12];
    final reply = Uint8List.fromList([
      ...q,
      192,
      12,
      0,
      5,
      0,
      1,
      0,
      0,
      0,
      50,
      0,
      6,
      ...alias,
      ...alias,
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
      ...ip.rawAddress,
      1,
      120,
      0,
      0,
      1,
      0,
      1,
      0,
      0,
      0,
      90,
      0,
      4,
      10,
      0,
      0,
      1,
    ]);
    final answer = parseDnsAnswer(reply, base.host, 1, age: 10);
    expect(answer.addresses.single.address, ip.address);
    expect(answer.ttl, 40);
    for (final n in [0, 1, 10, 12, q.length, reply.length - 1]) {
      expect(
        () => parseDnsAnswer(reply.sublist(0, n), base.host, 1),
        throwsA(isA<SocketException>()),
      );
    }
    expect(
      () => parseDnsAnswer(reply, 'unrelated.invalid', 1),
      throwsA(isA<SocketException>()),
    );
    reply[2] = 0x83;
    expect(
      () => parseDnsAnswer(reply, base.host, 1),
      throwsA(isA<SocketException>()),
    );
  });
  test('AAAA, negative answers and compression loops', () {
    final q = dnsQuestion(base.host, 28)
      ..[2] = 129
      ..[3] = 128
      ..[7] = 1;
    final reply = Uint8List.fromList([
      ...q,
      192,
      12,
      0,
      28,
      0,
      1,
      0,
      0,
      1,
      255,
      0,
      16,
      ...InternetAddress('fd00::7').rawAddress,
    ]);
    final answer = parseDnsAnswer(reply, base.host, 28);
    expect(answer.ttl, 300);
    expect(answer.addresses.single.address, 'fd00::7');
    reply[q.length + 1] = q.length;
    expect(
      () => parseDnsAnswer(reply, base.host, 28),
      throwsA(isA<SocketException>()),
    );
    reply[3] = 131;
    expect(
      () => parseDnsAnswer(reply, base.host, 28),
      throwsA(isA<SocketException>()),
    );
  });
}
