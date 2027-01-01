import 'dart:io';

enum DnsMode { automatic, system, google, cloudflare, custom, manual }

typedef ServerDns = ({DnsMode mode, String? value});

const ServerDns systemDns = (mode: DnsMode.system, value: null);
const ServerDns automaticDns = (mode: DnsMode.automatic, value: null);

ServerDns readServerDns(Map<String, dynamic> profile) {
  // Profiles without an explicit mode predate DoH. Preserve their DNS policy.
  final mode =
      DnsMode.values.where((m) => m.name == profile['dnsMode']).firstOrNull ??
      (profile['lanIp'] != null ? DnsMode.manual : DnsMode.system);
  return (
    mode: mode,
    value: switch (mode) {
      DnsMode.manual => profile['lanIp'] as String?,
      DnsMode.custom => profile['dohEndpoint'] as String?,
      _ => null,
    },
  );
}

bool isDnsName(String host) =>
    host.length <= 253 &&
    host.contains('.') &&
    InternetAddress.tryParse(host) == null &&
    host
        .split('.')
        .every(
          (s) =>
              RegExp(r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$')
                  .hasMatch(s),
        );

bool canUseAutomaticDns(Uri base) {
  if (base.scheme != 'https' || !isDnsName(base.host)) return false;
  // Do not leak local discovery or private namespaces to a public resolver.
  return !const [
    'local',
    'localdomain',
    'lan',
    'internal',
    'home',
    'arpa',
    'localhost',
    'ts.net',
  ].any((suffix) => base.host == suffix || base.host.endsWith('.$suffix'));
}

ServerDns normalizeServerDns(Uri base, ServerDns dns) {
  final mode = dns.mode;
  if (mode == DnsMode.system || mode == DnsMode.automatic) {
    return (mode: mode, value: null);
  }
  if (base.scheme != 'https' || !isDnsName(base.host)) {
    throw const FormatException('Use an HTTPS domain for this DNS mode.');
  }
  final value = dns.value?.trim() ?? '';
  if (mode == DnsMode.custom) {
    final endpoint = Uri.tryParse(value);
    if (endpoint == null ||
        endpoint.scheme != 'https' ||
        endpoint.host.isEmpty ||
        endpoint.hasFragment ||
        endpoint.userInfo.isNotEmpty ||
        endpoint.hasQuery ||
        endpoint.port < 1 ||
        endpoint.port > 65535) {
      throw const FormatException(
        'Enter an HTTPS DNS endpoint without credentials, query or fragment.',
      );
    }
    return (mode: mode, value: endpoint.toString());
  }
  if (mode == DnsMode.manual) {
    final address = InternetAddress.tryParse(value);
    if (address != null &&
        address.type == InternetAddressType.IPv4 &&
        address.address == value) {
      final bytes = address.rawAddress;
      if (bytes[0] == 10 ||
          bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31 ||
          bytes[0] == 192 && bytes[1] == 168) {
        return (mode: mode, value: value);
      }
    }
    throw const FormatException('Enter a private IPv4 address without a port.');
  }
  return (mode: mode, value: null);
}
