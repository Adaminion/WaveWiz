// 2026-11-28
// LL2 (1/8-scale) preview decoding. LL2 is raw packed 10-bit data, LSB-first,
// 4 colour fields per pixel. See docs/HANDOFF.md and the pixel mapping in
// WAVE-Vivado hdmi_dark_frame.c (bitOffsetInLL2).
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'dark_frame.dart';
import 'kwv_index.dart';

class Ll2Image {
  Ll2Image(this.rgba, this.width, this.height, this.black);
  final Uint8List rgba;
  final int width;
  final int height;

  /// Black level that was subtracted (doubled 10-bit units, 0..2046).
  final BlackMap black;
}

/// Pixel offset (in 10-bit units) within an LL2 row for pixel [x], colour [c].
int ll2PixelOffset(int x, int c, int wLL2) {
  final xs = (x + wLL2 - 1) % wLL2; // circular wrap of 1px
  if (wLL2 == 512) {
    // 4K mapping
    return (xs & 3) | (((xs >> 7) & 3) << 2) | (c << 4) | (((xs >> 2) & 0x1F) << 6);
  }
  // 2K mapping
  return (xs & 3) | (((xs >> 6) & 3) << 2) | (c << 4) | (((xs >> 2) & 0xF) << 6);
}

/// Pixels of margin before the first LL2 row in a frame's stream.
int ll2PxDiscard(int wLL2) => wLL2 == 512 ? 6336 : 3328;

/// Bits one frame takes in codestream 0 (raw 10-bit, four colour fields).
int ll2FrameBits(int w, int h) => 40 * (w >> 3) * (h >> 3);

/// Bit position, within its record's codestream 0 slice, where the data of
/// frame [f] starts (the margin of [ll2PxDiscard] comes first). The frames of
/// a record follow each other without a gap.
int ll2StartBit(FrameRef f, int w, int h) =>
    f.fifo0 + f.flag0 * 64 + f.sub * ll2FrameBits(w, h);

/// Bytes of codestream 0 needed to decode the LL2 of a frame whose data
/// starts [startBit] bits into them.
int ll2BytesNeeded(int w, int h, int startBit) {
  final bits = startBit + 10 * ll2PxDiscard(w >> 3) + ll2FrameBits(w, h);
  return (bits + 7) ~/ 8 + 4;
}

/// Decodes LL2 from [buf], stream bytes in which the frame's data starts at
/// bit [startBit] (what [readLl2Stream] returns: `ll2StartBit(f) & 7`).
/// [matrix] is the clip's colour matrix; [black] see [rgbaFromDoubled].
Ll2Image decodeLl2(Uint8List buf, int w, int h, int startBit,
    {required List<double> matrix, BlackMap? black}) {
  final wl = w >> 3, hl = h >> 3;
  final n = wl * hl;
  final start = startBit + 10 * ll2PxDiscard(wl);
  final bitsPerRow = 10 * 4 * wl;
  final padded = Uint8List(buf.length + 4)..setRange(0, buf.length, buf);
  // Doubled domain: r*2, g1+g2, b*2 -> 0..2046.
  final px = Uint16List(n * 3);
  final xo = List.generate(4, (c) => Int32List.fromList(
      [for (var x = 0; x < wl; x++) ll2PixelOffset(x, c, wl) * 10]));
  int rd(int bit) {
    final i = bit >> 3;
    if (i + 2 >= padded.length) return 0;
    final v = padded[i] | (padded[i + 1] << 8) | (padded[i + 2] << 16);
    return (v >> (bit & 7)) & 0x3FF;
  }

  for (var y = 0; y < hl; y++) {
    final rowBit = start + y * bitsPerRow;
    for (var x = 0; x < wl; x++) {
      final r = rd(rowBit + xo[0][x]) * 2;
      final g = rd(rowBit + xo[1][x]) + rd(rowBit + xo[2][x]);
      final b = rd(rowBit + xo[3][x]) * 2;
      final o = (y * wl + x) * 3;
      px[o] = r;
      px[o + 1] = g;
      px[o + 2] = b;
    }
  }
  return rgbaFromDoubled(px, wl, hl, matrix: matrix, black: black);
}

/// Exposure applied before the display curve (matched against Wave Player).
const double kLookExposure = 0.85;

