// 2026-11-28
// Full-resolution decoding. Stage 1 adds one more inverse 2/6 wavelet step on
// top of LL1: codestreams cs4..cs15 hold LH1, HL1 and HH1 for each of the four
// colour fields (variable-length coded like the stage-2 details). The result
// is the sensor's raw Bayer mosaic, which is then demosaiced to w x h.
// Format source: WAVE-Vivado (MIT, Shane W. Colton): Encoder_v1_0.v (stream
// order), compressor.v, encoder_4x16.v, dwt26_v1.v / dwt26_h1.v. The pixel
// order within a stream and the start margin were worked out on real 2K and
// 4K footage (every clip size seen: 2048x256..1536, 4096x1920..3072).
import 'dart:isolate';
import 'dart:typed_data';

import 'dark_frame.dart';
import 'kwv_index.dart';
import 'll1.dart';
import 'll2.dart';

/// Position within a row of a stage-1 stream -> column, for rows of [w1]
/// values (w / 4): bits 1:0 stay, the next three bits are the top three
/// column bits, the rest the middle bits.
int _stage1X(int i, int w1) {
  final top = w1 == 512 ? 6 : 7;
  final mid = w1 == 512 ? 15 : 31;
  return (i & 3) | (((i >> 2) & 7) << top) | (((i >> 5) & mid) << 2);
}

/// Codestream of LH1 per colour field (R, G1, G2, B). HL1 is +4, HH1 is +8.
const List<int> _lh1Stream = [5, 4, 7, 6];

/// Position of each colour field (R, G1, G2, B) in the 2x2 Bayer cell as
/// (row, column). Chosen by minimising colour fringes on real footage.
const List<(int, int)> _cell = [(1, 1), (1, 0), (0, 1), (0, 0)];

/// Decodes the raw Bayer mosaic (w x h, row-major, about 0..1023) of the
/// next frame of [r] (a record read with `count: 16`) and moves every stream
/// on to the frame after it.
Int16List readMosaic(RecordReader r) {
  final fs = r.fs;
  final w = r.w, h = r.h;
  final ll1 = r.ll1();
  final w1 = w >> 2, h1 = h >> 2;
  final invOff = Int32List(w1);
  for (var i = 0; i < w1; i++) {
    invOff[i] = _stage1X(i, w1); // colour 0: one colour per stream
  }
  Int16List band(int cs, int q) {
    final out = Int16List(w1 * h1);
    r.bit[cs] = decodeVlc(fs.streams[cs], r.bit[cs], out, w1, h1, q, invOff, nc: 1);
    return out;
  }

  final mosaic = Int16List(w * h);
  for (var f = 0; f < 4; f++) {
    final s = _lh1Stream[f];
    final field = inverseStage(
      ll1.fields[f],
      band(s, fs.qHL1LH1),
      band(s + 4, fs.qHL1LH1),
      band(s + 8, fs.qHH1),
      w1,
      h1,
    );
    final (dy, dx) = _cell[f];
    final fw = w >> 1, fh = h >> 1;
    for (var y = 0; y < fh; y++) {
      final src = y * fw;
      final dst = (2 * y + dy) * w + dx;
      for (var x = 0; x < fw; x++) {
        mosaic[dst + 2 * x] = field[src + x];
      }
    }
  }
  return mosaic;
}

/// Decodes the raw Bayer mosaic of frame [sub] of the record in [fs] (all 16
/// codestreams, read with `count: 16`).
Int16List decodeMosaic(FrameStreams fs, int w, int h, {int sub = 0}) =>
    readMosaic(RecordReader(fs, w, h)..skip(sub));

/// Bilinear demosaic of [m] (the layout of [_cell]) into r*2, g*2, b*2 per
/// pixel (0..2046), the input of [rgbaFromDoubled].
Uint16List demosaicDoubled(Int16List m, int w, int h) {
  final out = Uint16List(w * h * 3);
  int cl(int v) => v < 0 ? 0 : (v > 2046 ? 2046 : v);
  // Which site type holds which colour follows from _cell: find the red and
  // blue sites (the other two are green).
  final (ry, rx) = _cell[0];
  final (by, bx) = _cell[3];
  for (var y = 0; y < h; y++) {
    // Mirrored neighbours keep the Bayer parity.
    final ym = (y > 0 ? y - 1 : 1) * w;
    final yp = (y < h - 1 ? y + 1 : h - 2) * w;
    final yc = y * w;
    for (var x = 0; x < w; x++) {
      final xm = x > 0 ? x - 1 : 1;
      final xp = x < w - 1 ? x + 1 : w - 2;
      final c = m[yc + x];
      final up = m[ym + x], dn = m[yp + x], lf = m[yc + xm], rt = m[yc + xp];
      final cross = (up + dn + lf + rt) >> 1; // 2x the average of 4
      final diag = (m[ym + xm] + m[ym + xp] + m[yp + xm] + m[yp + xp]) >> 1;
      final horiz = lf + rt; // 2x the average of 2
      final vert = up + dn;
      int r, g, b;
      final py = y & 1, px = x & 1;
      if (py == ry && px == rx) {
        r = 2 * c;
        g = cross;
        b = diag;
      } else if (py == by && px == bx) {
        b = 2 * c;
        g = cross;
        r = diag;
      } else {
        g = 2 * c;
        // Green site: the red (or blue) neighbours lie along one axis.
        if (py == ry) {
          r = horiz;
          b = vert;
        } else {
          r = vert;
          b = horiz;
        }
      }
      final o = (yc + x) * 3;
      out[o] = cl(r);
      out[o + 1] = cl(g);
      out[o + 2] = cl(b);
    }
  }
  return out;
}

/// Colour image from a decoded mosaic, see [rgbaFromDoubled].
Ll2Image mosaicToRgba(Int16List mosaic, int w, int h,
    {required List<double> matrix, BlackMap? black}) {
  return rgbaFromDoubled(demosaicDoubled(mosaic, w, h), w, h,
      matrix: matrix, black: black);
}

/// Decodes frame [cur] at full resolution (w x h RGBA) off the UI isolate;
/// [next] is the record after [cur]'s.
Future<Ll2Image> decodeFrameFull(FrameRef cur, FrameRef? next, int w, int h,
    {required List<double> matrix, BlackMap? black}) {
  return Isolate.run(() {
    final fs = readFrameStreams(cur, next, count: 16);
    return mosaicToRgba(decodeMosaic(fs, w, h, sub: cur.sub), w, h, matrix: matrix, black: black);
  });
}
