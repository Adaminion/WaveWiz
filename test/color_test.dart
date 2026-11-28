// 2026-11-27
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavewiz/wave/dark_frame.dart';
import 'package:wavewiz/wave/kwi.dart';
import 'package:wavewiz/wave/kwv_index.dart';
import 'package:wavewiz/wave/ll2.dart';

// Real footage is optional: the test that needs it skips when it is absent.
const sample = '/Users/adaminion/Movies/wave1113/c0042';

/// A .kwi with two dark frames: every row entry is [row], column entries are
/// [col] (given the column number), temperatures [coldT] and [warmT]; the
/// warm table is the cold one plus [warmAdd].
Uint8List _kwi({int row = 5, int Function(int)? col, int coldT = 30, int warmT = 50, int warmAdd = 10}) {
  final b = Uint8List(kDarkFrameOffset + 2 * kDarkFrameSize);
  final d = ByteData.sublistView(b);
  for (var t = 0; t < 2; t++) {
    final base = kDarkFrameOffset + t * kDarkFrameSize;
    final add = t * warmAdd;
    for (var i = 0; i < kDarkRows * 4; i++) {
      d.setInt16(base + 2 * i, row + add, Endian.little);
    }
    for (var i = 0; i < kDarkCols * 4; i++) {
      d.setInt16(base + kDarkRows * 8 + 2 * i, (col?.call(i ~/ 4) ?? 0) + add, Endian.little);
    }
    d.setInt8(base + kDarkRows * 8 + kDarkCols * 8 + 4, t == 0 ? coldT : warmT);
  }
  return b;
}

const _identity = <double>[1, 0, 0, 0, 1, 0, 0, 0, 1];

void main() {
  test('dark frames give a black level per row and column', () {
    final pair = DarkPair.parse(_kwi(col: (c) => c))!;
    expect([pair.cold.temp, pair.warm.temp], [30, 50]);

    // 2K clip, 1/8 preview: one picture column covers 16 table columns.
    final m = pair.blackMap(2048, 1024, 256, 128, 30);
    expect([m.width, m.height], [256, 128]);
    for (var c = 0; c < 3; c++) {
      // Two fields per output colour, each row 5, plus the pedestal twice.
      expect(m.rows[c][0], 2 * 5 + 2 * kBlackPedestal);
      expect(m.rows[c][127], 2 * 5 + 2 * kBlackPedestal);
      expect(m.cols[c][0], 2 * 7.5); // mean of columns 0..15, twice
      expect(m.cols[c][10], 2 * (160 + 7.5));
    }

    // Full resolution of a 4K clip: one table column per picture column.
    final full = pair.blackMap(4096, 3072, 4096, 3072, 30);
    expect(full.cols[0][1000], 2 * 1000);

    // Halfway between the two temperatures: halfway between the tables.
    final warm = pair.blackMap(2048, 1024, 256, 128, 40);
    expect(warm.rows[1][0], 2 * (5 + 5) + 2 * kBlackPedestal);
    expect(warm.cols[1][0], 2 * (7.5 + 5));
  });

  test('a clip without dark frames has no black map', () {
    expect(DarkPair.parse(Uint8List(512)), isNull); // header only
    expect(DarkPair.parse(Uint8List(kDarkFrameOffset + 2 * kDarkFrameSize)), isNull); // all zero
  });

  test('look: black sits on the floor, clipped highlights are white, not pink', () {
    // One row: black, below black (noise), mid grey, sensor fully clipped.
    final black = BlackMap.flat(const [220, 220, 220], 4, 1);
    final px = Uint16List.fromList([
      220, 220, 220, //
      200, 210, 190, //
      220 + 400, 220 + 400, 220 + 400, //
      2046, 2046, 2046, //
    ]);
    final im = rgbaFromDoubled(px, 4, 1, matrix: _identity, black: black);
    List<int> at(int i) => im.rgba.sublist(i * 4, i * 4 + 3);
    expect(at(0), [11, 11, 11]);
    expect(at(1), [11, 11, 11]);
    final grey = at(2);
    expect(grey[0], inInclusiveRange(80, 90)); // G18M3 of 0.85 * 400 / 2048
    expect(grey, [grey[0], grey[0], grey[0]]);
    expect(at(3), [255, 255, 255]);

    // With the camera's matrix green stays short of full scale: the clipped
    // pixel must still come out white.
    final cam = rgbaFromDoubled(px, 4, 1, matrix: ClipInfo.defaultMatrix, black: black);
    expect(cam.rgba.sublist(12, 15), [255, 255, 255]);
    expect(cam.rgba.sublist(0, 3), [11, 11, 11]);
  });

  test('no dark frames: the black level is estimated from the picture', () {
    final px = Uint16List(64 * 64 * 3);
    for (var i = 0; i < px.length; i++) {
      px[i] = 150 + (i ~/ 3) % 600;
    }
    final im = rgbaFromDoubled(px, 64, 64, matrix: _identity);
    expect([im.black.width, im.black.height], [64, 64]);
    expect(im.black.rows[0][0], closeTo(150, 2));
    expect(im.black.cols[0][0], 0);
  });

  final have = Directory(sample).existsSync();

  test('real clip: dark frames flatten black to the pedestal', () {
    final c = ClipInfo.findClips(sample).single;
    final map = c.blackMap(c.width >> 3, c.height >> 3)!;
    expect(identical(c.blackMap(c.width >> 3, c.height >> 3), map), isTrue); // kept
    final idx = scanChunk(c.chunkPaths.first, maxFrames: 8);
    FrameRef ref(int i) => FrameRef(c.chunkPaths.first, idx.offsets[i], idx.size0[i], idx.fifo0[i], idx.flag0[i]);
    final buf = readLl2Stream(ref(5), ref(6), c.width, c.height);
    final im = decodeLl2(buf, c.width, c.height, idx.fifo0[5], idx.flag0[5], matrix: c.colorMatrix, black: map);
    expect(identical(im.black, map), isTrue);
    // Black is the pedestal plus a few counts of row and column pattern
    // (doubled units), well above what the 0.1% estimate used to find.
    for (var ch = 0; ch < 3; ch++) {
      final level = map.rows[ch][map.height ~/ 2] + map.cols[ch][map.width ~/ 2];
      expect(level, inInclusiveRange(2 * kBlackPedestal, 2 * kBlackPedestal + 200));
    }
    // Nothing in the picture is darker than the floor.
    for (var i = 0; i < im.rgba.length; i += 4) {
      expect(im.rgba[i], greaterThanOrEqualTo(11));
    }
  }, skip: !have);
}