/// The look, matched against Wave Player's "Wave COLOR 1" export of the same
/// frames (full resolution, pixel by pixel; see docs/HANDOFF.md):
/// - black is not 0 but a soft floor of [kBlackFloor], fading out by
///   [kFloorEnd] (exposed linear);
/// - above [kShoulderStart] of the output range the curve rolls off instead
///   of clipping, so bright colours keep their gradation;
/// - where the sensor's green is close to clipping the pixel goes to white
///   ([kWhiteStart]..[kWhiteEnd], doubled raw units): the true colour of a
///   blown highlight is unknown, and without this it comes out pink (the
///   matrix leaves green short of full scale).
const double kBlackFloor = 11; // of 255
const double kFloorEnd = 0.051;
const double kShoulderStart = 0.75;
const double kWhiteStart = 1700;
const double kWhiteEnd = 2020;

/// Exposed linear value at the last entry of [_displayCurve].
const double kCurveTop = 2.5;

/// Display curve: the camera's own HDMI preview curve (G18M3, hdmi_lut1d.c:
/// gamma 1.8 with a short linear toe) with the floor and shoulder above.
/// Index = exposed linear 0..[kCurveTop] in 8192 steps; values 0..255.
final Float32List _displayCurve = () {
  final t = Float32List(8192);
  for (var i = 0; i < t.length; i++) {
    final x = kCurveTop * i / (t.length - 1);
    var y = x < 0.025746 ? 3.0 * x : 1.061793 * math.pow(x, 1 / 1.8) - 0.061793;
    if (y > kShoulderStart) {
      const room = 1 - kShoulderStart;
      y = kShoulderStart + room * (1 - math.exp(-(y - kShoulderStart) / room));
    }
    final s = x >= kFloorEnd ? 1.0 : x / kFloorEnd;
    t[i] = (y * 255 + kBlackFloor * (1 - s) * (1 - s)).clamp(0.0, 255.0).toDouble();
  }
  return t;
}();

/// Full scale of the doubled domain: the camera normalises a 10-bit sample
/// by 1024 (hdmi_lut1d.c).
const double kFullScale = 2048;

/// A flat black level guessed from the picture itself (the 0.1% level of each
/// colour). Only for clips without dark frames: it sits below true black and
/// cannot follow the sensor's column pattern.
List<double> estimateBlack(Uint16List px, int n) {
  final bl = List<double>.filled(3, 0);
  final target = (n * 0.001).ceil();
  for (var c = 0; c < 3; c++) {
    final hist = Uint32List(2047);
    for (var i = 0; i < n; i++) {
      hist[px[i * 3 + c]]++;
    }
    var acc = 0, p = 0;
    for (; p < 2046; p++) {
      acc += hist[p];
      if (acc >= target) break;
    }
    bl[c] = p.toDouble();
  }
  return bl;
}

/// Colour preview from [px] (r*2, g1+g2, b*2 per pixel, 0..2046): subtract the
/// black level, apply the clip's 3x3 colour matrix (from the .kwi header, as
/// the camera does), then the display curve. [black] is the clip's dark-frame
/// map for this picture size (`ClipInfo.blackMap`); when null (or of another
/// size) a flat level is estimated from the picture, see [estimateBlack].
Ll2Image rgbaFromDoubled(Uint16List px, int wl, int hl,
    {required List<double> matrix, BlackMap? black}) {
  final n = wl * hl;
  var bm = black;
  if (bm == null || bm.width != wl || bm.height != hl) {
    bm = BlackMap.flat(estimateBlack(px, n), wl, hl);
  }
  // Fold normalisation and exposure into the matrix.
  const s = kLookExposure / kFullScale;
  final m = [for (var i = 0; i < 9; i++) matrix[i] * s];
  final rgba = Uint8List(n * 4);
  const top = 8191;
  const toIndex = top / kCurveTop;
  final curve = _displayCurve;
  final cr = bm.cols[0], cg = bm.cols[1], cb = bm.cols[2];
  var i = 0;
  for (var y = 0; y < hl; y++) {
    final rr = bm.rows[0][y], rg = bm.rows[1][y], rb = bm.rows[2][y];
    for (var x = 0; x < wl; x++, i++) {
      final rawG = px[i * 3 + 1];
      var r = px[i * 3] - rr - cr[x], g = rawG - rg - cg[x], b = px[i * 3 + 2] - rb - cb[x];
      if (r < 0) r = 0;
      if (g < 0) g = 0;
      if (b < 0) b = 0;
      final ri = (m[0] * r + m[1] * g + m[2] * b) * toIndex;
      final gi = (m[3] * r + m[4] * g + m[5] * b) * toIndex;
      final bi = (m[6] * r + m[7] * g + m[8] * b) * toIndex;
      var ro = curve[ri < 0 ? 0 : (ri > top ? top : ri.toInt())];
      var go = curve[gi < 0 ? 0 : (gi > top ? top : gi.toInt())];
      var bo = curve[bi < 0 ? 0 : (bi > top ? top : bi.toInt())];
      if (rawG > kWhiteStart) {
        // Green close to clipping: towards white (smoothstep).
        var t = (rawG - kWhiteStart) / (kWhiteEnd - kWhiteStart);
        if (t > 1) t = 1;
        t = t * t * (3 - 2 * t);
        ro += t * (255 - ro);
        go += t * (255 - go);
        bo += t * (255 - bo);
      }
      rgba[i * 4] = (ro + 0.5).toInt();
      rgba[i * 4 + 1] = (go + 0.5).toInt();
      rgba[i * 4 + 2] = (bo + 0.5).toInt();
      rgba[i * 4 + 3] = 255;
    }
  }
  return Ll2Image(rgba, wl, hl, bm);
}

