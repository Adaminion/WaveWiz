// 2026-12-18
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../app_store.dart';
import '../wave/kwi.dart';
import '../wave/kwv_index.dart';
import '../wave/offload.dart';
import '../wave/ranges.dart';
import '../wave/video_export.dart';
import 'export_dialog.dart';
import 'folder_picker.dart';
import 'video_dialog.dart';

/// Ranges shorter than this many frames are flagged before exporting (one
/// second of video at 24 fps). Pressing I and O on the same frame gives 1.
const int kShortRangeFrames = 24;

/// True once [index] reaches past frame [end] and the record after it, which
/// is all an export of ranges up to [end] reads.
bool indexCovers(ClipIndex index, int end) =>
    index.complete || index.frameCount > end + index.subFrames;

/// Exports every marked range of [clips] that has not been exported yet (clips
/// without such ranges are skipped): pick destination → say what to export →
/// wait for indexing to reach the ranges → copy. Ranges are flagged as
/// exported afterwards. (Click the tick on a range's chip to export it again.)
Future<void> runExportFlow(BuildContext context, List<ClipInfo> clips) async {
  final marked = [
    for (final c in clips)
      if (ClipMarks.of(c).pendingCount > 0) c
  ];
  if (marked.isEmpty) return;

  final dest = await pickDestinationFolder(
    title: 'Choose where to export the ranges',
    initialDirectory: AppStore.lastExportFolder,
  );
  if (dest == null || !context.mounted) return;
  AppStore.lastExportFolder = dest;

  final indexes = {for (final c in marked) c.id: ClipIndex.forClip(c)};
  final wanted = {
    for (final c in marked) c.id: mergeRanges(ClipMarks.of(c).ranges.where((r) => !r.exported))
  };

  /// The ranges of [c] as the index has them. Camera files are copied in whole
  /// records (a record holds one frame or, at reduced heights, several), plus
  /// the record after the range: the end of the last frame's data sits in it.
  /// Without record runs while the index does not reach the ranges yet.
  ExportPending pendingOf(ClipInfo c) {
    final idx = indexes[c.id]!;
    final all = wanted[c.id]!;
    if (!indexCovers(idx, all.last.end)) return (clip: c, frames: all, ranges: const []);
    final last = idx.frameCount - 1;
    final merged = [
      for (final r in all)
        if (r.start <= last) FrameRange(r.start, math.min(r.end, last))
    ];
    return (clip: c, frames: merged, ranges: [for (final r in merged) idx.runs(r.start, r.end, spill: true)]);
  }

  // Ask first: everything about what to export is known from the marks.
  final choice = await showDialog<ExportChoice>(
    context: context,
    builder: (_) => ExportConfirmDialog(pending: [for (final c in marked) pendingOf(c)], dest: dest),
  );
  if (choice == null || !context.mounted) return;
  AppStore.prefix = choice.prefix;

  if (marked.any((c) => !indexCovers(indexes[c.id]!, wanted[c.id]!.last.end))) {
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _IndexWait(
          clips: marked,
          indexes: indexes,
          ends: {for (final c in marked) c.id: wanted[c.id]!.last.end}),
    );
    if (ok != true || !context.mounted) return;
  }
  final pending = [for (final c in marked) pendingOf(c)];

  // Clips that are themselves exports give short names (no repeated
  // prefix-date-time-fps), see exportClipNames.
  final shortNames = exportClipNames([for (final p in pending) p.clip.name]);
  final clipNames = {for (var i = 0; i < pending.length; i++) pending[i].clip.id: shortNames[i]};
  String nameFor(ExportPending p, int i) => outputName(
      prefix: choice.prefix,
      when: choice.when,
      fps: p.clip.fps.round(),
      clip: clipNames[p.clip.id]!,
      index: i,
      count: p.ranges.length);

  String? ffmpeg;
  if (choice.video) {
    ffmpeg = findFfmpeg();
    if (ffmpeg == null) {
      await showDialog<void>(
        context: context,
        builder: (_) => AlertDialog(
          title: const Text('ffmpeg not found'),
          content: const Text('Video export needs ffmpeg. Install it (for example '
              '"brew install ffmpeg") and try again.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK')),
          ],
        ),
      );
      return;
    }
  }

  var allOk = true;
  String? offloadNote;
  if (choice.camera) {
    final items = <OffloadItem>[];
    for (final p in pending) {
      for (var i = 0; i < p.ranges.length; i++) {
        items.add(OffloadItem(
          name: nameFor(p, i),
          kwiPath: p.clip.kwiPath,
          chunkLimit: p.clip.chunkLimit,
          runs: p.ranges[i],
        ));
      }
    }
    // With a video export to follow, a finished copy goes straight on to it
    // (no "Offload complete" stop in between); the video dialog carries a
    // line about the copy instead.
    final plan = OffloadPlan(items);
    allOk = await showExportDialog(context, plan, dest, autoClose: choice.video);
    if (!context.mounted) return;
    if (allOk) {
      offloadNote = 'Camera files: ${items.length} folder${items.length == 1 ? '' : 's'}, '
          '${fmtBytes(plan.totalBytes)}';
    }
  }

  if (choice.video && ffmpeg != null) {
    final vitems = <VideoItem>[];
    for (final p in pending) {
      final idx = indexes[p.clip.id]!;
      for (var i = 0; i < p.frames.length; i++) {
        final r = p.frames[i];
        final d = choice.full ? 1 : 4;
        vitems.add(VideoItem(
          name: nameFor(p, i),
          width: p.clip.width,
          height: p.clip.height,
          refs: idx.records(r.start, r.end),
          subs: idx.subFrames,
          first: idx.frame(r.start)!.sub,
          count: r.length,
          matrix: p.clip.colorMatrix,
          black: p.clip.blackMap(p.clip.width ~/ d, p.clip.height ~/ d),
          full: choice.full,
        ));
      }
    }
    if (!context.mounted) return;
    final ok = await showVideoDialog(context, VideoPlan(vitems, choice.fps), dest, ffmpeg,
        note: offloadNote);
    allOk = allOk && ok;
  }
  if (allOk) {
    for (final p in pending) {
      ClipMarks.of(p.clip).markExported(p.frames);
    }
  }
}

