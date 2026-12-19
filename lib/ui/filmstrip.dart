// 2026-12-18
// One picture per chunk of a clip, so the whole clip can be looked over while
// it is still being indexed. Each chunk starts with a record of its own and
// can be read without the ones before it.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../wave/kwi.dart';
import '../wave/kwv_index.dart';
import '../wave/ll2.dart';
import '../wave/video_export.dart' show videoCrop;
import 'frame_image.dart';

/// Record of a chunk that [decodeThumbnail] pictures (in all but tiny chunks).
const int kStripRecord = 8;

class Filmstrip extends StatefulWidget {
  const Filmstrip({super.key, required this.clip, required this.current, required this.onPick});
  final ClipInfo clip;

  /// Chunk the playhead is in, or -1.
  final int current;
  final ValueChanged<int> onPick;

  @override
  State<Filmstrip> createState() => _FilmstripState();
}

class _FilmstripState extends State<Filmstrip> {
  late final List<ui.Image?> _images = List.filled(widget.clip.chunkPaths.length, null);
  final ScrollController _scroll = ScrollController();
  int _next = 0;

  @override
  void initState() {
    super.initState();
    // Two readers, each asking for one picture at a time: leaving the clip
    // leaves no queue of decodes behind.
    _load();
    _load();
  }

  Future<void> _load() async {
    final c = widget.clip;
    while (mounted && _next < c.chunkPaths.length) {
      final i = _next++;
      final im = await ThumbnailService.instance.thumbnail(
          c.id, c.chunkPaths[i], c.width, c.height, c.colorMatrix,
          kwiPath: c.kwiPath);
      if (mounted) setState(() => _images[i] = im);
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.clip;
    final cs = Theme.of(context).colorScheme;
    final crop = videoCrop(c.height, full: true);
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: math.min(160, MediaQuery.sizeOf(context).height * 0.2)),
      child: Scrollbar(
        controller: _scroll,
        child: SingleChildScrollView(
          controller: _scroll,
          child: Wrap(
            spacing: 2,
            runSpacing: 2,
            children: [
              for (var i = 0; i < c.chunkPaths.length; i++)
                Tooltip(
                  message: 'Part ${i + 1} of ${c.chunkPaths.length}',
                  child: GestureDetector(
                    key: ValueKey('strip-$i'),
                    onTap: () => widget.onPick(i),
                    child: Container(
                      width: 104,
                      foregroundDecoration: widget.current == i
                          ? BoxDecoration(border: Border.all(color: cs.primary, width: 2))
                          : null,
                      color: Colors.black,
                      child: FrameView(
                          image: _images[i],
                          width: c.width,
                          height: c.height,
                          top: crop.top,
                          bottom: crop.bottom),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Scrubs one chunk on its own: for a part that indexing has not reached.
/// Look only; ranges are marked on the clip's timeline.
class ChunkPeek extends StatefulWidget {
  const ChunkPeek({super.key, required this.clip, required this.chunk});
  final ClipInfo clip;
  final int chunk;

  @override
  State<ChunkPeek> createState() => _ChunkPeekState();
}

class _ChunkPeekState extends State<ChunkPeek> {
  late final ClipIndex _index = ClipIndex([widget.clip.chunkPaths[widget.chunk]]);
  late final _black = widget.clip.blackMap(widget.clip.width >> 3, widget.clip.height >> 3);
  ui.Image? _image;
  int _frame = 0;
  int? _shown;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _index.addListener(_onIndexed);
    _index.ensureStarted();
  }

  void _onIndexed() {
    if (!mounted) return;
    setState(() {
      _error = _index.error?.toString();
      _frame = math.max(0, math.min(kStripRecord * _index.subFrames, _index.frameCount - 1));
    });
    _decode();
  }

  Future<void> _decode() async {
    if (_busy) return; // picks up the newest frame when done
    final g = _frame;
    final cur = _index.frame(g);
    if (cur == null) return;
    _busy = true;
    try {
      final c = widget.clip;
      final img = await toUiImage(await decodeFrameLl2(cur, _index.after(g), c.width, c.height,
          matrix: c.colorMatrix, black: _black));
      if (!mounted) {
        img.dispose();
        return;
      }
      setState(() {
        _image?.dispose();
        _image = img;
      });
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      _busy = false;
      _shown = g;
      if (mounted && _shown != _frame) _decode();
    }
  }

  @override
  void dispose() {
    _index.removeListener(_onIndexed);
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.clip;
    final n = _index.frameCount;
    final crop = videoCrop(c.height, full: true);
    return AlertDialog(
      scrollable: true,
      title: Text('${c.name}: part ${widget.chunk + 1} of ${c.chunkPaths.length}'),
      content: SizedBox(
        width: 720,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            FrameView(image: _image, width: c.width, height: c.height, top: crop.top, bottom: crop.bottom),
            Slider(
              value: _frame.toDouble(),
              max: math.max(n - 1, 1).toDouble(),
              onChanged: n < 2
                  ? null
                  : (v) {
                      setState(() => _frame = v.round());
                      _decode();
                    },
            ),
            Text(_error ??
                (n == 0
                    ? 'Reading this part…'
                    : 'Preview only. To mark ranges, wait until indexing reaches this part.')),
          ],
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close'))],
    );
  }
}
