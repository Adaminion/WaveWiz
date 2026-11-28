// 2026-11-28
// Several sensor frames per record (reduced heights): indexing, decoding of
// every frame of a record at each size, video export and saved marks.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavewiz/app_store.dart';
import 'package:wavewiz/wave/full.dart';
import 'package:wavewiz/wave/kwi.dart';
import 'package:wavewiz/wave/kwv_index.dart';
import 'package:wavewiz/wave/ll1.dart';
import 'package:wavewiz/wave/ll2.dart';
import 'package:wavewiz/wave/offload.dart';
import 'package:wavewiz/wave/ranges.dart';
import 'package:wavewiz/wave/video_export.dart';

// Real footage is optional: the tests that need it skip when it is absent.
const sample2k = '/Users/adaminion/Movies/wave1113/c0040'; // 2048x512: 3 frames per record
const sample4k = '/Users/adaminion/Movies/wavewiz tests/261128/c0001'; // 4096x704: 4 per record

/// An index of two chunks with [subs] frames per record: 4 records, then 2.
ClipIndex _index(int subs) {
  ChunkIndex chunk(int records, int firstNumber) => ChunkIndex(
        Int64List.fromList([for (var i = 0; i < records; i++) 1000 * i]),
        Uint32List.fromList(List.filled(records, 400)),
        Uint32List.fromList([for (var i = 0; i < records; i++) firstNumber + i]),
        Uint16List(records),
        Uint8List(records),
        Uint32List.fromList(List.filled(records, 1000)),
        subs,
      );
  return ClipIndex(['a.kwv', 'b.kwv'])
    ..put(0, chunk(4, 70))
    ..put(1, chunk(2, 74));
}

ClipIndex _indexOf(ClipInfo c, {int? maxRecords}) {
  final idx = ClipIndex([c.chunkPaths.first]);
  idx.put(0, scanChunk(c.chunkPaths.first, maxFrames: maxRecords));
  return idx;
}

/// Mean difference between [big], shrunk to the size of [small], and [small].
double _diff(Ll2Image big, Ll2Image small) {
  final f = big.width ~/ small.width;
  var sum = 0.0, n = 0;
  for (var y = 2; y < small.height - 2; y++) {
    for (var x = 2; x < small.width - 2; x++) {
      for (var c = 0; c < 3; c++) {
        var acc = 0;
        for (var dy = 0; dy < f; dy++) {
          for (var dx = 0; dx < f; dx++) {
            acc += big.rgba[((y * f + dy) * big.width + x * f + dx) * 4 + c];
          }
        }
        sum += (acc / (f * f) - small.rgba[(y * small.width + x) * 4 + c]).abs();
        n++;
      }
    }
  }
  return sum / n;
}

