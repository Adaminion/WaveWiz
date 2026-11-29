// 2026-11-28
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavewiz/ui/frame_image.dart';
import 'package:wavewiz/wave/dark_frame.dart';
import 'package:wavewiz/wave/ll2.dart';

/// A picture whose row r is the grey [step] * r.
Ll2Image _rows(int w, int h, int step) {
  final px = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final o = (y * w + x) * 4;
      px[o] = px[o + 1] = px[o + 2] = y * step;
      px[o + 3] = 255;
    }
  }
  return Ll2Image(px, w, h, BlackMap.flat([0, 0, 0], w, h));
}

void main() {
  /// The grey of every row of what [views] draw, each [width] wide.
  Future<List<List<int>>> shown(WidgetTester tester, int width, List<Widget> views) async {
    tester.view.physicalSize = const Size(400, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final keys = [for (final _ in views) GlobalKey()];
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.topLeft,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (var i = 0; i < views.length; i++)
            SizedBox(width: width.toDouble(), child: RepaintBoundary(key: keys[i], child: views[i])),
        ]),
      ),
    ));
    final out = <List<int>>[];
    for (final k in keys) {
      final b = k.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final data = await tester.runAsync(() async {
        final img = await b.toImage();
        final bd = await img.toByteData();
        final r = (width: img.width, px: bd!.buffer.asUint8List());
        img.dispose();
        return r;
      });
      expect(data!.width, width);
      // The middle column: every row is one grey across.
      out.add([for (var o = (width ~/ 2) * 4; o < data.px.length; o += width * 4) data.px[o]]);
    }
    return out;
  }

  testWidgets('a full-resolution picture is made without its edge rows', (tester) async {
    final img = await tester.runAsync(() => toUiImage(_rows(8, 16, 10), top: 6, bottom: 2));
    addTearDown(img!.dispose);
    expect((img.width, img.height), (8, 8));
    // Shown in full: FrameView cuts nothing off a picture of the box's shape.
    final rows = await shown(tester, 8, [FrameView(image: img, width: 8, height: 16, top: 6, bottom: 2)]);
    expect(rows.single, [for (var r = 6; r < 14; r++) r * 10]);
  });

  testWidgets('a whole picture is shown without its edge rows', (tester) async {
    final img = await tester.runAsync(() => toUiImage(_rows(8, 16, 10)));
    addTearDown(img!.dispose);
    final rows = await shown(tester, 8, [FrameView(image: img, width: 8, height: 16, top: 6, bottom: 2)]);
    expect(rows.single, [for (var r = 6; r < 14; r++) r * 10]);
  });

  testWidgets('a small preview is cut to the same part of the picture', (tester) async {
    // An eighth of a 32x64 picture, as the LL2 preview is: the 6 + 2 rows to
    // hide are parts of its first and last row.
    final img = await tester.runAsync(() => toUiImage(_rows(4, 8, 30)));
    addTearDown(img!.dispose);
    final rows = await shown(tester, 32, [
      FrameView(image: img, width: 32, height: 64),
      FrameView(image: img, width: 32, height: 64, top: 6, bottom: 2),
    ]);
    expect(rows[0].length, 64);
    expect(rows[1].length, 56);
    // The same picture, less the hidden rows: nothing moved or changed size.
    for (var y = 0; y < 56; y++) {
      expect(rows[1][y], closeTo(rows[0][y + 6], 2), reason: 'row $y');
    }
    expect(rows[0].first, lessThan(rows[1].first)); // it does start lower down
  });
}
