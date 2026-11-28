// 2026-11-28
// Frame indexing of .kwv chunks. Reads only the 512 B header of each record and
// jumps over the codestream payload; never reads whole files. A record holds
// one sensor frame or, at reduced heights, several (see framesPerRecord): a
// frame is addressed by its record and its place in it.
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'kwi.dart';

/// Per-record data for one chunk, stored as typed arrays (compact for 100k+ records).
class ChunkIndex {
  ChunkIndex(this.offsets, this.size0, this.nFrame, this.fifo0, this.flag0,
      this.frameBytes, [this.subs = 1]);

  final Int64List offsets; // byte offset of the record header within the chunk
  final Uint32List size0; // codestream 0 (LL2) size in bytes
  final Uint32List nFrame; // camera frame number (counts records)
  final Uint16List fifo0; // csFIFOState[0]
  final Uint8List flag0; // csFIFOFlags bit 16 (extra 64-bit discard for cs0)
  final Uint32List frameBytes; // 512 B header + all codestreams
  final int subs; // sensor frames in each record

  /// Records in the chunk.
  int get length => offsets.length;

  /// Sensor frames in the chunk.
  int get frames => offsets.length * subs;
}

/// Scans [path] header by header. [maxFrames] limits the scan to that many
/// records (thumbnails).
ChunkIndex scanChunk(String path, {int? maxFrames}) {
  final raf = File(path).openSync();
  try {
    final len = raf.lengthSync();
    final offs = <int>[];
    final s0 = <int>[];
    final nf = <int>[];
    final f0 = <int>[];
    final fl = <int>[];
    final fb = <int>[];
    final buf = Uint8List(kHeaderSize);
    var subs = 1;
    var p = 0;
    while (p + kHeaderSize <= len && (maxFrames == null || offs.length < maxFrames)) {
      raf.setPositionSync(p);
      if (raf.readIntoSync(buf) != kHeaderSize || !hasDelimiter(buf)) break;
      final d = ByteData.sublistView(buf);
      var payload = 0;
      for (var i = 0; i < 16; i++) {
        payload += d.getUint32(0x80 + 4 * i, Endian.little);
      }
      if (p + kHeaderSize + payload > len) break; // truncated last record
      if (offs.isEmpty) subs = framesPerRecordOf(buf); // the same in every record of a clip
      offs.add(p);
      s0.add(d.getUint32(0x80, Endian.little));
      nf.add(d.getUint32(0x0C, Endian.little));
      f0.add(d.getUint16(0xC0, Endian.little));
      fl.add((d.getUint32(0x24, Endian.little) >> 16) & 1);
      fb.add(kHeaderSize + payload);
      p += kHeaderSize + payload;
    }
    return ChunkIndex(Int64List.fromList(offs), Uint32List.fromList(s0),
        Uint32List.fromList(nf), Uint16List.fromList(f0), Uint8List.fromList(fl), Uint32List.fromList(fb), subs);
  } finally {
    raf.closeSync();
  }
}

/// Records of one source chunk to copy: byte offsets and lengths per record.
class RunData {
  RunData(this.path, this.offsets, this.lengths);
  final String path;
  final Int64List offsets;
  final Uint32List lengths;
}

/// A frame's location, enough to decode LL2 without further indexing: its
/// record, and which of the record's frames it is ([sub], 0 = the first).
class FrameRef {
  const FrameRef(this.path, this.offset, this.size0, this.fifo0, this.flag0, [this.sub = 0]);
  final String path;
  final int offset;
  final int size0;
  final int fifo0;
  final int flag0;
  final int sub;

  /// Start of this record's codestream 0 slice.
  int get cs0Start => offset + kHeaderSize;
}

/// Whole-clip frame index, filled in chunk by chunk by a background isolate.
/// Notifies listeners as chunks arrive.
class ClipIndex extends ChangeNotifier {
  ClipIndex(this.chunkPaths) : chunks = List.filled(chunkPaths.length, null);

