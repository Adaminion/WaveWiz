// 2026-11-28
// Half-res (LL1) decoding: LL2 (raw) + LH2/HL2/HH2 (variable-length coded,
// quantised) -> inverse 2/6 wavelet (vertical, then horizontal) -> LL1 colour
// fields. LL1 is w/4 x h/4 per colour field (512x256 for a 2048x1024 clip).
// Format source: WAVE-Vivado (MIT, Shane W. Colton): decoder_4x16.v,
// dequantizer_4x16.v, idwt26_v2.v, idwt26_h2.v, HDMI_v1_0.v.
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'dark_frame.dart';
import 'kwi.dart';
import 'kwv_index.dart';
import 'll2.dart';

/// Raw bytes of codestreams 0..3 (or 0..15) for one record, plus where its
/// data starts. A record holds one frame or several, back to back in every
/// stream (see framesPerRecord); [RecordReader] takes them out in order.
class FrameStreams {
  FrameStreams(this.streams, this.startBit, this.qHL2LH2, this.qHH2,
      this.qHL1LH1, this.qHH1);
  final List<Uint8List> streams; // cs0..cs3 (or cs0..cs15): this record's slice ++ next record's slice
  final List<int> startBit; // bit offset of this record's data in each stream
  final int qHL2LH2; // quantiser multiplier for HL2 and LH2
  final int qHH2; // quantiser multiplier for HH2
  final int qHL1LH1; // quantiser multiplier for HL1 and LH1 (stage 1)
  final int qHH1; // quantiser multiplier for HH1
}

class _Header {
  _Header(this.sizes, this.fifo, this.flags, this.q1, this.q2);
  final List<int> sizes;
  final List<int> fifo;
  final int flags;
  final int q1;
  final int q2;
}

_Header _readHeader(RandomAccessFile raf, int offset) {
  raf.setPositionSync(offset);
  final b = raf.readSync(kHeaderSize);
  final d = ByteData.sublistView(b);
  return _Header(
    [for (var i = 0; i < 16; i++) d.getUint32(0x80 + 4 * i, Endian.little)],
    [for (var i = 0; i < 16; i++) d.getUint16(0xC0 + 2 * i, Endian.little)],
    d.getUint32(0x24, Endian.little),
    d.getUint32(0x30, Endian.little),
    d.getUint32(0x34, Endian.little),
  );
}

/// Reads the first [count] codestreams (4 = LL2 and stage-2 details, 16 = all,
/// needed for full resolution) of [cur]'s record, each continued by the same
/// stream of [next], the record after it (the streams are continuous across
/// records).
FrameStreams readFrameStreams(FrameRef cur, FrameRef? next, {int count = 4}) {
  final raf = File(cur.path).openSync();
  RandomAccessFile? raf2;
  try {
    final h = _readHeader(raf, cur.offset);
    _Header? hn;
    if (next != null) {
      raf2 = next.path == cur.path ? raf : File(next.path).openSync();
      hn = _readHeader(raf2, next.offset);
    }
    final out = <Uint8List>[];
    var pos = cur.offset + kHeaderSize;
    var posN = next == null ? 0 : next.offset + kHeaderSize;
    for (var i = 0; i < count; i++) {
      final n1 = h.sizes[i];
      final n2 = hn?.sizes[i] ?? 0;
      final buf = Uint8List(n1 + n2 + 16); // zero padding past the end
      raf.setPositionSync(pos);
      buf.setRange(0, n1, raf.readSync(n1));
      if (n2 > 0) {
        raf2!.setPositionSync(posN);
        buf.setRange(n1, n1 + n2, raf2.readSync(n2));
      }
      out.add(buf);
      pos += n1;
      posN += n2;
    }
    return FrameStreams(
      out,
      [for (var i = 0; i < count; i++) h.fifo[i] + ((h.flags >> (16 + i)) & 1) * 64],
      h.q2 & 0xFFFF,
      h.q2 >>> 16,
      h.q1 & 0xFFFF,
      h.q1 >>> 16,
    );
  } finally {
    raf.closeSync();
    if (raf2 != null && !identical(raf2, raf)) raf2.closeSync();
  }
}