/// Reads the codestream 0 bytes of frame [cur], from the byte its data starts
/// in. [next] is the record after [cur]'s: the stream is one continuous
/// bitstream across records, and the end of a record's last frame sits in the
/// next record's slice.
Uint8List readLl2Stream(FrameRef cur, FrameRef? next, int w, int h) {
  final startBit = ll2StartBit(cur, w, h);
  final skip = startBit >> 3; // bytes of the slice before this frame
  final need = ll2BytesNeeded(w, h, startBit & 7);
  final out = Uint8List(need);
  var got = 0;
  void readFrom(FrameRef f, int from, int count) {
    if (count <= 0) return;
    final raf = File(f.path).openSync();
    try {
      raf.setPositionSync(f.cs0Start + from);
      final b = raf.readSync(count);
      out.setRange(got, got + b.length, b);
      got += b.length;
    } finally {
      raf.closeSync();
    }
  }

  readFrom(cur, skip, math.min(need, cur.size0 - skip));
  if (got < need && next != null) {
    // Past the end of this record's slice (skip > size0 cannot happen with a
    // sound header; then the next slice is entered that much further in).
    final from = skip > cur.size0 ? skip - cur.size0 : 0;
    readFrom(next, from, math.min(need - got, next.size0 - from));
  }
  return out; // any unread tail stays zero (last frame of a clip)
}

/// Reads and decodes the LL2 preview of frame [cur]; [next] as in
/// [readLl2Stream].
Ll2Image decodeLl2Frame(FrameRef cur, FrameRef? next, int w, int h,
    {required List<double> matrix, BlackMap? black}) {
  return decodeLl2(readLl2Stream(cur, next, w, h), w, h, ll2StartBit(cur, w, h) & 7,
      matrix: matrix, black: black);
}

/// Decodes one frame's LL2 preview off the UI isolate.
Future<Ll2Image> decodeFrameLl2(FrameRef cur, FrameRef? next, int w, int h,
    {required List<double> matrix, BlackMap? black}) {
  return Isolate.run(
      () => decodeLl2Frame(cur, next, w, h, matrix: matrix, black: black));
}

/// Thumbnail for a clip: a frame near the start of the first chunk. The black
/// level comes from the dark frames in [kwiPath] (read in the worker).
Future<Ll2Image> decodeThumbnail(String firstChunk, int w, int h, List<double> matrix,
    {String? kwiPath}) {
  return Isolate.run(() {
    final idx = scanChunk(firstChunk, maxFrames: 12);
    if (idx.length == 0) throw const FormatException('no frames');
    // A record that has a successor where possible: the end of a record's
    // data sits in the next record's slice, so the very last one of a short
    // clip would decode with its bottom rows missing.
    final k = math.max(0, math.min(8, idx.length - 2));
    FrameRef ref(int i) => FrameRef(firstChunk, idx.offsets[i], idx.size0[i],
        idx.fifo0[i], idx.flag0[i]);
    final black = kwiPath == null ? null : loadBlackMap(kwiPath, firstChunk, w, h, w >> 3, h >> 3);
    return decodeLl2Frame(ref(k), k + 1 < idx.length ? ref(k + 1) : null, w, h,
        matrix: matrix, black: black);
  });
}