  final List<String> chunkPaths;
  final List<ChunkIndex?> chunks;
  int _indexedCount = 0; // leading contiguous chunks that are indexed
  int _frames = 0; // frames in leading contiguous chunks
  bool _started = false;
  Object? error;

  /// One index per clip, shared by the clip page and export-all, and kept
  /// running in the background once started.
  static final Map<String, ClipIndex> _registry = {};
  static ClipIndex forClip(ClipInfo clip) {
    final i = _registry.putIfAbsent(clip.id, () => ClipIndex(clip.chunkPaths));
    i.ensureStarted();
    return i;
  }

  /// Number of frames in the contiguous indexed prefix (scrubbable range).
  int get frameCount => _frames;
  int get chunksDone => _indexedCount;
  bool get complete => _indexedCount == chunkPaths.length;

  /// Sensor frames per record (1 until the first chunk is indexed).
  int get subFrames => chunks.isEmpty ? 1 : chunks.first?.subs ?? 1;

  void _advance() {
    while (_indexedCount < chunks.length && chunks[_indexedCount] != null) {
      _frames += chunks[_indexedCount]!.frames;
      _indexedCount++;
    }
  }

  void put(int chunk, ChunkIndex idx) {
    chunks[chunk] = idx;
    _advance();
  }

  /// Starts the background scan once. After a failure (e.g. the drive blinked
  /// out) the next call retries, keeping the chunks that were already indexed;
  /// without this the registry served the stale error forever.
  void ensureStarted() {
    if (complete || (_started && error == null)) return;
    _started = true;
    error = null;
    final todo = [
      for (var i = 0; i < chunks.length; i++)
        if (chunks[i] == null) i
    ];
    final rp = ReceivePort();
    Isolate.spawn(_scanWorker, [rp.sendPort, chunkPaths, todo]).then((_) {}, onError: (Object e) {
      error = e;
      notifyListeners();
    });
    rp.listen((m) {
      if (m == null) {
        rp.close();
      } else if (m is String) {
        error = m;
        rp.close();
        notifyListeners();
      } else {
        final l = m as List;
        put(l[0] as int,
            ChunkIndex(l[1] as Int64List, l[2] as Uint32List, l[3] as Uint32List,
                l[4] as Uint16List, l[5] as Uint8List, l[6] as Uint32List, l[7] as int));
        notifyListeners();
      }
    });
  }

  /// Chunk, record within it and place within the record of frame [g]
  /// (global index within the indexed prefix), or null.
  ({int chunk, int rec, int sub})? _locate(int g) {
    if (g < 0) return null;
    var rest = g;
    for (var c = 0; c < _indexedCount; c++) {
      final ci = chunks[c]!;
      if (rest < ci.frames) return (chunk: c, rec: rest ~/ ci.subs, sub: rest % ci.subs);
      rest -= ci.frames;
    }
    return null;
  }

  FrameRef _ref(int c, int rec, int sub) {
    final ci = chunks[c]!;
    return FrameRef(chunkPaths[c], ci.offsets[rec], ci.size0[rec], ci.fifo0[rec], ci.flag0[rec], sub);
  }

  /// Chunk and record number of the record following record [rec] of chunk
  /// [c], or null at the end of the indexed range.
  ({int chunk, int rec})? _after(int c, int rec) {
    if (rec + 1 < chunks[c]!.length) return (chunk: c, rec: rec + 1);
    for (var n = c + 1; n < _indexedCount; n++) {
      if (chunks[n]!.length > 0) return (chunk: n, rec: 0);
    }
    return null;
  }

  /// First and last record holding frames [start]..[end] (clamped to the
  /// indexed range), or null if there are none.
  ({int chunk0, int rec0, int chunk1, int rec1})? _span(int start, int end) {
    final a = _locate(start < 0 ? 0 : start);
    final b = _locate(end > _frames - 1 ? _frames - 1 : end);
    if (a == null || b == null) return null;
    if (b.chunk < a.chunk || (b.chunk == a.chunk && b.rec < a.rec)) return null;
    return (chunk0: a.chunk, rec0: a.rec, chunk1: b.chunk, rec1: b.rec);
  }