/// Decoded LL1: four colour fields (R, G1, G2, B) of [width] x [height],
/// 10-bit-normalised samples (about 0..1023).
class Ll1Fields {
  Ll1Fields(this.fields, this.width, this.height);
  final List<Int16List> fields;
  final int width;
  final int height;
}

/// Bits taken by one group of four values in a variable-length stream, by
/// the low byte at its start: the trailing ones of that byte select the
/// width of the four values (decoder_4x16.v). A single 0 bit is four zeros.
final Uint8List _vlcBits = () {
  final t = Uint8List(256);
  for (var low = 0; low < 256; low++) {
    final (n, plen) = _vlcCode(low);
    t[low] = n == 0 ? 1 : plen + 4 * n;
  }
  return t;
}();

/// Width of the values and length of the prefix for a group starting with
/// byte [low].
(int, int) _vlcCode(int low) {
  if (low & 1 == 0) return (0, 1);
  if (low & 2 == 0) return (2, 2);
  if (low & 4 == 0) return (3, 3);
  if (low & 8 == 0) return (4, 4);
  if (low & 16 == 0) return (5, 5);
  if (low & 32 == 0) return (6, 6);
  if (low & 64 == 0) return (8, 8);
  if (low & 128 == 0) return (10, 8);
  return (14, 8);
}

/// Passes over [values] values (a multiple of 4) of a variable-length stream
/// from bit [bit] without decoding them. Returns the bit position after them
/// (earlier if the data runs out).
int skipVlc(Uint8List buf, int bit, int values) {
  final limit = buf.length - 8;
  final bits = _vlcBits;
  for (var p = 0; p < values; p += 4) {
    final i = bit >> 3;
    if (i >= limit) break;
    bit += bits[((buf[i] | (buf[i + 1] << 8)) >> (bit & 7)) & 0xFF];
  }
  return bit;
}

/// Decodes one frame of a variable-length stream (decoder_4x16.v +
/// dequantizer_4x16.v) from bit [bit] into [out]: [hl] rows x [nc] colours x
/// [wl] values (stage 2 interleaves the four colours in one stream, stage 1
/// has one colour per stream). [invOff] maps the position within a row of the
/// stream to `(colour << 16) | x`. Returns the bit position after the frame;
/// if the data runs out, the rest of [out] stays zero.
int decodeVlc(Uint8List buf, int bit, Int16List out, int wl, int hl,
    int qMult, Int32List invOff, {int nc = 4}) {
  final qInv = qMult == 0 ? 0 : 65536 ~/ qMult;
  final total = nc * wl * hl;
  final rowVals = nc * wl;
  final limit = buf.length - 8;
  var p = 0; // value index within the frame
  while (p < total) {
    final i = bit >> 3;
    if (i >= limit) break; // ran out of data
    final v = buf[i] | (buf[i + 1] << 8) | (buf[i + 2] << 16) | (buf[i + 3] << 24);
    final sh = bit & 7;
    final low = (v >> sh) & 0xFF;
    // Trailing ones of the prefix byte select the width.
    int n, plen;
    if (low & 1 == 0) {
      n = 0;
      plen = 1;
    } else if (low & 2 == 0) {
      n = 2;
      plen = 2;
    } else if (low & 4 == 0) {
      n = 3;
      plen = 3;
    } else if (low & 8 == 0) {
      n = 4;
      plen = 4;
    } else if (low & 16 == 0) {
      n = 5;
      plen = 5;
    } else if (low & 32 == 0) {
      n = 6;
      plen = 6;
    } else if (low & 64 == 0) {
      n = 8;
      plen = 8;
    } else if (low & 128 == 0) {
      n = 10;
      plen = 8;
    } else {
      n = 14;
      plen = 8;
    }
    if (n == 0) {
      p += 4;
      bit += 1;
      continue;
    }
    var b = bit + plen;
    final mask = (1 << n) - 1;
    final row = p ~/ rowVals;
    final inRow = p - row * rowVals; // a group of four never crosses a row
    for (var k = 0; k < 4; k++) {
      final j = b >> 3;
      final w = buf[j] | (buf[j + 1] << 8) | (buf[j + 2] << 16) | (buf[j + 3] << 24);
      var q = (w >> (b & 7)) & mask;
      if (q >> (n - 1) != 0) q -= 1 << n; // two's complement
      b += n;
      final dq = ((q * qInv + (q < 0 ? 255 : 0)) >> 8).toSigned(16);
      final o = invOff[inRow + k]; // (c << 16) | x
      out[((o >> 16) * hl + row) * wl + (o & 0xFFFF)] = dq;
    }
    p += 4;
    bit += plen + 4 * n;
  }
  return bit;
}

