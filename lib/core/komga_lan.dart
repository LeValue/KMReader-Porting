import 'dart:io';

import 'package:http/io_client.dart';

/// The optional route changes only the TCP destination. The account, URLs,
/// Host header and TLS identity always use the configured Komga hostname.
String? normalizeLanIp(Uri base, String? input) {
  final ip = input?.trim() ?? '';
  if (ip.isEmpty) return null;
  if (base.scheme != 'https' ||
      !base.host.contains('.') ||
      InternetAddress.tryParse(base.host) != null) {
    throw const FormatException(
      'Use an HTTPS domain with a private IP address.',
    );
  }
  final address = InternetAddress.tryParse(ip);
  if (address != null &&
      address.type == InternetAddressType.IPv4 &&
      address.address == ip) {
    final bytes = address.rawAddress;
    if (bytes[0] == 10 ||
        bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31 ||
        bytes[0] == 192 && bytes[1] == 168) {
      return ip;
    }
  }
  throw const FormatException('Enter a private IPv4 address without a port.');
}

IOClient komgaLanClient(Uri base, String ip) {
  final value = normalizeLanIp(base, ip);
  if (value == null) {
    throw const FormatException('Enter a private IPv4 address without a port.');
  }
  final address = InternetAddress(value);
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 25)
    ..findProxy = (_) => 'DIRECT';
  client.connectionFactory = (uri, proxyHost, proxyPort) async {
    if (uri.origin != base.origin || proxyHost != null || proxyPort != null) {
      throw const SocketException('Unexpected Komga connection destination');
    }
    final tcp = await Socket.startConnect(address, uri.port);
    // A custom HttpClient connection factory must perform the TLS handshake
    // itself. Using the hostname here preserves SNI and certificate checks.
    final socket = tcp.socket.then(
      (raw) => SecureSocket.secure(raw, host: uri.host),
    );
    return ConnectionTask.fromSocket(socket, tcp.cancel);
  };
  return IOClient(client);
}
