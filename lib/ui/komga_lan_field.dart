import 'package:flutter/material.dart';

import '../core/server_dns.dart';
import 'strings.dart';

class KomgaLanField extends StatelessWidget {
  const KomgaLanField({
    super.key,
    required this.dns,
    required this.onChanged,
    required this.enabled,
  });

  final ServerDns dns;
  final ValueChanged<ServerDns> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final mode = dns.mode;
    final manual = mode == DnsMode.manual;
    String label(DnsMode item) => tr(context, switch (item) {
      DnsMode.automatic => 'Automatic (recommended)',
      DnsMode.system => 'System DNS',
      DnsMode.google => 'Google',
      DnsMode.cloudflare => 'Cloudflare',
      DnsMode.custom => 'Custom DNS over HTTPS',
      DnsMode.manual => 'Manual IPv4',
    });
    final detail = switch (mode) {
      DnsMode.automatic => 'For HTTPS domains, try system DNS first. If it fails, send the hostname to Google over HTTPS.',
      DnsMode.system => 'Use the device resolver only.',
      DnsMode.google || DnsMode.cloudflare =>
        'Resolve the server hostname with {provider} over HTTPS.',
      DnsMode.custom =>
        'Enter a DNS over HTTPS endpoint that accepts RFC 8484 POST requests.',
      DnsMode.manual =>
        'Connect to this private IP and verify the HTTPS hostname.',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 12),
        DropdownButtonFormField<DnsMode>(
          initialValue: mode,
          isExpanded: true,
          decoration: InputDecoration(labelText: tr(context, 'Server DNS')),
          items: [
            for (final item in DnsMode.values)
              DropdownMenuItem(
                value: item,
                child: Text(label(item), overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: !enabled
              ? null
              : (next) {
                  if (next != null && next != mode) {
                    onChanged((mode: next, value: null));
                  }
                },
        ),
        if (manual || mode == DnsMode.custom) ...[
          const SizedBox(height: 12),
          TextFormField(
            key: ValueKey(mode),
            initialValue: dns.value,
            enabled: enabled,
            keyboardType: manual
                ? const TextInputType.numberWithOptions(decimal: true)
                : TextInputType.url,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (value) => onChanged((mode: mode, value: value)),
            decoration: InputDecoration(
              labelText: tr(
                context,
                manual ? 'Private IPv4 address' : 'DNS over HTTPS URL',
              ),
              hintText: manual
                  ? '192.168.1.50'
                  : 'https://dns.example.org/dns-query',
            ),
          ),
        ],
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
          child: Text(
            tr(context, detail, {'provider': label(mode)}),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}
