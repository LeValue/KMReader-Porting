import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmreader/core/server_dns.dart';
import 'package:kmreader/ui/komga_lan_field.dart';

void main() {
  testWidgets(
    'a phone can switch DNS policy without retaining an obsolete override',
    (tester) async {
      ServerDns dns = (mode: DnsMode.manual, value: '192.168.1.40');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 280,
              child: StatefulBuilder(
                builder: (context, setState) => KomgaLanField(
                  dns: dns,
                  enabled: true,
                  onChanged: (value) => setState(() => dns = value),
                ),
              ),
            ),
          ),
        ),
      );
      Future<void> choose(String label) async {
        await tester.tap(find.byType(DropdownButton<DnsMode>));
        await tester.pumpAndSettle();
        await tester.tap(find.text(label).last);
        await tester.pumpAndSettle();
      }

      expect(find.text('192.168.1.40'), findsOneWidget);
      await choose('Automatic (recommended)');
      expect(dns, automaticDns);
      expect(find.byType(TextField), findsNothing);
      await choose('Google');
      expect(dns.mode, DnsMode.google);
      await choose('Cloudflare');
      expect(dns.mode, DnsMode.cloudflare);
      await choose('Custom DNS over HTTPS');
      await tester.enterText(
        find.byType(TextField),
        'https://resolver.invalid/dns-query',
      );
      expect(dns.value, 'https://resolver.invalid/dns-query');
      await choose('Manual IPv4');
      expect(dns.value, isNull);
      await tester.enterText(find.byType(TextField), '10.0.0.3');
      expect(dns.value, '10.0.0.3');
      await choose('System DNS');
      expect(dns, systemDns);
      expect(tester.takeException(), isNull);
    },
  );
}