/// Values to pass over at the start of a record's stage-1 streams (the tail
/// of the frame before): 1184 in 2K mode, 2144 in 4K mode.
int stage1Margin(int w) => w > 2048 ? 2144 : 1184;

/// Takes the frames of one record out of its streams, one after another. The
/// detail streams are variable-length coded, so a frame can only be found by
/// passing over the ones before it; raw LL2 is addressed directly. The
/// variable-length streams of stage 2 have the same start margin as LL2
/// (checked on real 2K and 4K footage; being 8 values off visibly breaks the
/// picture), those of stage 1 have [stage1Margin].
class RecordReader {
  RecordReader(this.fs, this.w, this.h) : bit = List.of(fs.startBit) {
    final wl = w >> 3;
    final margin = ll2PxDiscard(wl);
    for (var c = 0; c < 4; c++) {
      for (var x = 0; x < wl; x++) {
        _invOff[ll2PixelOffset(x, c, wl)] = (c << 16) | x;
      }
    }
    bit[0] += 10 * margin;
    for (var i = 1; i < bit.length; i++) {
      bit[i] = skipVlc(fs.streams[i], bit[i], i < 4 ? margin : stage1Margin(w));
    }
  }

  final FrameStreams fs;
  final int w;
  final int h;

  /// Read position in each stream: the start of the next frame.
  final List<int> bit;

  // Stream position within a row -> (colour, x), as in the LL2 preview.
  late final Int32List _invOff = Int32List(4 * (w >> 3));

  /// Values of one frame in each variable-length stream: stage 2 holds four
  /// colours of w/8 x h/8, stage 1 one colour of w/4 x h/4, which is as many.
  int get _frameValues => 4 * (w >> 3) * (h >> 3);

  /// Passes over [count] frames in every stream.
  void skip(int count) {
    if (count <= 0) return;
    bit[0] += count * 10 * _frameValues;
    for (var i = 1; i < bit.length; i++) {
      bit[i] = skipVlc(fs.streams[i], bit[i], count * _frameValues);
    }
  }

  /// Decodes the LL1 colour fields of the next frame and moves streams 0..3
  /// on to the frame after it. (Streams 4..15, if read, are for the caller:
  /// see decodeMosaic.)
  Ll1Fields ll1() {
    final wl = w >> 3, hl = h >> 3;
    final rowVals = 4 * wl;
    final invOff = _invOff;

    // LL2: raw 10-bit.
    final ll2 = Int16List(4 * wl * hl);
    {
      final buf = fs.streams[0];
      final start = bit[0];
      final bitsPerRow = 10 * rowVals;
      for (var y = 0; y < hl; y++) {
        final rowBit = start + y * bitsPerRow;
        for (var o = 0; o < rowVals; o++) {
          final b = rowBit + o * 10;
          final i = b >> 3;
          if (i + 3 >= buf.length) continue;
          final v = buf[i] | (buf[i + 1] << 8) | (buf[i + 2] << 16);
          final inv = invOff[o];
          ll2[((inv >> 16) * hl + y) * wl + (inv & 0xFFFF)] = (v >> (b & 7)) & 0x3FF;
        }
      }
      bit[0] = start + hl * bitsPerRow;
    }

    Int16List band(int cs, int q) {
      final out = Int16List(4 * wl * hl);
      bit[cs] = decodeVlc(fs.streams[cs], bit[cs], out, wl, hl, q, invOff);
      return out;
    }

    final lh2 = band(1, fs.qHL2LH2);
    final hl2 = band(2, fs.qHL2LH2);
    final hh2 = band(3, fs.qHH2);

    final w1 = 2 * wl, h1 = 2 * hl;
    final n = wl * hl;
    final fields = <Int16List>[
      for (var c = 0; c < 4; c++)
        inverseStage(
          Int16List.sublistView(ll2, c * n, (c + 1) * n),
          Int16List.sublistView(lh2, c * n, (c + 1) * n),
          Int16List.sublistView(hl2, c * n, (c + 1) * n),
          Int16List.sublistView(hh2, c * n, (c + 1) * n),
          wl,
          hl,
        ),
    ];
    return Ll1Fields(fields, w1, h1);
  }
}

