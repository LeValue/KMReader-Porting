import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kmreader/core/models.dart';
import 'package:kmreader/core/page_motion.dart';
import 'package:kmreader/features/reader/cover_page.dart';

void main() {
  test(
    'existing reader animation choices migrate while new defaults use cover',
    () {
      expect(ReaderPreferences.fromJson({}).transition, 'cover');
      expect(ReaderPreferences.fromJson({'animate': true}).transition, 'slide');
      final prefs = const ReaderPreferences().copy(
        transition: 'slide',
        animate: false,
      );
      final restored = ReaderPreferences.fromJson(prefs.toJson());
      expect(restored.transition, 'slide');
      expect(restored.animate, false);
    },
  );
  for (final rtl in [false, true]) {
    testWidgets(
      'cover seam follows fitted spreads and leaves both margins clear, RTL=$rtl',
      (tester) async {
        final pages = PageController();
        final key = GlobalKey();
        const bounds = [
          Rect.fromLTWH(100, 0, 200, 200),
          Rect.fromLTWH(60, 0, 280, 200),
        ];
        await tester.pumpWidget(
          MaterialApp(
            home: Center(
              child: SizedBox(
                width: 400,
                height: 200,
                child: RepaintBoundary(
                  key: key,
                  child: ColoredBox(
                    color: Colors.black,
                    child: PageView.builder(
                      controller: pages,
                      reverse: rtl,
                      pageSnapping: false,
                      itemCount: 2,
                      physics: const NeverScrollableScrollPhysics(),
                      itemBuilder: (_, i) => CoverPage(
                        controller: pages,
                        index: i,
                        reverse: rtl,
                        background: Colors.black,
                        paperBounds: (_, index) => bounds[index],
                        child: Center(
                          child: SizedBox(
                            width: bounds[i].width,
                            height: 200,
                            child: ColoredBox(
                              color: i == 0
                                  ? const Color(0xffff0000)
                                  : const Color(0xff0000ff),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        for (final p in [.25, .75, .5]) {
          pages.jumpTo(400 * p);
          await tester.pumpAndSettle();
          final boundary =
              key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          final row = (await tester.runAsync(() async {
            final image = await boundary.toImage();
            final pixels = (await image.toByteData())!.buffer.asUint8List();
            image.dispose();
            return pixels.sublist(100 * 400 * 4, 101 * 400 * 4);
          }))!;
          int channel(int x, int c) => row[(rtl ? 399 - x : x) * 4 + c];
          final seam = (300 - 240 * p).round();
          expect(channel(seam - 1, 0), greaterThan(180));
          expect(channel(seam, 2), 255);
          expect(channel((300 + 40 * p).round(), 2), 0);
          expect(channel(59, 0), 0);
        }
        await tester.pumpWidget(const SizedBox());
        pages.dispose();
      },
    );
  }
  for (final cover in [true, false]) {
    testWidgets(
      'sheet transitions retain decoded artwork at both endpoints: cover=$cover',
      (tester) async {
        final pages = PageController();
        final mounts = <int, int>{};
        await tester.pumpWidget(
          MaterialApp(
            home: SizedBox(
              width: 200,
              height: 200,
              child: PageView.builder(
                controller: pages,
                allowImplicitScrolling: true,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: 2,
                itemBuilder: (_, i) => CoverPage(
                  controller: pages,
                  index: i,
                  reverse: false,
                  background: Colors.black,
                  cover: cover,
                  child: _TrackedArtwork(
                    onMount: () => mounts[i] = (mounts[i] ?? 0) + 1,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final extent = pages.position.viewportDimension;
        for (final fraction in [
          .001,
          .25,
          .75,
          .999,
          1.0,
          .999,
          .5,
          .001,
          0.0,
        ]) {
          pages.jumpTo(extent * fraction);
          await tester.pumpAndSettle();
        }
        expect(
          mounts.values,
          everyElement(1),
          reason: 'Recreating the image subtree flashes its loading state',
        );
        await tester.pumpWidget(const SizedBox());
        pages.dispose();
      },
    );
  }
  for (final cover in [true, false]) {
    for (final rtl in [false, true]) {
      testWidgets(
        'reader sheet motion preserves layering and final artwork; cover=$cover RTL=$rtl',
        (tester) async {
          tester.view.physicalSize = const Size(200, 200);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final pages = PageController();
          final key = GlobalKey();
          await tester.pumpWidget(
            MaterialApp(
              home: RepaintBoundary(
                key: key,
                child: PageView.builder(
                  controller: pages,
                  pageSnapping: false,
                  reverse: rtl,
                  physics: const NeverScrollableScrollPhysics(),
                  itemCount: 2,
                  itemBuilder: (_, index) => CoverPage(
                    controller: pages,
                    cover: cover,
                    motion: const PageMotion(),
                    index: index,
                    reverse: rtl,
                    background: Colors.white,
                    child: index == 0
                        ? Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(child: ColoredBox(color: Colors.red)),
                              Expanded(child: ColoredBox(color: Colors.green)),
                            ],
                          )
                        : const ColoredBox(color: Colors.blue),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          Future<List<int>> pixel(int x) async =>
              (await tester.runAsync(() async {
                final boundary =
                    key.currentContext!.findRenderObject()!
                        as RenderRepaintBoundary;
                final image = await boundary.toImage();
                final data = await image.toByteData(
                  format: ui.ImageByteFormat.rawRgba,
                );
                final bytes = data!.buffer.asUint8List();
                final value = bytes.sublist(
                  (100 * image.width + x) * 4,
                  (100 * image.width + x) * 4 + 4,
                );
                image.dispose();
                return value;
              }))!;
          pages.position.jumpTo(50);
          await tester.pumpAndSettle();
          final old = await pixel(rtl ? 125 : 75);
          final stock = cover
              ? (rtl ? [76, 175, 80, 255] : [244, 67, 54, 255])
              : (rtl ? [244, 67, 54, 255] : [76, 175, 80, 255]);
          for (var channel = 0; channel < 3; channel++) {
            expect(
              old[channel],
              cover ? closeTo(stock[channel] * .935, 2) : stock[channel],
            );
          }
          final lower = await pixel(rtl ? 15 : 185);
          expect(lower[2], inInclusiveRange(210, 243));
          expect(lower[0], lessThan(40));
          // Shade changes in space as well as time, without tinting the upper
          // page. The covered page darkens towards the moving paper edge.
          if (!cover) {
            final underlay = find.byWidgetPredicate(
              (widget) => widget is ColoredBox && widget.color == Colors.blue,
            );
            expect(
              tester.getTopLeft(underlay).dx,
              closeTo(rtl ? -15 : 15, .01),
            );
            final near = await pixel(rtl ? 45 : 155);
            expect(near[2], lessThan(lower[2] - 3));
          }
          pages.jumpToPage(1);
          await tester.pumpAndSettle();
          expect(await pixel(100), [33, 150, 243, 255]);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          pages.dispose();
        },
      );
    }
  }
}

class _TrackedArtwork extends StatefulWidget {
  const _TrackedArtwork({required this.onMount});
  final VoidCallback onMount;
  @override
  State<_TrackedArtwork> createState() => _TrackedArtworkState();
}

class _TrackedArtworkState extends State<_TrackedArtwork> {
  @override
  void initState() {
    super.initState();
    widget.onMount();
  }

  @override
  Widget build(BuildContext context) => const ColoredBox(color: Colors.red);
}
