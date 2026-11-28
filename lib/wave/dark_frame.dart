// 2026-11-27
// Black level from the clip's own dark frames. A .kwi carries, after the 512 B
// clip header, two 64 KiB DarkFrame_s tables (hdmi_dark_frame.h in
// WAVE-Vivado, MIT, Shane W. Colton): a cold and a warm calibration of the
// sensor's fixed pattern, each a dark value per sensor row and per sensor
// column for every colour field. The camera blends the two by sensor
// temperature and subtracts row + column from each sample (dark_frame.v).
// What is left of black after that is a constant pedestal of 64 (10-bit
// units; measured on real 2K footage at several gains and temperatures).
import 'dart:io';
import 'dart:typed_data';

const int kDarkRows = 3072;
const int kDarkCols = 4096;
const int kDarkFrameSize = 0x10000; // one DarkFrame_s
const int kDarkFrameOffset = 0x200; // first table, right after the clip header

/// Black left in a sample after the dark frame is subtracted (10-bit units).
const double kBlackPedestal = 64;

/// Black level of an image, per output colour (R, G, B), in the doubled
/// 10-bit units of `rgbaFromDoubled` (r*2, g1+g2, b*2): the level at pixel
/// (x, y) is `rows[c][y] + cols[c][x]`.
class BlackMap {
  BlackMap(this.rows, this.cols);

  /// The same level everywhere: [level] per colour.
  factory BlackMap.flat(List<double> level, int width, int height) => BlackMap(
        [for (var c = 0; c < 3; c++) Float32List(height)..fillRange(0, height, level[c])],
        [for (var c = 0; c < 3; c++) Float32List(width)],
      );

  final List<Float32List> rows; // 3 x height
  final List<Float32List> cols; // 3 x width

  int get width => cols[0].length;
  int get height => rows[0].length;
}

/// One DarkFrame_s: dark rows and columns as (G1, R1, B1, G2) per entry, and
/// the sensor temperature it was taken at.
class DarkFrame {
  DarkFrame(this.rows, this.cols, this.temp);
  final Int16List rows; // kDarkRows x 4
  final Int16List cols; // kDarkCols x 4
  final int temp; // degrees C
}

/// The cold and warm dark frames of a clip.
class DarkPair {
  DarkPair(this.cold, this.warm);
  final DarkFrame cold;
  final DarkFrame warm;

  /// Parses the two tables from the bytes of a .kwi. Null if the file is too
  /// short or the tables are empty (no calibration stored).
  static DarkPair? parse(Uint8List kwi) {
    if (kwi.length < kDarkFrameOffset + 2 * kDarkFrameSize) return null;
    DarkFrame at(int base) {
      final d = ByteData.sublistView(kwi, base, base + kDarkFrameSize);
      final rows = Int16List(kDarkRows * 4);
      final cols = Int16List(kDarkCols * 4);
      for (var i = 0; i < rows.length; i++) {
        rows[i] = d.getInt16(2 * i, Endian.little);
      }
      const colBase = kDarkRows * 8;
      for (var i = 0; i < cols.length; i++) {
        cols[i] = d.getInt16(colBase + 2 * i, Endian.little);
      }
      // After the columns: u16 offsetBot, u16 offsetTop, s8 temp.
      return DarkFrame(rows, cols, d.getInt8(colBase + kDarkCols * 8 + 4));
    }

    final cold = at(kDarkFrameOffset);
    final warm = at(kDarkFrameOffset + kDarkFrameSize);
    bool empty(DarkFrame f) => f.rows.every((v) => v == 0) && f.cols.every((v) => v == 0);
    if (empty(cold) && empty(warm)) return null;
    return DarkPair(cold, warm);
  }

  /// Black level map for an [imgW] x [imgH] picture of a whole [w] x [h]
  /// frame, at sensor temperature [temp] (degrees C).
  ///
  /// The tables span the full 4096 x 3072 sensor; a frame is as wide as the
  /// sensor (2K mode reads every other pixel pair) and centred vertically
  /// (hdmiDarkFrameApply). Every picture pixel takes the mean of the table
  /// entries it covers.
  BlackMap blackMap(int w, int h, int imgW, int imgH, double temp) {
    final dT = warm.temp - cold.temp;
    final t = temp.clamp(0.0, 70.0);
    final wt = dT == 0 ? 0.0 : (t - cold.temp) / dT; // may extrapolate, as the camera does
    final scale = kDarkCols / w; // 1 in 4K mode, 2 in 2K mode
    final yHeight = (h * scale).clamp(1, kDarkRows).toDouble();
    final yStart = (kDarkRows - yHeight) / 2;

    // Mean of entries [from, to) of colour field [f] (0 G1, 1 R1, 2 B1, 3 G2).
    double mean(Int16List a, Int16List b, int count, int f, double from, double to) {
      final i0 = from.floor().clamp(0, count - 1);
      final i1 = to.ceil().clamp(i0 + 1, count);
      var sum = 0.0;
      for (var i = i0; i < i1; i++) {
        final c = a[i * 4 + f], wv = b[i * 4 + f];
        sum += c + wt * (wv - c);
      }
      return sum / (i1 - i0);
    }

    // Output colours from fields: R = 2 R1, G = G1 + G2, B = 2 B1.
    const fieldsOf = [
      [1, 1],
      [0, 3],
      [2, 2],
    ];
    final rows = <Float32List>[];
    final cols = <Float32List>[];
    for (var c = 0; c < 3; c++) {
      final r = Float32List(imgH);
      final rowStep = yHeight / imgH;
      for (var y = 0; y < imgH; y++) {
        final a = yStart + y * rowStep;
        r[y] = mean(cold.rows, warm.rows, kDarkRows, fieldsOf[c][0], a, a + rowStep) +
            mean(cold.rows, warm.rows, kDarkRows, fieldsOf[c][1], a, a + rowStep) +
            2 * kBlackPedestal;
      }
      final cl = Float32List(imgW);
      final colStep = kDarkCols / imgW;
      for (var x = 0; x < imgW; x++) {
        final a = x * colStep;
        cl[x] = mean(cold.cols, warm.cols, kDarkCols, fieldsOf[c][0], a, a + colStep) +
            mean(cold.cols, warm.cols, kDarkCols, fieldsOf[c][1], a, a + colStep);
      }
      rows.add(r);
      cols.add(cl);
    }
    return BlackMap(rows, cols);
  }
}

/// Sensor temperature (tempCMV, degrees C) in the frame header at the start
/// of [chunkPath], or null if it cannot be read.
double? readSensorTemp(String chunkPath) {
  try {
    final raf = File(chunkPath).openSync();
    try {
      final b = raf.readSync(0x100);
      if (b.length < 0xE4) return null;
      return ByteData.sublistView(b).getInt8(0xE2).toDouble();
    } finally {
      raf.closeSync();
    }
  } on FileSystemException {
    return null;
  }
}

/// Black level map from the dark frames in [kwiPath] for an [imgW] x [imgH]
/// picture of a [w] x [h] clip whose first chunk is [firstChunk]. Null if
/// the clip has no usable dark frames (decoders then estimate the black
/// level from the picture).
BlackMap? loadBlackMap(String kwiPath, String firstChunk, int w, int h, int imgW, int imgH) {
  try {
    final pair = DarkPair.parse(File(kwiPath).readAsBytesSync());
    final temp = readSensorTemp(firstChunk);
    if (pair == null || temp == null || w <= 0 || h <= 0) return null;
    return pair.blackMap(w, h, imgW, imgH, temp);
  } on FileSystemException {
    return null;
  }
}
