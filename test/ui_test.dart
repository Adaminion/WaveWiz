// 2026-12-18
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wavewiz/ui/browser_page.dart';
import 'package:wavewiz/ui/clip_page.dart';
import 'package:wavewiz/ui/export_dialog.dart';
import 'package:wavewiz/ui/export_flow.dart';
import 'package:wavewiz/ui/filmstrip.dart';
import 'package:wavewiz/ui/folder_picker.dart';
import 'package:wavewiz/wave/kwi.dart';
import 'package:wavewiz/wave/kwv_index.dart';
import 'package:wavewiz/wave/offload.dart';
import 'package:wavewiz/wave/ranges.dart';

// Real footage is optional: the tests that need it skip when it is absent.
const sample = '/Users/adaminion/Movies/wave1113/c0042';
const sample3 = '/Users/adaminion/Movies/wave1113/c0040'; // 2048x512: 3 frames per record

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

  testWidgets('export asks what to export before anything is indexed', (tester) async {
    const channel = MethodChannel('wavewiz/folders');
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => '/Users/someone/Movies/out');
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final clip = _clip('c0077');
    ClipMarks.of(clip).addRange(const FrameRange(100, 199));
    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      ctx = c;
      return const SizedBox();
    })));
    runExportFlow(ctx, [clip]);
    await tester.pumpAndSettle();
    expect(find.byType(ExportConfirmDialog), findsOneWidget);
    expect(find.text('Export 1 range?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  }, skip: !Platform.isMacOS);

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

  testWidgets('transport buttons: previous / next clip swap the page in place', (tester) async {
    final clips = [_clip('c0001'), _clip('c0002'), _clip('c0003')];
    await tester.pumpWidget(MaterialApp(home: ClipPage(clip: clips[1], clips: clips)));
    IconButton btn(String key) => tester.widget<IconButton>(find.byKey(ValueKey(key)));
    expect(find.widgetWithText(AppBar, 'c0002'), findsOneWidget);
    // Nothing indexed (the files do not exist): playing and stepping are off.
    for (final k in ['t-reverse', 't-back', 't-play', 't-pause', 't-stop', 't-forward']) {
      expect(btn(k).onPressed, isNull, reason: k);
    }
    expect(btn('t-prev-clip').onPressed, isNotNull);
    await tester.tap(find.byKey(const ValueKey('t-next-clip')));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(AppBar, 'c0003'), findsOneWidget);
    expect(btn('t-next-clip').onPressed, isNull); // last clip of the folder
    await tester.tap(find.byKey(const ValueKey('t-prev-clip')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('t-prev-clip')));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(AppBar, 'c0001'), findsOneWidget);
    expect(btn('t-prev-clip').onPressed, isNull); // first clip of the folder
    // Opened on its own (no folder list): both are off.
    await tester.pumpWidget(MaterialApp(key: UniqueKey(), home: ClipPage(clip: clips[1])));
    expect(find.widgetWithText(AppBar, 'c0002'), findsOneWidget);
    expect(btn('t-prev-clip').onPressed, isNull);
    expect(btn('t-next-clip').onPressed, isNull);
  });

  testWidgets('filmstrip has a picture per chunk; an unread one opens on its own', (tester) async {
    final base = _clip('c0001');
    final clip = ClipInfo(
      name: base.name,
      dir: base.dir,
      width: base.width,
      height: base.height,
      fps: base.fps,
      shutterAngle: base.shutterAngle,
      colorTemp: base.colorTemp,
      colorMatrix: base.colorMatrix,
      chunkPaths: [for (var i = 0; i < 3; i++) '/nowhere/strip/f00000$i.kwv'],
      totalBytes: base.totalBytes,
      chunkLimit: base.chunkLimit,
      kwiPath: base.kwiPath,
      id: 'ui-test-strip',
    );
    await tester.pumpWidget(MaterialApp(home: ClipPage(clip: clip)));
    for (var i = 0; i < 3; i++) {
      expect(find.byKey(ValueKey('strip-$i')), findsOneWidget);
    }
    await tester.tap(find.byKey(const ValueKey('strip-2')));
    await tester.pump();
    expect(find.byType(ChunkPeek), findsOneWidget);
    expect(find.text('c0001: part 3 of 3'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(ChunkPeek), findsNothing);
  });

  final have = Directory(sample).existsSync();

  testWidgets('transport buttons: step, play, pause, stop', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final clip = ClipInfo.findClips(sample).single;
    await tester.pumpWidget(MaterialApp(home: ClipPage(clip: clip)));
    await tester.runAsync(() async {
      final idx = ClipIndex.forClip(clip);
      while (idx.frameCount == 0 && idx.error == null) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pump();
    Future<void> tap(String key) async {
      await tester.tap(find.byKey(ValueKey(key)));
      await tester.pump();
    }

    int frame() {
      final t = tester.widget<Text>(find.textContaining(RegExp(r'^Frame \d+ / '))).data!;
      return int.parse(RegExp(r'^Frame (\d+)').firstMatch(t)!.group(1)!);
    }

    expect(frame(), 1);
    await tap('t-forward');
    await tap('t-forward');
    expect(frame(), 3);
    await tap('t-back');
    expect(frame(), 2);
    await tap('t-play');
    expect(find.textContaining('▶ 30 fps'), findsOneWidget);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50)); // a second of playback
    }
    expect(frame(), greaterThan(10));
    await tap('t-play'); // again: next speed
    expect(find.textContaining('▶ 120 fps'), findsOneWidget);
    await tap('t-pause');
    expect(find.textContaining('fps  ·  '), findsNothing);
    final paused = frame();
    expect(paused, greaterThan(10));
    await tester.pump(const Duration(milliseconds: 500));
    expect(frame(), paused); // pause keeps the position
    await tap('t-reverse');
    expect(find.textContaining('◀ 30 fps'), findsOneWidget);
    await tap('t-stop');
    expect(find.textContaining('fps  ·  '), findsNothing);
    expect(frame(), 1); // stop returns to the first frame
  }, skip: !have);

  testWidgets('clip page steps through the frames of a record', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final clip = ClipInfo.findClips(sample3).single;
    await tester.pumpWidget(MaterialApp(home: ClipPage(clip: clip)));
    final idx = ClipIndex.forClip(clip);
    await tester.runAsync(() async {
      while (!idx.complete && idx.error == null) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pump();
    expect(idx.subFrames, 3);
    final records = idx.chunks.fold(0, (a, c) => a + c!.length);
    expect(idx.frameCount, 3 * records);
    String label() => tester.widget<Text>(find.textContaining(RegExp(r'^Frame \d+ / '))).data!;
    final first = idx.cameraFrameNumber(0)!;
    // Every sensor frame counts; the camera's number is the record's, with
    // the frame's place in it.
    expect(label(), startsWith('Frame 1 / ${3 * records}  (camera #$first·1)'));
    Future<void> forward() async {
      await tester.tap(find.byKey(const ValueKey('t-forward')));
      await tester.pump();
    }

    await forward();
    expect(label(), startsWith('Frame 2 / ${3 * records}  (camera #$first·2)'));
    await forward();
    await forward();
    expect(label(), startsWith('Frame 4 / ${3 * records}  (camera #${first + 1}·1)'));
    // Real time follows the sensor's frame rate: frame 4 is 3 frame times in.
    expect(label(), endsWith('${(3 / clip.fps).toStringAsFixed(3)} s real time'));
  }, skip: !Directory(sample3).existsSync());

  testWidgets('clip page hides the edge rows, as video exports cut them', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final clip = ClipInfo.findClips(sample3).single; // 2048x512
    await tester.pumpWidget(MaterialApp(home: ClipPage(clip: clip)));
    final idx = ClipIndex.forClip(clip);
    await tester.runAsync(() async {
      while (idx.frameCount == 0 && idx.error == null) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pump();
    final picture = find.byType(RawImage);
    // Decoding runs outside the test's clock: wait for it in real time.
    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 200 && !done(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      expect(done(), isTrue);
    }

    ui.Image? image() => picture.evaluate().isEmpty ? null : tester.widget<RawImage>(picture).image;
    void expectShape() {
      final box = tester.getSize(picture);
      expect(box.width / box.height, closeTo(2048 / (512 - 8), 0.005));
    }

    // The preview has every row; the box shows it without 6 + 2 of 512.
    await until(() => image() != null);
    expect((image()!.width, image()!.height), (256, 64));
    expectShape();
    expect(find.textContaining('LL2 preview'), findsOneWidget);
    // At rest the full-resolution picture replaces it, made without them.
    await tester.pump(const Duration(milliseconds: 300));
    await until(() => image()!.height != 64);
    expect((image()!.width, image()!.height), (2048, 504));
    expectShape();
    expect(find.textContaining('full resolution'), findsOneWidget);
  }, skip: !Directory(sample3).existsSync());

  testWidgets('offload dialog closes itself only when asked to (a video export follows)', (tester) async {
    final clip = ClipInfo.findClips(sample).single;
    final idx = ClipIndex([clip.chunkPaths.first])..put(0, scanChunk(clip.chunkPaths.first, maxFrames: 8));
    final dest = Directory.systemTemp.createTempSync('wavewiz_ui_test');
    addTearDown(() => dest.deleteSync(recursive: true));
    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      ctx = c;
      return const SizedBox();
    })));
    Future<bool> run(String name, bool autoClose) async {
      final plan = OffloadPlan([
        OffloadItem(name: name, kwiPath: clip.kwiPath, chunkLimit: 1 << 30, runs: idx.runs(0, 5)),
      ]);
      final result = showExportDialog(ctx, plan, dest.path, autoClose: autoClose);
      await tester.pump();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.runAsync(() async {
        final kwi = File('${dest.path}/$name/$name.kwi');
        for (var i = 0; i < 200 && !kwi.existsSync(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pumpAndSettle();
      if (!autoClose) {
        expect(find.text('Offload complete'), findsOneWidget);
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
      }
      expect(find.byType(AlertDialog), findsNothing);
      return result;
    }

    expect(await run('stays-open', false), isTrue);
    expect(await run('closes-itself', true), isTrue);
  }, skip: !have);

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