/// What one clip contributes to an export: its merged ranges ([frames]) and
/// the frame runs to copy for each of them ([ranges]).
typedef ExportPending = ({ClipInfo clip, List<FrameRange> frames, List<List<RunData>> ranges});
typedef ExportChoice = ({String prefix, DateTime when, bool camera, bool video, int fps, bool full});

class _IndexWait extends StatefulWidget {
  const _IndexWait({required this.clips, required this.indexes, required this.ends});
  final List<ClipInfo> clips;
  final Map<String, ClipIndex> indexes;
  final Map<String, int> ends; // last frame wanted of each clip
  @override
  State<_IndexWait> createState() => _IndexWaitState();
}

class _IndexWaitState extends State<_IndexWait> {
  @override
  void initState() {
    super.initState();
    for (final i in widget.indexes.values) {
      i.addListener(_changed);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _changed());
  }

  void _changed() {
    if (!mounted) return;
    if (widget.clips.every((c) => indexCovers(widget.indexes[c.id]!, widget.ends[c.id]!))) {
      // Several chunks can arrive before the route is gone: pop only once.
      for (final i in widget.indexes.values) {
        i.removeListener(_changed);
      }
      Navigator.of(context).pop(true);
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    for (final i in widget.indexes.values) {
      i.removeListener(_changed);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final err = widget.indexes.values.map((i) => i.error).whereType<Object>().firstOrNull;
    return AlertDialog(
      title: const Text('Reading up to your ranges…'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final c in widget.clips)
            Text('${c.name}: frame ${math.min(widget.indexes[c.id]!.frameCount, widget.ends[c.id]! + 1)} '
                'of ${widget.ends[c.id]! + 1}'),
          if (err != null) Text('$err', style: const TextStyle(color: Colors.redAccent)),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
      ],
    );
  }
}

/// Asks what to export (camera files, video), shows what it amounts to and
/// warns about ranges that are too short to be meant. Pops an [ExportChoice],
/// or null on Cancel.
class ExportConfirmDialog extends StatefulWidget {
  const ExportConfirmDialog({super.key, required this.pending, required this.dest});
  final List<ExportPending> pending;
  final String dest;
  @override
  State<ExportConfirmDialog> createState() => _ExportConfirmDialogState();
}

class _ExportConfirmDialogState extends State<ExportConfirmDialog> {
  final TextEditingController _prefix = TextEditingController(text: AppStore.prefix);
  final DateTime _when = DateTime.now();
  bool _camera = true;
  bool _video = findFfmpeg() != null;
  int _fps = 24;
  bool _full = true;

