import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'dns_over_https.dart';
import 'server_dns.dart';

bool _usable(InternetAddress address) {
  if (address.isLoopback || address.isMulticast || address.isLinkLocal) {
    return false;
  }
  final raw = address.rawAddress;
  if (address.type == InternetAddressType.IPv4) {
    return raw.first != 0 && raw.first < 224;
  }
  if (raw.take(10).every((b) => b == 0) && raw[10] == 255 && raw[11] == 255) {
    return _usable(InternetAddress.fromRawAddress(raw.sublist(12)));
  }
  return raw.any((b) => b != 0);
}

/// One instance per client and hostname. Do not mix answers across servers,
/// accounts, or DNS policies. Concurrent thumbnails share the same query.
class KomgaResolver {
  KomgaResolver(
    this.base,
    this.dns, {
    this.systemLookup = InternetAddress.lookup,
    this.httpsLookup = lookupHttps,
    this.now = DateTime.now,
  });
  final Uri base;
  final ServerDns dns;
  final Future<List<InternetAddress>> Function(String) systemLookup;
  final Future<DnsAnswer> Function(Uri, String) httpsLookup;
  final DateTime Function() now;
  Future<List<InternetAddress>>? _pending;
  List<InternetAddress>? _cached;
  DateTime? _expires;

  void invalidate() => _cached = null;

  Future<List<InternetAddress>> resolve() {
    final current = _cached;
    if (current != null && now().isBefore(_expires!)) {
      return Future.value(current);
    }
    return _pending ??= _resolve().whenComplete(() => _pending = null);
  }

  Future<List<InternetAddress>> _resolve() async {
    if (dns.mode == DnsMode.manual) return [InternetAddress(dns.value!)];
    if (dns.mode == DnsMode.automatic) {
      try {
        final system = await systemLookup(base.host)
            .timeout(const Duration(seconds: 3));
        final addresses = system.where(_usable).toList();
        if (addresses.isNotEmpty) return addresses;
      } on SocketException {
        // A filtered DNS answer may look like an unknown hostname.
      } on TimeoutException {
        // Bound time spent waiting for a non-responsive router.
      }
    }
    final endpoint = switch (dns.mode) {
      DnsMode.automatic ||
      DnsMode.google => Uri.https('dns.google', '/dns-query'),
      DnsMode.cloudflare => Uri.https('cloudflare-dns.com', '/dns-query'),
      DnsMode.custom => Uri.parse(dns.value!),
      _ => throw StateError('Unexpected DNS policy'),
    };
    final answer = await httpsLookup(endpoint, base.host);
    final addresses = answer.addresses.where(_usable).toList(growable: false);
    if (addresses.isEmpty) throw const SocketException('No usable DNS answer');
    _expires = now().add(Duration(seconds: answer.ttl));
    _cached = addresses;
    return addresses;
  }
}

http.Client komgaClient(Uri base, ServerDns settings) {
  final dns = normalizeServerDns(base, settings);
  if (dns.mode == DnsMode.system ||
      (dns.mode == DnsMode.automatic &&
          (!canUseAutomaticDns(base) ||
              HttpClient.findProxyFromEnvironment(base) != 'DIRECT'))) {
    return http.Client();
  }
  final resolver = KomgaResolver(base, dns);
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 25)
    ..findProxy = (_) => 'DIRECT';
  client.connectionFactory = (uri, proxyHost, proxyPort) async {
    if (uri.origin != base.origin || proxyHost != null || proxyPort != null) {
      throw const SocketException('Unexpected Komga connection destination');
    }
    ConnectionTask<Socket>? pending;
    Socket? active;
    var cancelled = false;
    void cancel() {
      cancelled = true;
      pending?.cancel();
      active?.destroy();
    }

    Future<Socket> connect() async {
      final addresses = await resolver.resolve();
      for (final address in addresses) {
        if (cancelled) break;
        try {
          final task = await Socket.startConnect(address, uri.port);
          pending = task;
          if (cancelled) task.cancel();
          active = await task.socket.timeout(
            const Duration(seconds: 6),
            onTimeout: () {
              task.cancel();
              throw const SocketException('Server connection timed out');
            },
          );
        } on SocketException {
          continue;
        }
        if (cancelled) {
          active!.destroy();
          break;
        }
        // Never retry a failed TLS handshake through another resolver. Preserve
        // the original hostname for SNI, certificate checks and the Host header.
        return SecureSocket.secure(active!, host: uri.host);
      }
      if (!cancelled) resolver.invalidate();
      throw const SocketException('Unable to connect to the server');
    }

    return ConnectionTask.fromSocket(connect(), cancel);
  };
  return IOClient(client);
}
