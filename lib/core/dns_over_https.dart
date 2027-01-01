import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'server_dns.dart';

typedef DnsAnswer = ({List<InternetAddress> addresses, int ttl});

const _mediaType = 'application/dns-message';
const _invalid = SocketException('Invalid DNS response');

/// RFC 8484 wire format. The resolver gets just the DNS question, never a
/// Komga URL, API key, account credentials or the server port.
Future<DnsAnswer> lookupHttps(Uri endpoint, String host) async {
  if (endpoint.scheme != 'https' || endpoint.userInfo.isNotEmpty) {
    throw _invalid;
  }
  final http = HttpClient()..connectionTimeout = const Duration(seconds: 4);
  Future<DnsAnswer> query(int type) async {
    final question = dnsQuestion(host, type);
    final request = await http.postUrl(endpoint);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptHeader, _mediaType);
    request.headers.set(HttpHeaders.contentTypeHeader, _mediaType);
    request.contentLength = question.length;
    request.add(question);
    final response = await request.close();
    if (response.statusCode != 200 ||
        response.headers.contentType?.mimeType != _mediaType) {
      throw _invalid;
    }
    final buffer = BytesBuilder(copy: false);
    await for (final bytes in response) {
      if (buffer.length + bytes.length > 65535) throw _invalid;
      buffer.add(bytes);
    }
    final age = int.tryParse(response.headers.value('age') ?? '') ?? 0;
    return parseDnsAnswer(buffer.takeBytes(), host, type, age: age);
  }

  try {
    final ipv4 = await query(1).timeout(const Duration(seconds: 5));
    if (ipv4.addresses.isNotEmpty) return ipv4;
    return await query(28).timeout(const Duration(seconds: 5));
  } on FormatException {
    throw _invalid;
  } on HttpException {
    throw _invalid;
  } finally {
    http.close(force: true);
  }
}

Uint8List dnsQuestion(String host, int type) {
  if (!isDnsName(host)) throw const FormatException('Invalid DNS name');
  return Uint8List.fromList([
    // ID zero, recursion desired, one question.
    0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0,
    for (final label in host.split('.')) ...[
      label.length,
      ...ascii.encode(label),
    ],
    0, 0, type, 0, 1,
  ]);
}

DnsAnswer parseDnsAnswer(
  Uint8List bytes,
  String host,
  int type, {
  int age = 0,
}) {
  final data = ByteData.sublistView(bytes);
  var offset = 0;
  int take(int length) {
    final start = offset;
    if (start + length > bytes.length) throw _invalid;
    offset += length;
    return start;
  }

  int word() => data.getUint16(take(2));
  String name() {
    var cursor = offset;
    int? resume;
    final labels = <String>[];
    var length = 0;
    // A name can refer to an earlier label via a compression pointer.
    for (var hops = 0; hops < 160 && cursor < bytes.length; hops++) {
      final n = bytes[cursor++];
      if (n == 0) {
        offset = resume ?? cursor;
        return labels.join('.').toLowerCase();
      }
      if (n & 0xc0 == 0xc0 && cursor < bytes.length) {
        final next = ((n & 63) << 8) | bytes[cursor++];
        if (next < 12 || next >= cursor - 2) throw _invalid;
        resume ??= cursor;
        cursor = next;
        continue;
      }
      length += n + 1;
      if (n > 63 || cursor + n > bytes.length || length > 254) throw _invalid;
      final label = String.fromCharCodes(bytes, cursor, cursor + n);
      if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(label)) throw _invalid;
      labels.add(label);
      cursor += n;
    }
    throw _invalid;
  }

  if (word() != 0) throw _invalid;
  final flags = word();
  if (flags & 0xfa0f != 0x8000 || word() != 1) throw _invalid;
  final count = word();
  take(4);
  final query = host.toLowerCase();
  if (name() != query || word() != type || word() != 1 || count > 128) {
    throw _invalid;
  }
  final aliases = <String, String>{};
  final results = <String, List<InternetAddress>>{};
  var ttl = 300;
  for (var i = 0; i < count; i++) {
    final owner = name();
    final kind = word();
    final family = word();
    final seconds = data.getUint32(take(4));
    final size = word();
    if (family != 1 || (kind != type && kind != 5)) {
      take(size);
      continue;
    }
    if (seconds < ttl) ttl = seconds;
    if (kind == 5) {
      final end = offset + size;
      final target = name();
      if (offset != end || aliases.containsKey(owner)) throw _invalid;
      aliases[owner] = target;
    } else {
      if (size != (type == 1 ? 4 : 16)) throw _invalid;
      final start = take(size);
      final address = InternetAddress.fromRawAddress(
        Uint8List.sublistView(bytes, start, offset),
      );
      (results[owner] ??= []).add(address);
    }
  }
  var owner = query;
  final seen = <String>{};
  while (aliases.containsKey(owner)) {
    if (!seen.add(owner) || results.containsKey(owner)) throw _invalid;
    owner = aliases[owner]!;
  }
  return (
    addresses: results[owner] ?? <InternetAddress>[],
    ttl: ttl - age.clamp(0, ttl),
  );
}