void main() {
  test('video frames lose the edge rows, like Wave Player exports', () {
    // Full resolution: 6 sensor rows at the top and 2 at the bottom.
    expect(videoCrop(576, full: true), (top: 6, bottom: 2));
    expect(videoSize(2048, 576, full: true), (width: 2048, height: 568));
    expect(videoSize(2048, 256, full: true), (width: 2048, height: 248));
    expect(videoSize(4096, 3072, full: true), (width: 4096, height: 3064));
    // A quarter of it: one row each.
    expect(videoCrop(576, full: false), (top: 1, bottom: 1));
    expect(videoSize(2048, 576, full: false), (width: 512, height: 142));
    expect(videoSize(4096, 3072, full: false), (width: 1024, height: 766));
    // Heights stay even (H.264 4:2:0) for every height the camera records.
    for (var h = 64; h <= 3072; h += 64) {
      expect(videoSize(4096, h, full: true).height.isEven, isTrue);
      expect(videoSize(4096, h, full: false).height.isEven, isTrue);
    }
    // Nothing is cut from a picture too small to spare the rows.
    expect(videoSize(64, 8, full: true).height, 8);
  });

  test('frames per record follow from the size of codestream 0', () {
    expect(framesPerRecord(2048, 1024, 5 * 256 * 128), 1);
    expect(framesPerRecord(2048, 512, 3 * 5 * 256 * 64), 3);
    expect(framesPerRecord(2048, 256, 6 * 5 * 256 * 32), 6);
    expect(framesPerRecord(4096, 704, 4 * 5 * 512 * 88), 4);
    expect(framesPerRecord(2048, 1024, 0), 1); // nothing sensible: one
    expect(framesPerRecord(0, 0, 1000), 1);

    // From a frame header: size at 0x28, codestream 0 size at 0x80.
    final h = Uint8List(kHeaderSize)..setRange(0, 12, kWaveDelimiter.codeUnits);
    ByteData.sublistView(h)
      ..setUint16(0x28, 2048, Endian.little)
      ..setUint16(0x2A, 640, Endian.little)
      ..setUint32(0x80, 2 * 5 * 256 * 80, Endian.little);
    expect(framesPerRecordOf(h), 2);
    expect(framesPerRecordOf(Uint8List(kHeaderSize)), 1); // not a header
  });

  test('the index addresses frames inside records', () {
    final idx = _index(3);
    expect(idx.subFrames, 3);
    expect(idx.frameCount, 18); // 6 records
    FrameRef f(int g) => idx.frame(g)!;
    expect([f(0).path, f(0).offset, f(0).sub], ['a.kwv', 0, 0]);
    expect([f(5).path, f(5).offset, f(5).sub], ['a.kwv', 1000, 2]);
    expect([f(12).path, f(12).offset, f(12).sub], ['b.kwv', 0, 0]);
    expect([f(17).path, f(17).offset, f(17).sub], ['b.kwv', 1000, 2]);
    expect(idx.frame(18), isNull);
    expect(idx.frame(-1), isNull);
    // The camera numbers records.
    expect([for (final g in [0, 2, 3, 11, 12, 17]) idx.cameraFrameNumber(g)], [70, 70, 71, 73, 74, 75]);

    // The record after a frame's record: same for all its frames, across
    // chunks, none at the end.
    expect([idx.after(3)!.path, idx.after(3)!.offset, idx.after(5)!.offset], ['a.kwv', 2000, 2000]);
    expect([idx.after(11)!.path, idx.after(11)!.offset, idx.after(11)!.sub], ['b.kwv', 0, 0]);
    expect(idx.after(15), isNull);

    // Records of frames 4..13: a1, a2, a3, b0, then the record after (b1).
    final recs = idx.records(4, 13);
    expect([for (final r in recs) '${r.path[0]}${r.offset ~/ 1000}'], ['a1', 'a2', 'a3', 'b0', 'b1']);
    expect(recs.every((r) => r.sub == 0), isTrue);
    expect(idx.records(15, 99), hasLength(1)); // clamped, nothing after the last record
    expect(idx.records(18, 20), isEmpty);

    // Runs to copy: whole records, optionally with the record after.
    List<String> runs(int a, int b, {bool spill = false}) => [
          for (final r in idx.runs(a, b, spill: spill))
            '${r.path[0]}${r.offsets.first ~/ 1000}-${r.offsets.last ~/ 1000}'
        ];
    expect(runs(4, 13), ['a1-3', 'b0-0']);
    expect(runs(4, 13, spill: true), ['a1-3', 'b0-1']);
    expect(runs(4, 11, spill: true), ['a1-3', 'b0-0']); // the record after is in the next chunk
    expect(runs(4, 7, spill: true), ['a1-3']);
    expect(runs(0, 0), ['a0-0']);
    expect(runs(13, 99, spill: true), ['b0-1']);
    expect(runs(18, 30), isEmpty);

    // One frame per record: frames and records are the same thing.
    final one = _index(1);
    expect(one.frameCount, 6);
    expect([one.frame(5)!.path, one.frame(5)!.offset, one.frame(5)!.sub], ['b.kwv', 1000, 0]);
    expect(one.runs(1, 4).map((r) => r.offsets.length), [3, 1]);
  });

  test('marks saved in records are converted to frames, once', () {
    final dir = Directory.systemTemp.createTempSync('wavewiz_units');
    try {
      // As written by 0.1.5 and earlier: no unit, numbers count records.
      File('${dir.path}/wavewiz.json').writeAsStringSync(jsonEncode({
        'clips': {
          'legacy-clip': {
            'name': 'c1',
            'ranges': [
              [10, 20, 1],
              [30, 30, 0],
            ],
            'pendingIn': 5,
          },
        },
      }));
      AppStore.initAt(dir.path);
      var asked = 0;
      final m = ClipMarks.forClip('legacy-clip', 'c1', framesPerRecord: () {
        asked++;
        return 3;
      });
      // A range covers every frame of its records.
      expect([for (final r in m.ranges) (r.start, r.end, r.exported)], [(30, 62, true), (90, 92, false)]);
      expect(m.pendingIn, 15);
      expect(asked, 1);

      // Saved in frames from the first change on: not converted again.
      m.setPendingIn(16);
      AppStore.initAt(dir.path);
      final s = AppStore.loadMarks('legacy-clip', framesPerRecord: () => fail('converted twice'));
      expect([for (final r in s.ranges) (r.start, r.end, r.exported)], [(30, 62, true), (90, 92, false)]);
      expect(s.pendingIn, 16);

      // New marks never ask.
      final n = ClipMarks.forClip('new-clip', 'c2', framesPerRecord: () => fail('nothing to convert'));
      n.addRange(const FrameRange(7, 9));
      AppStore.initAt(dir.path);
      expect(AppStore.loadMarks('new-clip', framesPerRecord: () => fail('saved in frames')).ranges.single.end, 9);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  for (final path in [sample2k, sample4k]) {
    final have = Directory(path).existsSync();

    test('every frame of a record decodes at each size ($path)', () {
      final c = ClipInfo.findClips(path).single;
      final idx = _indexOf(c, maxRecords: 24);
      final n = idx.subFrames;
      expect(n, greaterThan(1));
      expect(c.subFrames, n);
      expect(idx.frameCount, 24 * n);
      final w = c.width, h = c.height;
      const rec = 20;

      // Preview of each frame of the record, and of the next record's first.
      final ll2 = [
        for (var g = rec * n; g <= (rec + 1) * n; g++)
          decodeLl2Frame(idx.frame(g)!, idx.after(g), w, h,
              matrix: c.colorMatrix, black: c.blackMap(w >> 3, h >> 3))
      ];
      // Full and half resolution: one pass over the record's streams.
      final cur = idx.frame(rec * n)!, next = idx.after(rec * n);
      final fs = readFrameStreams(cur, next, count: 16);
      final reader = RecordReader(fs, w, h);
      final full = [
        for (var k = 0; k < n; k++)
          mosaicToRgba(readMosaic(reader), w, h, matrix: c.colorMatrix, black: c.blackMap(w, h))
      ];
      final halfReader = RecordReader(readFrameStreams(cur, next), w, h);
      final half = [
        for (var k = 0; k < n; k++)
          ll1ToRgba(halfReader.ll1(), matrix: c.colorMatrix, black: c.blackMap(w >> 2, h >> 2))
      ];
      for (var k = 0; k < n; k++) {
        expect([full[k].width, full[k].height], [w, h]);
        expect([half[k].width, half[k].height], [w >> 2, h >> 2]);
        // Going straight to frame k gives the same picture.
        final direct = mosaicToRgba(decodeMosaic(fs, w, h, sub: k), w, h,
            matrix: c.colorMatrix, black: c.blackMap(w, h));
        expect(direct.rgba, full[k].rgba, reason: 'frame $k of the record, decoded directly');
        // Each frame is its own picture: shrunk, it is closer to its own
        // preview (same sensor noise) than to any other frame's, and a
        // misplaced detail stream would put it far from all of them.
        for (final big in [full[k], half[k]]) {
          final own = _diff(big, ll2[k]);
          expect(own, lessThan(2.0), reason: 'frame $k against its preview');
          for (var j = 0; j < ll2.length; j++) {
            if (j != k) expect(_diff(big, ll2[j]), greaterThan(own), reason: 'frame $k against preview $j');
          }
        }
      }
    }, skip: !have, timeout: const Timeout(Duration(minutes: 3)));
  }

  final have = Directory(sample2k).existsSync();

  test('offload copies whole records and the copy decodes the same', () async {
    final c = ClipInfo.findClips(sample2k).single;
    final idx = _indexOf(c, maxRecords: 12);
    final n = idx.subFrames; // 3
    // Frames 4..14 lie in records 1..4; the record after them comes along.
    const start = 4, end = 14;
    final plan = OffloadPlan([
      OffloadItem(name: 'part', kwiPath: c.kwiPath, chunkLimit: 1 << 30, runs: idx.runs(start, end, spill: true)),
    ]);
    expect(plan.items.single.frames, 5); // records
    final dest = Directory.systemTemp.createTempSync('wavewiz_sub_off');
    try {
      final job = OffloadJob.start(plan, dest.path, () {});
      while (!job.finished) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(job.error, isNull);
      final out = ClipInfo.findClips('${dest.path}/part').single;
      expect(out.subFrames, n);
      final oi = _indexOf(out);
      expect(oi.frameCount, 5 * n);
      expect(oi.cameraFrameNumber(0), idx.cameraFrameNumber(start));
      // The copy starts with its first record: frame 3 of the source.
      const shift = 3;
      for (var g = start; g <= end; g++) {
        expect(readLl2Stream(oi.frame(g - shift)!, oi.after(g - shift), c.width, c.height),
            readLl2Stream(idx.frame(g)!, idx.after(g), c.width, c.height), reason: 'frame $g');
      }
    } finally {
      dest.deleteSync(recursive: true);
    }
  }, skip: !have);

  test('video export takes frames out of records, from and to any frame', () async {
    final c = ClipInfo.findClips(sample2k).single;
    final idx = _indexOf(c, maxRecords: 12);
    final n = idx.subFrames; // 3
    // Frames 4..14: starts at the second frame of record 1, ends at the last of record 4.
    const start = 4, end = 14;
    final item = VideoItem(
      name: 'clip',
      width: c.width,
      height: c.height,
      refs: idx.records(start, end),
      subs: n,
      first: idx.frame(start)!.sub,
      count: end - start + 1,
      matrix: c.colorMatrix,
      black: c.blackMap(c.width >> 2, c.height >> 2),
    );
    expect(item.refs, hasLength(5)); // records 1..4 and the one after
    expect(item.records, 4);
    expect(item.first, 1);

    // The same frame decoded on its own, less the edge row at top and bottom
    // that the video leaves out.
    expect([item.videoWidth, item.videoHeight], [c.width ~/ 4, c.height ~/ 4 - 2]);
    Uint8List direct(int g) {
      final cur = idx.frame(g)!;
      final im = ll1ToRgba(decodeLl1(readFrameStreams(cur, idx.after(g)), c.width, c.height, sub: cur.sub),
          matrix: c.colorMatrix, black: item.black);
      return im.rgba.sublist(im.width * 4, (im.height - 1) * im.width * 4);
    }

    // Worker batches of one and of three records give frames 4..14 in order.
    final frames = [...decodeItemRecords(item, 0, 1), ...decodeItemRecords(item, 1, 3)];
    expect(frames, hasLength(11));
    for (var k = 0; k < frames.length; k++) {
      expect(frames[k], direct(start + k), reason: 'frame ${start + k}');
    }
    // Full resolution: rows 6 .. h-3 of the decoded frame.
    final fullItem = VideoItem(
        name: 'f', width: c.width, height: c.height, refs: idx.records(8, 8), subs: n,
        first: 2, count: 1, matrix: c.colorMatrix, black: c.blackMap(c.width, c.height), full: true);
    expect([fullItem.videoWidth, fullItem.videoHeight], [c.width, c.height - 8]);
    final whole = mosaicToRgba(
        decodeMosaic(readFrameStreams(idx.frame(8)!, idx.after(8), count: 16), c.width, c.height, sub: 2),
        c.width, c.height, matrix: c.colorMatrix, black: fullItem.black);
    expect(decodeItemRecords(fullItem, 0, 1).single,
        whole.rgba.sublist(6 * c.width * 4, (c.height - 2) * c.width * 4));

    // A range inside one record.
    final inside = VideoItem(
        name: 'x', width: c.width, height: c.height, refs: idx.records(7, 7), subs: n,
        first: 1, count: 1, matrix: c.colorMatrix, black: item.black);
    expect(decodeItemRecords(inside, 0, 1).single, direct(7));

    final ff = findFfmpeg();
    if (ff == null) return;
    final dest = Directory.systemTemp.createTempSync('wavewiz_sub');
    try {
      final job = VideoJob.start(VideoPlan([item], 24), dest.path, ff, () {});
      while (!job.finished) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(job.error, isNull);
      expect(job.doneFrames, 11);
      final probe = await Process.run(
          ff.replaceFirst(RegExp(r'ffmpeg(\.exe)?$'), 'ffprobe'),
          ['-v', 'error', '-select_streams', 'v:0', '-count_frames',
           '-show_entries', 'stream=width,height,nb_read_frames', '-of', 'csv=p=0', '${dest.path}/clip.mp4']);
      expect((probe.stdout as String).trim(), '512,126,11');
    } finally {
      dest.deleteSync(recursive: true);
    }
  }, skip: !have, timeout: const Timeout(Duration(minutes: 2)));
}
