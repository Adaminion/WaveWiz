// 2026-11-28
// H.264 export of marked ranges: half-res (LL1, a quarter of the sensor
// width) or full-res decode in worker isolates, frames piped to ffmpeg. One
// .mp4 per range; each camera frame becomes one video frame at the chosen
// output rate (so playback is slow motion). The edge rows are cut off, see
// [videoCrop].
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'dark_frame.dart';
import 'full.dart';
import 'kwv_index.dart';
import 'll1.dart';

/// Locates an ffmpeg executable, or null if none is installed.
String? findFfmpeg() {
  final names = Platform.isWindows ? ['ffmpeg.exe'] : ['ffmpeg'];
  final dirs = <String>[
    if (Platform.isMacOS) ...['/opt/homebrew/bin', '/usr/local/bin'],
    if (Platform.isLinux) ...['/usr/bin', '/usr/local/bin'],
    ...(Platform.environment['PATH'] ?? '')
        .split(Platform.isWindows ? ';' : ':')
        .where((d) => d.isNotEmpty),
  ];
  for (final d in dirs) {
    for (final n in names) {
      final f = File('$d${Platform.pathSeparator}$n');
      if (f.existsSync()) return f.path;
    }
  }
  return null;
}

/// Rows cut from the top and from the bottom of a full-resolution picture
/// before it goes into a video: what is left is exactly the picture Wave
/// Player exports (its row y is row y + 6 of the decode; measured on its
/// exports of 2048x576 and 2048x256 clips). Measured on the decode itself:
/// the last two sensor rows of a decoded frame are the first two of the next
/// frame, and the first two are damaged at the frame edge. See
/// docs/HANDOFF.md, "Edge rows".
const int kCropTop = 6;
const int kCropBottom = 2;

/// Rows cut from the top and the bottom of a decoded picture of a clip
/// [height] rows high: [kCropTop] and [kCropBottom] at full resolution; at a
/// quarter of it one row each (the last row there is half the next frame's).
/// Nothing if that would leave no picture.
({int top, int bottom}) videoCrop(int height, {required bool full}) {
  final top = full ? kCropTop : 1, bottom = full ? kCropBottom : 1;
  return (full ? height : height ~/ 4) > top + bottom ? (top: top, bottom: bottom) : (top: 0, bottom: 0);
}

/// Size of the video made from a [width] x [height] clip.
({int width, int height}) videoSize(int width, int height, {required bool full}) {
  final d = full ? 1 : 4;
  final c = videoCrop(height, full: full);
  return (width: width ~/ d, height: height ~/ d - c.top - c.bottom);
}

/// One range to render: [count] frames, the first of them frame [first] of
/// the record [refs] starts with.
class VideoItem {
  VideoItem({
    required this.name,
    required this.width,
    required this.height,
    required this.refs,
    required this.count,
    required this.matrix,
    this.subs = 1,
    this.first = 0,
    this.black,
    this.full = false,
  });
  final String name; // output file name without extension
  final int width; // clip (sensor) size; the video is a quarter of it, or all of it if [full], less the edge rows
  final int height;

  /// The records that hold the frames, in order, then (if there is one) the
  /// record after them, which holds the end of the last frame's data
  /// (`ClipIndex.records`).
  final List<FrameRef> refs;
  final int count;
  final List<double> matrix; // clip colour matrix (3x3, row-major)
  final int subs; // sensor frames per record
  final int first; // place of the first frame within refs[0]: 0..subs-1
  final BlackMap? black; // dark-frame black level for the video size; null = estimate
  final bool full; // decode every codestream: full sensor resolution

  int get videoWidth => videoSize(width, height, full: full).width;
  int get videoHeight => videoSize(width, height, full: full).height;

  /// Records the frames are in (the record after them not counted).
  int get records => (first + count + subs - 1) ~/ subs;
}

class VideoPlan {
  VideoPlan(this.items, this.fps);
  final List<VideoItem> items;
  final int fps; // output frame rate (24 / 30 / 60)
  int get totalFrames => items.fold(0, (a, i) => a + i.count);
}

class VideoJob {
  VideoJob._();

  int doneFrames = 0;
  final List<String> outputs = [];
  String? error;
  bool finished = false;
  bool cancelled = false;
  Process? _proc;

  static VideoJob start(
      VideoPlan plan, String dest, String ffmpeg, void Function() onUpdate) {
    final job = VideoJob._();
    job._run(plan, dest, ffmpeg, onUpdate).catchError((Object e) {
      if (!job.cancelled) job.error = '$e';
      job.finished = true;
      onUpdate();
    });
    return job;
  }

  void cancel() {
    cancelled = true;
    finished = true;
    _proc?.kill();
  }

