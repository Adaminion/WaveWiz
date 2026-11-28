// 2026-11-28
// Trimmed offload: copies the records of chosen frame ranges, byte for byte,
// into new camera-native clips (one clip folder per range). Sources are only read.
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'kwv_index.dart';

/// One output clip folder: a run list copied from one source clip.
class OffloadItem {
  OffloadItem({
    required this.name,
    required this.kwiPath,
    required this.chunkLimit,
    required this.runs,
  });

  /// Output folder name (also the .kwi file name inside it).
  final String name;
  final String kwiPath;

  /// Output chunk size limit in bytes (frames are never split across chunks).
  final int chunkLimit;
  final List<RunData> runs;

  int get bytes => runs.fold(0, (a, r) => a + r.lengths.fold(0, (b, l) => b + l));

  /// Records to copy (each holds one frame or, at reduced heights, several).
  int get frames => runs.fold(0, (a, r) => a + r.lengths.length);
}

class OffloadPlan {
  OffloadPlan(this.items);
  final List<OffloadItem> items;
  int get totalBytes => items.fold(0, (a, i) => a + i.bytes);
  int get totalFrames => items.fold(0, (a, i) => a + i.frames);
}

/// Export folder name, e.g. `wavewiz-261117-1245-1548fps-c0053-01`.
/// Dashes separate the parts; an empty prefix is simply omitted.
String outputName({
  required String prefix,
  required DateTime when,
  required int fps,
  required String clip,
  required int index,
  required int count,
}) {
  String two(int v) => v.toString().padLeft(2, '0');
  final p = prefix.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '').trim();
  final stamp = '${two(when.year % 100)}${two(when.month)}${two(when.day)}-${two(when.hour)}${two(when.minute)}';
  final n = (index + 1).toString().padLeft(count > 99 ? 3 : 2, '0');
  return [if (p.isNotEmpty) p, stamp, '${fps}fps', clip, n].join('-');
}

/// A folder this app exported: anything, then date-time-fps as written by
/// [outputName], then the clip part.
final RegExp _exportedName = RegExp(r'^(?:.*-)?\d{6}-\d{4}-\d+fps-(.+)$');

/// The clip part of [clip]. A folder exported by this app is named
/// prefix-date-time-fps-clip-number; exporting from it again would repeat all
/// of that in the new name, so everything up to and including the fps part is
/// dropped (`wavewiz-261120-1816-2032fps-c0011-01` gives `c0011-01`). Camera
/// clip names such as `c0011` come back unchanged.
String shortClipName(String clip) => _exportedName.firstMatch(clip)?.group(1) ?? clip;

/// The clip names to put into the output names of one export of [clips]: the
/// short form ([shortClipName]), except for clips that would then share a
/// name (the same camera clip number exported on different days); those keep
/// their full names so their outputs cannot collide.
List<String> exportClipNames(List<String> clips) {
  final short = [for (final c in clips) shortClipName(c)];
  final uses = <String, int>{};
  for (final s in short) {
    uses.update(s.toLowerCase(), (n) => n + 1, ifAbsent: () => 1);
  }
  return [
    for (var i = 0; i < clips.length; i++)
      uses[short[i].toLowerCase()]! > 1 ? clips[i] : short[i]
  ];
}

class OffloadJob {
  OffloadJob._();

  /// Bytes copied so far.
  int doneBytes = 0;
  final List<String> outputs = [];
  String? error;
  bool finished = false;
  bool cancelled = false;
  Isolate? _iso;
  ReceivePort? _rp;

  /// Starts copying [plan] into [dest]. [onUpdate] fires on every change.
  static OffloadJob start(OffloadPlan plan, String dest, void Function() onUpdate) {
    final job = OffloadJob._();
    final rp = ReceivePort();
    job._rp = rp;
    rp.listen((m) {
      if (m == null) {
        job.finished = true;
        rp.close();
      } else if (m is int) {
        job.doneBytes = m;
      } else if (m is String && m.startsWith('out:')) {
        job.outputs.add(m.substring(4));
      } else if (m is String) {
        job.error = m;
        job.finished = true;
        rp.close();
      }
      onUpdate();
    });
    Isolate.spawn(_worker, [rp.sendPort, plan, dest]).then((i) {
      if (job.cancelled) {
        i.kill(priority: Isolate.immediate);
      } else {
        job._iso = i;
      }
    }, onError: (Object e) {
      job.error = '$e';
      job.finished = true;
      onUpdate();
    });
    return job;
  }

  /// Stops copying. Already-written output folders are left in place.
  void cancel() {
    cancelled = true;
    finished = true;
    _iso?.kill(priority: Isolate.immediate);
    _rp?.close();
  }
}

const int _maxBurst = 16 << 20;

void _worker(List<Object> a) {
  final port = a[0] as SendPort;
  final plan = a[1] as OffloadPlan;
  final dest = a[2] as String;
  try {
    var done = 0;
    var buf = Uint8List(_maxBurst);
    for (final item in plan.items) {
      final name = item.name;
      final dir = Directory('$dest/$name');
      if (dir.existsSync()) throw FileSystemException('Folder already exists', dir.path);
      dir.createSync(recursive: true);
      File(item.kwiPath).copySync('${dir.path}/$name.kwi');

      var chunkNo = 0, written = 0, frames = 0;
      RandomAccessFile? out;
      final chunkFiles = <String>[];
      for (final run in item.runs) {
        final src = File(run.path).openSync();
        try {
          final n = run.lengths.length;
          var i = 0;
          while (i < n) {
            var j = i;
            var burst = run.lengths[i];
            if (out != null && written > 0 && written + burst > item.chunkLimit) {
              out.closeSync();
              out = null;
            }
            if (out == null) {
              final p = '${dir.path}/f${(chunkNo++).toString().padLeft(6, '0')}.kwv';
              chunkFiles.add(p);
              out = File(p).openSync(mode: FileMode.write);
              written = 0;
            }
            while (j + 1 < n &&
                run.offsets[j + 1] == run.offsets[j] + run.lengths[j] &&
                burst + run.lengths[j + 1] <= _maxBurst &&
                written + burst + run.lengths[j + 1] <= item.chunkLimit) {
              j++;
              burst += run.lengths[j];
            }
            if (burst > buf.length) buf = Uint8List(burst);
            src.setPositionSync(run.offsets[i]);
            if (src.readIntoSync(buf, 0, burst) != burst) {
              throw FileSystemException('Short read (source truncated?)', run.path);
            }
            out.writeFromSync(buf, 0, burst);
            written += burst;
            frames += j - i + 1;
            done += burst;
            port.send(done);
            i = j + 1;
          }
        } finally {
          src.closeSync();
        }
      }
      if (out != null) {
        out.flushSync();
        out.closeSync();
      }
      // Verify: re-read the headers of what was written.
      var found = 0;
      for (final f in chunkFiles) {
        found += scanChunk(f).length;
      }
      if (found != frames) {
        throw FileSystemException('Verification failed: wrote $frames records, found $found', dir.path);
      }
      port.send('out:${dir.path}');
    }
    port.send(null);
  } catch (e) {
    port.send('$e');
  }
}
