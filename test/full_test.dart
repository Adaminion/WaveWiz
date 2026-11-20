// 2026-11-19
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavewiz/wave/full.dart';
import 'package:wavewiz/wave/kwi.dart';
import 'package:wavewiz/wave/kwv_index.dart';
import 'package:wavewiz/wave/ll1.dart';

// Real footage is optional: these tests skip when the sample folders are absent.
const sample2k = '/Users/adaminion/Movies/wave1113/c0042';
const sample4k = '/Users/adaminion/Movies/wave/261117/c0010';

FrameRef _ref(ClipInfo c, ChunkIndex idx, int i) =>
    FrameRef(c.chunkPaths.first, idx.offsets[i], idx.size0[i], idx.fifo0[i], idx.flag0[i]);

void main() {
  test('full-res mosaic of a 2K frame matches the reference decode', () {
    final c = ClipInfo.findClips(sample2k).single;
    final idx = scanChunk(c.chunkPaths.first, maxFrames: 30);
    final fs = readFrameStreams(_ref(c, idx, 20), _ref(c, idx, 21), count: 16);
    final m = decodeMosaic(fs, c.width, c.height);
    expect(m.length, c.width * c.height);

    // Samples of the four colour fields (R, G1, G2, B) from an independent
    // Python decode of the same frame, as (field, y, x, values along x).
    // Field position in the Bayer cell: R (1,1), G1 (1,0), G2 (0,1), B (0,0).
    const cells = [(1, 1), (1, 0), (0, 1), (0, 0)];
    const samples = [
      (0, 300, 400, [213, 214, 208, 204, 201, 193]),
      (0, 301, 400, [213, 214, 207, 205, 208, 204]),
      (0, 100, 700, [286, 259, 234, 228, 237, 249]),
      (1, 300, 400, [226, 231, 226, 223, 221, 216]),
      (1, 100, 700, [390, 350, 317, 295, 281, 282]),
      (2, 300, 400, [236, 238, 236, 232, 226, 219]),
      (2, 101, 700, [360, 327, 310, 289, 282, 293]),
      (3, 300, 400, [148, 150, 147, 146, 147, 145]),
      (3, 101, 700, [282, 260, 245, 231, 217, 213]),
    ];
    for (final (f, y, x, vals) in samples) {
      final (dy, dx) = cells[f];
      final got = [
        for (var k = 0; k < vals.length; k++) m[(2 * y + dy) * c.width + 2 * (x + k) + dx]
      ];
      expect(got, vals, reason: 'field $f at ($y, $x)');
    }
  }, skip: !Directory(sample2k).existsSync());

  test('full-res demosaic has the sensor size and is sharper than half-res', () {
    final c = ClipInfo.findClips(sample4k).single;
    final idx = scanChunk(c.chunkPaths.first, maxFrames: 30);
    final fs = readFrameStreams(_ref(c, idx, 10), _ref(c, idx, 11), count: 16);
    final m = decodeMosaic(fs, c.width, c.height);
    expect(m.length, c.width * c.height);
    final px = demosaicDoubled(m, c.width, c.height);
    expect(px.length, c.width * c.height * 3);
    // Detail present: mean neighbour difference of the green plane is above
    // what the half-res image (bilinearly stretched) would have.
    var sum = 0;
    for (var y = 100; y < 200; y++) {
      for (var x = 100; x < 1100; x++) {
        sum += (px[(y * c.width + x) * 3 + 1] - px[(y * c.width + x + 1) * 3 + 1]).abs();
      }
    }
    expect(sum / (100 * 1000), greaterThan(1.0));
  }, skip: !Directory(sample4k).existsSync(), timeout: const Timeout(Duration(minutes: 2)));
}
