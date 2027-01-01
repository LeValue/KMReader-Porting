import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmreader/ui/komga_lan_field.dart';

void main() {
  testWidgets(
    'a private route can be entered, inspected and cleared on a phone',
    (tester) async {
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              child: KomgaLanField(controller: controller, enabled: true),
            ),
          ),
        ),
      );
      expect(find.text('System DNS'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      await tester.tap(find.text('Server DNS'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '192.168.1.50');
      await tester.tap(find.text('Server DNS'));
      await tester.pumpAndSettle();
      expect(find.text('192.168.1.50'), findsOneWidget);
      await tester.tap(find.text('Server DNS'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Use system DNS'));
      await tester.pumpAndSettle();
      expect(controller.text, isEmpty);
      expect(find.text('System DNS'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