  Future<void> _run(
      VideoPlan plan, String dest, String ffmpeg, void Function() onUpdate) async {
    final cores = math.max(2, math.min(8, Platform.numberOfProcessors - 1));
    for (final item in plan.items) {
      // Full-res frames are 16x larger in memory: fewer in flight.
      final workers = item.full ? math.max(2, cores ~/ 2) : cores;
      if (cancelled) return;
      final out = File('$dest${Platform.pathSeparator}${item.name}.mp4');
      if (out.existsSync()) {
        throw FileSystemException('File already exists', out.path);
      }
      // One black level for the whole range: the clip's dark frames, or
      // (without them) an estimate from the first frame. The first record
      // is decoded alone for that; the rest in parallel.
      final first = await _decode(_Job.of(item, 0, 1, item.black));
      final black = first.black;

      final proc = await Process.start(ffmpeg, [
        '-y', '-loglevel', 'error',
        '-f', 'rawvideo', '-pix_fmt', 'rgba',
        '-s', '${item.videoWidth}x${item.videoHeight}',
        '-framerate', '${plan.fps}', '-i', '-',
        '-vf', 'scale=out_color_matrix=bt709:out_range=tv,format=yuv420p',
        '-c:v', 'libx264', '-preset', 'medium', '-crf', '17',
        '-colorspace', 'bt709', '-color_primaries', 'bt709', '-color_trc', 'bt709',
        '-movflags', '+faststart',
        out.path,
      ]);
      _proc = proc;
      final err = StringBuffer();
      proc.stderr.transform(utf8.decoder).listen(err.write);
      proc.stdout.drain<void>();
      // ffmpeg exiting early (bad args, disk full) surfaces as a stdin error.
      final stdinDone = proc.stdin.done.catchError((Object _) {});

      // About four frames per batch, in whole records: a record's frames
      // are decoded in one pass over its streams.
      final batch = math.max(1, 4 ~/ item.subs);
      final records = item.records;
      final pending = <Future<_Batch>>[];
      var nextStart = 1; // record 0 is already decoded
      Future<_Batch> launch() {
        final s = nextStart;
        final c = math.min(batch, records - s);
        nextStart += c;
        return _decode(_Job.of(item, s, c, black));
      }

      try {
        for (final f in first.frames) {
          proc.stdin.add(f);
          doneFrames++;
        }
        onUpdate();
        while (pending.length < workers && nextStart < records) {
          pending.add(launch());
        }
        while (pending.isNotEmpty) {
          final b = await pending.removeAt(0);
          if (cancelled) break;
          if (nextStart < records) pending.add(launch());
          for (final f in b.frames) {
            proc.stdin.add(f);
            doneFrames++;
          }
          await proc.stdin.flush();
          onUpdate();
        }
        await proc.stdin.close();
        await stdinDone;
      } catch (_) {
        // Fall through: the exit code below reports the real cause.
      }
      final code = await proc.exitCode;
      _proc = null;
      if (cancelled) {
        if (out.existsSync()) out.deleteSync();
        return;
      }
      if (code != 0) {
        if (out.existsSync()) out.deleteSync();
        final msg = err.toString().trim();
        throw Exception('ffmpeg failed (exit $code)${msg.isEmpty ? '' : ': $msg'}');
      }
      outputs.add('${item.name}.mp4');
      onUpdate();
    }
    finished = true;
    onUpdate();
  }
}

class _Batch {
  _Batch(this.frames, this.black);
  final List<Uint8List> frames;
  final BlackMap? black;
}

/// What one worker decodes: the wanted frames of a few consecutive records.
/// Carries only what it needs, since every job is copied to its isolate
/// (a whole [VideoItem], with a reference per record of the range, is not).
class _Job {
  _Job(this.refs, this.records, this.lo, this.hi, this.subs, this.width, this.height,
      this.matrix, this.black, this.full);

  /// Records [start]..[start]+[count]-1 of [item] (counted from its first).
  factory _Job.of(VideoItem item, int start, int count, BlackMap? black) {
    final end = math.min(start + count + 1, item.refs.length); // + the record after
    return _Job(
      item.refs.sublist(start, end),
      math.min(count, item.refs.length - start),
      // Frames wanted, numbered from the first frame of refs[0] of this job.
      math.max(item.first - start * item.subs, 0),
      math.min(item.first + item.count - start * item.subs, count * item.subs),
      item.subs,
      item.width,
      item.height,
      item.matrix,
      black,
      item.full,
    );
  }

  final List<FrameRef> refs; // the records, then the record after them if any
  final int records;
  final int lo; // first wanted frame
  final int hi; // one past the last wanted frame
  final int subs;
  final int width;
  final int height;
  final List<double> matrix;
  final BlackMap? black;
  final bool full;
}

/// The frames of records [start]..[start]+[count]-1 of [item] (counted from
/// its first), decoded the way a worker does.
@visibleForTesting
List<Uint8List> decodeItemRecords(VideoItem item, int start, int count) =>
    _decodeJob(_Job.of(item, start, count, item.black)).frames;

// A top-level function, so that the closure sent to the isolate holds
// nothing but the job.
Future<_Batch> _decode(_Job job) => Isolate.run(() => _decodeJob(job));

_Batch _decodeJob(_Job job) {
  final out = <Uint8List>[];
  var bl = job.black;
  final crop = videoCrop(job.height, full: job.full);
  for (var r = 0; r < job.records; r++) {
    final from = math.max(job.lo, r * job.subs), to = math.min(job.hi, (r + 1) * job.subs);
    if (from >= to) continue;
    final next = r + 1 < job.refs.length ? job.refs[r + 1] : null;
    final reader = RecordReader(
        readFrameStreams(job.refs[r], next, count: job.full ? 16 : 4), job.width, job.height)
      ..skip(from - r * job.subs);
    for (var k = from; k < to; k++) {
      final im = job.full
          ? mosaicToRgba(readMosaic(reader), job.width, job.height, matrix: job.matrix, black: bl)
          : ll1ToRgba(reader.ll1(), matrix: job.matrix, black: bl);
      bl ??= im.black;
      // Without the edge rows (a copy: the picture's buffer is not kept).
      final row = im.width * 4;
      out.add(im.rgba.sublist(crop.top * row, (im.height - crop.bottom) * row));
    }
  }
  return _Batch(out, bl);
}
