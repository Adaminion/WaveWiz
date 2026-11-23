// 2026-11-23
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavewiz/ui/browser_page.dart';
import 'package:wavewiz/ui/clip_page.dart';
import 'package:wavewiz/ui/export_dialog.dart';
import 'package:wavewiz/ui/export_flow.dart';
import 'package:wavewiz/ui/folder_picker.dart';
import 'package:wavewiz/wave/kwi.dart';
import 'package:wavewiz/wave/kwv_index.dart';
import 'package:wavewiz/wave/ranges.dart';

ClipInfo _clip(String name, {int bytes = 32727664640}) => ClipInfo(
      name: name,
      dir: '/nowhere/$name',
      width: 2048,
      height: 1536,
      fps: 1049,
      shutterAngle: 360,
      colorTemp: 5600,
      colorMatrix: ClipInfo.defaultMatrix,
      chunkPaths: ['/nowhere/$name/f000000.kwv'],
      totalBytes: bytes,
      chunkLimit: 1 << 30,
      kwiPath: '/nowhere/$name/$name.kwi',
      id: 'ui-test-$name',
    );

/// One range [start]..[end] of a clip, with the extra frame the export copies.
ExportPending _pending(String name, int start, int end) {
  final n = end - start + 2;
  return (
    clip: _clip(name),
    frames: [FrameRange(start, end)],
    ranges: [
      [
        RunData('/nowhere/$name/f000000.kwv', Int64List(n),
            Uint32List.fromList(List.filled(n, 700000)))
      ]
    ],
  );
}

Future<void> _pumpDialog(WidgetTester tester, List<ExportPending> pending) async {
  // About the window of the bug report: the dialog used to overflow in it.
  tester.view.physicalSize = const Size(700, 520);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    home: ExportConfirmDialog(pending: pending, dest: '/Users/someone/Movies/wavewiz tests/'),
  ));
  // The video options make the dialog tallest: switch them on where ffmpeg
  // (which preselects them) is not installed.
  if (find.textContaining('Resolution').evaluate().isEmpty) {
    await tester.tap(find.text('H.264 video'));
    await tester.pump();
  }
}

void main() {
  test('elapsed time and estimate text', () {
    expect(fmtDuration(42), '42 s');
    expect(fmtDuration(185), '3 min 05 s');
    expect(fmtDuration(3720), '1 h 02 min');
    expect(fmtElapsedEta(60, 0.25, true), 'Elapsed 1 min 00 s  ·  about 3 min 00 s left');
    expect(fmtElapsedEta(2, 0.5, true), 'Elapsed 2 s'); // too early to guess
    expect(fmtElapsedEta(90, 1, false), 'Elapsed 1 min 30 s');
  });

  test('playback only stops at the end it is heading for', () {
    // A ticker's first tick has dt = 0: that must not stop playback at the
    // first frame (forward) or the last frame (backward).
    expect(advancePlayhead(0, 1, 30, 0, 100), (pos: 0.0, ended: false));
    expect(advancePlayhead(100, -1, 30, 0, 100), (pos: 100.0, ended: false));
    expect(advancePlayhead(0, 1, 30, 0.5, 100), (pos: 15.0, ended: false));
    expect(advancePlayhead(50, -1, 30, 0.5, 100), (pos: 35.0, ended: false));
    expect(advancePlayhead(95, 1, 30, 0.5, 100), (pos: 100.0, ended: true));
    expect(advancePlayhead(5, -1, 30, 0.5, 100), (pos: 0.0, ended: true));
    // Nothing to play at the end you are heading for, or in a one-frame clip.
    expect(advancePlayhead(100, 1, 30, 0, 100).ended, isTrue);
    expect(advancePlayhead(0, 1, 30, 0, 0).ended, isTrue);
  });

  testWidgets('export dialog fits a small window and flags a one-frame range', (tester) async {
    await _pumpDialog(tester, [
      _pending('wavewiz-261120-1816-2032fps-c0011-01', 1003, 1354),
      _pending('wavewiz-261120-1816-2032fps-c0021-01', 0, 25120),
      _pending('wavewiz-261120-1816-2408fps-c0025-01', 0, 14216),
      _pending('c0009', 18207, 18207),
      _pending('c0010', 500, 510),
    ]);
    expect(tester.takeException(), isNull); // no "overflowed by N pixels"
    expect(find.textContaining('c0009: frame 18208 only (1 frame)'), findsOneWidget);
    expect(find.textContaining('c0010: frames 501 → 511 (11 frames)'), findsOneWidget);
    expect(find.textContaining('c0011'), findsWidgets);
    expect(find.textContaining('c0011-01: frame'), findsNothing);
    expect(find.text('Export anyway'), findsOneWidget);
    // The example name does not repeat the source folder's prefix, date and fps.
    expect(find.textContaining('fps-c0011-01-01.mp4'), findsOneWidget);
    expect(find.textContaining('fps-wavewiz-'), findsNothing);
  });

  testWidgets('export dialog has no warning for ranges of normal length', (tester) async {
    await _pumpDialog(tester, [
      _pending('c0001', 0, 6844),
      _pending('c0002', 100, 100 + kShortRangeFrames - 1),
    ]);
    expect(tester.takeException(), isNull);
    expect(find.textContaining('Very short'), findsNothing);
    expect(find.text('Export'), findsOneWidget);
  });

  testWidgets('clip card shows the size and all details at any width', (tester) async {
    for (final w in [180.0, 224.0, 300.0]) {
      await tester.pumpWidget(MaterialApp(
        home: Center(
          child: SizedBox(
            width: w,
            height: w / 1.25,
            child: ClipCard(clip: _clip('wavewiz-261122-1948-1049fps-c0009-01', bytes: 1399296)),
          ),
        ),
      ));
      expect(tester.takeException(), isNull, reason: 'width $w');
      expect(find.text('1.4 MB'), findsOneWidget);
      expect(find.text('2048×1536'), findsOneWidget);
      expect(find.text('1049 fps'), findsOneWidget);
      expect(find.text('360°'), findsOneWidget);
    }
    await tester.pumpWidget(MaterialApp(home: ClipCard(clip: _clip('c0009'))));
    expect(find.text('32.73 GB'), findsOneWidget);
  });

  testWidgets('destination chooser asks the app panel on macOS', (tester) async {
    const channel = MethodChannel('wavewiz/folders');
    MethodCall? seen;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      seen = call;
      return '/Users/someone/Movies/new folder';
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final got = await pickDestinationFolder(title: 'Choose', initialDirectory: '/Users/someone/Movies');
    expect(got, '/Users/someone/Movies/new folder');
    expect(seen!.method, 'pickFolder');
    expect(seen!.arguments, {'title': 'Choose', 'initialDirectory': '/Users/someone/Movies'});
  }, skip: !Platform.isMacOS);
}