  /// Frame [g] (global index within the indexed prefix).
  FrameRef? frame(int g) {
    final l = _locate(g);
    return l == null ? null : _ref(l.chunk, l.rec, l.sub);
  }

  /// The record after the one frame [g] is in, or null if there is none. The
  /// codestreams run on across records and the end of a record's last frame
  /// sits in the next record's slice, so decoding needs both.
  FrameRef? after(int g) {
    final l = _locate(g);
    final n = l == null ? null : _after(l.chunk, l.rec);
    return n == null ? null : _ref(n.chunk, n.rec, 0);
  }

  /// The records that hold frames [start]..[end] (inclusive, clamped to the
  /// indexed range), one [FrameRef] each, followed by the record after them
  /// if there is one (see [after]).
  List<FrameRef> records(int start, int end) {
    final out = <FrameRef>[];
    final s = _span(start, end);
    if (s == null) return out;
    for (var c = s.chunk0; c <= s.chunk1; c++) {
      final lo = c == s.chunk0 ? s.rec0 : 0;
      final hi = c == s.chunk1 ? s.rec1 : chunks[c]!.length - 1;
      for (var r = lo; r <= hi; r++) {
        out.add(_ref(c, r, 0));
      }
    }
    final n = _after(s.chunk1, s.rec1);
    if (n != null) out.add(_ref(n.chunk, n.rec, 0));
    return out;
  }

  /// Contiguous per-chunk runs of the records that hold frames
  /// [start]..[end] (inclusive, clamped to the indexed range), for copying.
  /// Records are copied whole: where a range starts or ends inside a record,
  /// the record's other frames come along. With [spill], the record after the
  /// last one too, so that the last frame stays decodable (see [after]).
  List<RunData> runs(int start, int end, {bool spill = false}) {
    final out = <RunData>[];
    final s = _span(start, end);
    if (s == null) return out;
    final n = spill ? _after(s.chunk1, s.rec1) : null;
    final lastChunk = n?.chunk ?? s.chunk1, lastRec = n?.rec ?? s.rec1;
    for (var c = s.chunk0; c <= lastChunk; c++) {
      final ci = chunks[c]!;
      final lo = c == s.chunk0 ? s.rec0 : 0;
      final hi = c == lastChunk ? lastRec : ci.length - 1;
      if (lo <= hi) {
        out.add(RunData(chunkPaths[c], ci.offsets.sublist(lo, hi + 1),
            ci.frameBytes.sublist(lo, hi + 1)));
      }
    }
    return out;
  }

  /// Source file, byte offset and byte length of the record of frame [g], or null.
  ({String path, int offset, int length})? span(int g) {
    final l = _locate(g);
    if (l == null) return null;
    final ci = chunks[l.chunk]!;
    return (path: chunkPaths[l.chunk], offset: ci.offsets[l.rec], length: ci.frameBytes[l.rec]);
  }

  /// Camera frame number of frame [g]. The camera numbers records, so the
  /// frames of one record share it.
  int? cameraFrameNumber(int g) {
    final l = _locate(g);
    return l == null ? null : chunks[l.chunk]!.nFrame[l.rec];
  }
}

void _scanWorker(List<Object> args) {
  final port = args[0] as SendPort;
  final paths = (args[1] as List).cast<String>();
  final todo = (args[2] as List).cast<int>();
  try {
    for (final i in todo) {
      final c = scanChunk(paths[i]);
      port.send([i, c.offsets, c.size0, c.nFrame, c.fifo0, c.flag0, c.frameBytes, c.subs]);
    }
    port.send(null);
  } catch (e) {
    port.send('Indexing failed: $e');
  }
}