/// Decodes the LL1 colour fields of frame [sub] of the record in [fs].
Ll1Fields decodeLl1(FrameStreams fs, int w, int h, {int sub = 0}) =>
    (RecordReader(fs, w, h)..skip(sub)).ll1();

/// One inverse 2/6 wavelet stage on a single colour: the four sub-bands
/// ([ll], [lh], [hl], [hh], each [w] x [h], row-major) give a 2w x 2h image.
/// Vertical inverse on columns first, then horizontal inverse along rows.
/// Lifting: D' = D - ((S[n-1] - S[n+1] + 2) >> 2); Xeven = S - (D' >> 1);
/// Xodd = Xeven + D'. Edges are clamped.
Int16List inverseStage(Int16List ll, Int16List lh, Int16List hl, Int16List hh,
    int w, int h) {
  final lv = Int32List(2 * h * w); // vertical result, low-horizontal branch
  final hv = Int32List(2 * h * w); // vertical result, high-horizontal branch
  for (var y = 0; y < h; y++) {
    final ya = y > 0 ? y - 1 : 0;
    final yb = y < h - 1 ? y + 1 : h - 1;
    for (var x = 0; x < w; x++) {
      final i = y * w + x;
      final ia = ya * w + x;
      final ib = yb * w + x;
      {
        final d2 = lh[i] - ((ll[ia] - ll[ib] + 2) >> 2);
        final xe = ll[i] - (d2 >> 1);
        lv[2 * y * w + x] = xe;
        lv[(2 * y + 1) * w + x] = xe + d2;
      }
      {
        final d2 = hh[i] - ((hl[ia] - hl[ib] + 2) >> 2);
        final xe = hl[i] - (d2 >> 1);
        hv[2 * y * w + x] = xe;
        hv[(2 * y + 1) * w + x] = xe + d2;
      }
    }
  }
  final w2 = 2 * w;
  final out = Int16List(w2 * 2 * h);
  for (var r = 0; r < 2 * h; r++) {
    final row = r * w;
    for (var x = 0; x < w; x++) {
      final xa = x > 0 ? x - 1 : 0;
      final xb = x < w - 1 ? x + 1 : w - 1;
      final d2 = hv[row + x] - ((lv[row + xa] - lv[row + xb] + 2) >> 2);
      final xe = lv[row + x] - (d2 >> 1);
      out[r * w2 + 2 * x] = xe;
      out[r * w2 + 2 * x + 1] = xe + d2;
    }
  }
  return out;
}

/// Colour preview for LL1 fields (R, (G1+G2)/2, B), see [rgbaFromDoubled].
Ll2Image ll1ToRgba(Ll1Fields f,
    {required List<double> matrix, BlackMap? black}) {
  final n = f.width * f.height;
  final px = Uint16List(n * 3);
  int cl(int v) => v < 0 ? 0 : (v > 2046 ? 2046 : v);
  for (var i = 0; i < n; i++) {
    px[i * 3] = cl(f.fields[0][i] * 2);
    px[i * 3 + 1] = cl(f.fields[1][i] + f.fields[2][i]);
    px[i * 3 + 2] = cl(f.fields[3][i] * 2);
  }
  return rgbaFromDoubled(px, f.width, f.height, matrix: matrix, black: black);
}

/// Decodes frame [cur] to a half-res RGBA image off the UI isolate; [next]
/// is the record after [cur]'s.
Future<Ll2Image> decodeFrameLl1(FrameRef cur, FrameRef? next, int w, int h,
    {required List<double> matrix, BlackMap? black}) {
  return Isolate.run(() {
    final fs = readFrameStreams(cur, next);
    return ll1ToRgba(decodeLl1(fs, w, h, sub: cur.sub), matrix: matrix, black: black);
  });
}