  @override
  void dispose() {
    _prefix.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    var bytes = 0, frames = 0, vframes = 0, folders = 0;
    var unread = false; // sizes are known only where the index has got to
    final lines = <String>[];
    final short = <String>[];
    for (final p in widget.pending) {
      var b = 0, f = 0;
      for (final r in p.ranges) {
        for (final run in r) {
          b += run.lengths.fold(0, (a, l) => a + l);
          f += run.lengths.length * p.clip.subFrames; // whole records
        }
      }
      for (final r in p.frames) {
        if (r.length < kShortRangeFrames) {
          short.add(r.length == 1
              ? '${p.clip.name}: frame ${r.start + 1} only (1 frame)'
              : '${p.clip.name}: frames ${r.start + 1} → ${r.end + 1} (${r.length} frames)');
        }
      }
      final n = p.frames.length;
      folders += n;
      final read = p.ranges.length == n;
      if (!read) unread = true;
      final head = '${p.clip.name} · ${p.clip.fps.round()} fps · $n range${n == 1 ? '' : 's'}';
      final vf = p.frames.fold(0, (a, r) => a + r.length);
      final parts = <String>[head];
      if (_camera && !read) {
        frames += vf;
        parts.add('$vf frames');
      } else if (_camera) {
        bytes += b;
        frames += f;
        parts.add('$f frames · ${fmtBytes(b)}');
      }
      if (_video) {
        vframes += vf;
        final size = videoSize(p.clip.width, p.clip.height, full: _full);
        parts.add('video $vf frames → ${size.width}×${size.height}');
      }
      lines.add(parts.join(' · '));
    }
    final first = widget.pending.first;
    final example = outputName(
        prefix: _prefix.text,
        when: _when,
        fps: first.clip.fps.round(),
        clip: exportClipNames([for (final p in widget.pending) p.clip.name]).first,
        index: 0,
        count: first.frames.length);
    return AlertDialog(
      // The whole content scrolls when the window is too small for it.
      scrollable: true,
      title: Text('Export $folders range${folders == 1 ? '' : 's'}?'),
      content: SizedBox(
        width: 520,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (short.isNotEmpty) ...[
              DecoratedBox(
                decoration: BoxDecoration(
                  color: cs.errorContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.warning_amber_rounded, color: cs.onErrorContainer),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Very short range${short.length == 1 ? '' : 's'}. Marked by mistake?\n'
                          '${short.join('\n')}',
                          style: TextStyle(color: cs.onErrorContainer),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
            ],
            Wrap(spacing: 8, children: [
              FilterChip(
                label: const Text('Camera files'),
                selected: _camera,
                onSelected: (v) => setState(() => _camera = v),
              ),
              FilterChip(
                label: const Text('H.264 video'),
                selected: _video,
                onSelected: (v) => setState(() => _video = v),
              ),
            ]),
            const SizedBox(height: 12),
            if (_video) ...[
              // Rows, not Wraps: SegmentedButton cannot be measured inside a
              // Wrap in a dialog (its dry layout reads the real constraints).
              // FittedBox shrinks a row that is wider than a narrow window.
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  const Text('Resolution  '),
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(value: true, label: Text('Full')),
                      ButtonSegment(value: false, label: Text('Half (fast)')),
                    ],
                    selected: {_full},
                    onSelectionChanged: (v) => setState(() => _full = v.first),
                  ),
                ]),
              ),
              const SizedBox(height: 8),
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  const Text('Play back at  '),
                  SegmentedButton<int>(
                    segments: const [
                      ButtonSegment(value: 24, label: Text('24')),
                      ButtonSegment(value: 30, label: Text('30')),
                      ButtonSegment(value: 60, label: Text('60')),
                    ],
                    selected: {_fps},
                    onSelectionChanged: (v) => setState(() => _fps = v.first),
                  ),
                  const Text('  fps'),
                ]),
              ),
              const SizedBox(height: 12),
            ],
            for (final l in lines) Text(l),
            const SizedBox(height: 4),
            Text(
                [
                  if (_camera) 'Camera files: $frames frames, ${unread ? 'size not known yet' : fmtBytes(bytes)}',
                  if (_video)
                    'Video: $vframes frames, ${(vframes / _fps).toStringAsFixed(1)} s at $_fps fps',
                ].join('   ·   '),
                style: Theme.of(context).textTheme.labelLarge),
            const SizedBox(height: 12),
            Text('Into: ${widget.dest}'),
            const SizedBox(height: 12),
            TextField(
              controller: _prefix,
              decoration: const InputDecoration(labelText: 'Name prefix', isDense: true),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 8),
            Text('Names: prefix-date-time-fps-clip-number\n'
                'e.g. $example${_video ? '.mp4' : ''}'
                '${_camera && _video ? '  (and a folder of the same name)' : ''}'
                '${_video ? (_full ? '\nVideo is full sensor resolution, decoded from the camera files.' : '\nVideo is half-res (quarter width), decoded from the camera files.') : ''}'
                '${_video ? '\nEdge rows are cut off as in Wave Player (${kCropTop + kCropBottom} sensor rows).' : ''}'),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          onPressed: !_camera && !_video
              ? null
              : () => Navigator.pop<ExportChoice>(context,
                  (prefix: _prefix.text, when: _when, camera: _camera, video: _video, fps: _fps, full: _full)),
          child: Text(short.isEmpty ? 'Export' : 'Export anyway'),
        ),
      ],
    );
  }
}
