// 2026-12-18
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../wave/dark_frame.dart';
import '../wave/full.dart';
import '../wave/kwi.dart';
import '../wave/kwv_index.dart';
import '../wave/ll2.dart';
import '../wave/ranges.dart';
import '../wave/video_export.dart' show videoCrop;
import 'export_flow.dart';
import 'filmstrip.dart';
import 'frame_image.dart';
import 'timeline.dart';

/// Moves a playhead at [pos] by [dt] seconds at [rate] frames per second in
/// direction [dir] (+1 forward, -1 back) over frames 0..[last]. `ended` is
/// true once it has run into the end it is heading for. Only that end stops
/// playback: the first tick of a ticker has dt = 0, so stopping at either end
/// made playing forward from the first frame (or back from the last) a no-op.
({double pos, bool ended}) advancePlayhead(double pos, int dir, double rate, double dt, int last) {
  final p = pos + dir * rate * dt;
  if (dir > 0 && p >= last) return (pos: last.toDouble(), ended: true);
  if (dir < 0 && p <= 0) return (pos: 0, ended: true);
  return (pos: p.clamp(0, last).toDouble(), ended: false);
}

/// Opens a clip: indexes frames in the background, scrubs LL2 previews, and
/// lets you mark any number of In/Out ranges to export. Nothing auto-plays.
/// [clips] is the folder the clip was opened from (for previous / next clip).
class ClipPage extends StatefulWidget {
  const ClipPage({super.key, required this.clip, this.clips = const []});
  final ClipInfo clip;
  final List<ClipInfo> clips;
  @override
  State<ClipPage> createState() => _ClipPageState();
}

class _ClipPageState extends State<ClipPage> with SingleTickerProviderStateMixin {
  late final ClipIndex _index = ClipIndex.forClip(widget.clip);
  late final ClipMarks _marks = ClipMarks.of(widget.clip);

  // Playback (J/K/L/Space). Rates are frames shown per second; the playhead
  // follows the clock and skips frames the decoder can't keep up with.
  static const List<double> _ladder = [30, 120, 480, 1920];
  Ticker? _ticker;
  Duration _lastTick = Duration.zero;
  int _dir = 0; // -1 reverse, 0 stopped, 1 forward
  int _level = 0;
  double _pos = 0;
  ui.Image? _image;
  int _frame = 0;
  int? _pending; // latest requested frame while a decode is in flight
  bool _busy = false;
  // One black level for the whole session (no flicker while scrubbing): the
  // clip's dark frames, or without them an estimate from the first frame shown.
  late BlackMap? _black = widget.clip.blackMap(widget.clip.width >> 3, widget.clip.height >> 3);
  // Full-resolution view of the paused frame: decoded once the playhead has
  // rested for a moment, shown only while it is still the current frame.
  static const Duration _fullDelay = Duration(milliseconds: 250);
  Timer? _fullTimer;
  ui.Image? _full;
  int _fullFrame = -1;
  bool _fullBusy = false;
  late BlackMap? _blackFull = widget.clip.blackMap(widget.clip.width, widget.clip.height);
  // The edge rows are not shown, as video exports leave them out.
  late final ({int top, int bottom}) _crop = videoCrop(widget.clip.height, full: true);
  String? _error;
  final FocusNode _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _index.addListener(_onIndexed);
    _marks.addListener(_onMarks);
    HardwareKeyboard.instance.addHandler(_onHardwareKey);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _image == null && _index.frameCount > 0) _show(0);
    });
  }

  void _onMarks() {
    if (mounted) setState(() {});
  }

  void _onIndexed() {
    if (!mounted) return;
    setState(() {
      if (_index.error != null) _error = '${_index.error}';
    });
    if (_image == null && _index.frameCount > 0) _show(_frame);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onHardwareKey);
    _ticker?.dispose();
    _fullTimer?.cancel();
    _index.removeListener(_onIndexed);
    _marks.removeListener(_onMarks);
    _image?.dispose();
    _full?.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _show(int g, {bool fromTick = false}) {
    g = g.clamp(0, math.max(_index.frameCount - 1, 0));
    if (!fromTick) _pos = g.toDouble();
    setState(() {
      _frame = g;
      if (_fullFrame != g) {
        _full?.dispose();
        _full = null;
        _fullFrame = -1;
      }
    });
    _scheduleFull();
    if (_busy) {
      _pending = g;
      return;
    }
    _decode(g);
  }

  Future<void> _decode(int g) async {
    final cur = _index.frame(g);
    if (cur == null) return;
    _busy = true;
    try {
      final im = await decodeFrameLl2(cur, _index.after(g), widget.clip.width,
          widget.clip.height,
          matrix: widget.clip.colorMatrix, black: _black);
      _black ??= im.black;
      final img = await toUiImage(im);
      if (!mounted) {
        img.dispose();
        return;
      }
      setState(() {
        _image?.dispose();
        _image = img;
        _error = null;
      });
    } catch (e) {
      if (mounted) setState(() => _error = 'Cannot decode frame $g: $e');
    } finally {
      _busy = false;
      final p = _pending;
      _pending = null;
      if (mounted && p != null && p != g) _decode(p);
    }
  }

  void _scheduleFull() {
    _fullTimer?.cancel();
    _fullTimer = Timer(_fullDelay, _decodeFull);
  }

  Future<void> _decodeFull() async {
    final g = _frame;
    if (!mounted || _dir != 0 || _fullFrame == g || _index.frameCount == 0) return;
    if (_fullBusy) {
      _scheduleFull(); // a decode is still running: look again shortly
      return;
    }
    final cur = _index.frame(g);
    if (cur == null) return;
    _fullBusy = true;
    try {
      final im = await decodeFrameFull(cur, _index.after(g), widget.clip.width,
          widget.clip.height,
          matrix: widget.clip.colorMatrix, black: _blackFull);
      _blackFull ??= im.black;
      if (!mounted || g != _frame || _dir != 0) return; // the playhead moved on
      final img = await toUiImage(im, top: _crop.top, bottom: _crop.bottom);
      if (!mounted || g != _frame) {
        img.dispose();
        return;
      }
      setState(() {
        _full?.dispose();
        _full = img;
        _fullFrame = g;
      });
    } catch (_) {
      // Keep showing the LL2 preview.
    } finally {
      _fullBusy = false;
    }
  }

  // --- marking -------------------------------------------------------------

  void _markIn() {
    _marks.setPendingIn(_frame);
    _focus.requestFocus();
  }

  void _markOut() {
    _focus.requestFocus();
    // No In point yet: start from the first frame. Out before In: swap them.
    final i = _marks.pendingIn ?? 0;
    _marks.addRange(FrameRange(math.min(i, _frame), math.max(i, _frame)));
  }

  // --- filmstrip -----------------------------------------------------------

  /// Chunk the playhead is in, or -1 before anything is indexed.
  int get _chunk {
    var rest = _frame;
    for (var i = 0; i < _index.chunksDone; i++) {
      rest -= _index.chunks[i]!.frames;
      if (rest < 0) return i;
    }
    return -1;
  }

  /// A filmstrip picture was clicked: go there if indexing has got that far,
  /// else look at that chunk on its own.
  void _pickChunk(int i) {
    _stop();
    if (i < _index.chunksDone) {
      var start = 0;
      for (var k = 0; k < i; k++) {
        start += _index.chunks[k]!.frames;
      }
      final inside = math.min(kStripRecord * _index.subFrames, _index.chunks[i]!.frames - 1);
      _show(start + math.max(inside, 0));
      _focus.requestFocus();
    } else {
      showDialog<void>(context: context, builder: (_) => ChunkPeek(clip: widget.clip, chunk: i))
          .then((_) {
        if (mounted) _focus.requestFocus();
      });
    }
  }

  // --- playback ------------------------------------------------------------

  void _tick(Duration elapsed) {
    var dt = (elapsed - _lastTick).inMicroseconds / 1e6;
    _lastTick = elapsed;
    if (dt > 0.1) dt = 0.1; // don't jump after a stall
    final last = math.max(_index.frameCount - 1, 0);
    final step = advancePlayhead(_pos, _dir, _ladder[_level], dt, last);
    _pos = step.pos;
    if (step.ended) _stop();
    final f = _pos.floor();
    if (f != _frame) _show(f, fromTick: true);
  }

  void _play(int dir) {
    if (_index.frameCount == 0) return;
    if (_dir == dir) {
      _level = (_level + 1) % _ladder.length; // 1x → 2x → 3x → 4x → back to 1x
    } else {
      _dir = dir;
      _level = 0;
      _pos = _frame.toDouble();
    }
    _ticker ??= createTicker(_tick);
    if (!_ticker!.isActive) {
      _lastTick = Duration.zero;
      _ticker!.start();
    }
    setState(() {});
  }

  void _stop() {
    _ticker?.stop();
    if (mounted) {
      setState(() {
        _dir = 0;
        _level = 0;
      });
      _scheduleFull();
    }
  }

  String get _playLabel {
    if (_dir == 0) return '';
    final r = _ladder[_level];
    return '${_dir > 0 ? '▶' : '◀'} ${r.round()} fps  ·  ${(r / widget.clip.fps).toStringAsFixed(2)}× real time';
  }

  /// Frames per step: 1, or 10 with Shift, or 1000 with ⌘/Ctrl held.
  int get _stepSize {
    final kb = HardwareKeyboard.instance;
    return kb.isShiftPressed ? 10 : (kb.isMetaPressed || kb.isControlPressed) ? 1000 : 1;
  }

  void _step(int dir) {
    _stop();
    _show(_frame + dir * _stepSize);
  }

  /// Stop = pause and go back to the first frame.
  void _stopAndRewind() {
    _stop();
    _show(0);
  }

  /// The clip [by] places away in the folder (-1 previous, +1 next), or null.
  ClipInfo? _neighbour(int by) {
    final i = widget.clips.indexWhere((c) => c.id == widget.clip.id);
    final j = i + by;
    return i < 0 || j < 0 || j >= widget.clips.length ? null : widget.clips[j];
  }

  void _openNeighbour(int by) {
    final c = _neighbour(by);
    if (c == null) return;
    _stop();
    // Swapped in place, without a page animation: Back still returns to the folder.
    Navigator.of(context).pushReplacement(PageRouteBuilder<void>(
      pageBuilder: (_, _, _) => ClipPage(clip: c, clips: widget.clips),
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration.zero,
    ));
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is! KeyDownEvent && e is! KeyRepeatEvent) return KeyEventResult.ignored;
    final k = e.logicalKey;
    final down = e is KeyDownEvent;
    if (k == LogicalKeyboardKey.arrowRight) {
      _step(1);
    } else if (k == LogicalKeyboardKey.arrowLeft) {
      _step(-1);
    } else if (k == LogicalKeyboardKey.pageDown) {
      _show(_frame + 100);
    } else if (k == LogicalKeyboardKey.pageUp) {
      _show(_frame - 100);
    } else if (k == LogicalKeyboardKey.home) {
      _show(0);
    } else if (k == LogicalKeyboardKey.end) {
      _show(_index.frameCount - 1);
    } else if (down && k == LogicalKeyboardKey.keyI) {
      _markIn();
    } else if (down && k == LogicalKeyboardKey.keyO) {
      _markOut();
    } else if (down && k == LogicalKeyboardKey.space) {
      _dir == 0 ? _play(1) : _stop();
    } else if (down && k == LogicalKeyboardKey.keyK) {
      _stop();
    } else if (down && k == LogicalKeyboardKey.keyL) {
      _play(1);
    } else if (down && k == LogicalKeyboardKey.keyJ) {
      _play(-1);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  // Safety net: if keyboard focus has ended up outside our Focus (for example
  // on an app-bar button), keys would otherwise fall through and beep.
  bool _onHardwareKey(KeyEvent e) {
    if (!mounted || _focus.hasFocus) return false;
    if (ModalRoute.of(context)?.isCurrent != true) return false;
    if (_onKey(_focus, e) != KeyEventResult.handled) return false;
    _focus.requestFocus();
    return true;
  }

  // --- export --------------------------------------------------------------

  Future<void> _export() async {
    await runExportFlow(context, [widget.clip]);
    if (mounted) _focus.requestFocus();
  }

  // --- UI ------------------------------------------------------------------

  /// Transport buttons, same actions as the keys. They never take keyboard
  /// focus, so the keys keep working after a click.
  Widget _transport(int n) {
    final cs = Theme.of(context).colorScheme;
    final prev = _neighbour(-1), next = _neighbour(1);
    Widget b(String tip, IconData icon, VoidCallback? onPressed,
        {bool active = false, bool flip = false, Key? key}) {
      final ic = Icon(icon, size: 26);
      return IconButton(
        key: key,
        tooltip: tip,
        onPressed: onPressed,
        style: active
            ? IconButton.styleFrom(backgroundColor: cs.primaryContainer, foregroundColor: cs.onPrimaryContainer)
            : null,
        icon: flip ? Transform.flip(flipX: true, child: ic) : ic,
      );
    }

    final has = n > 0;
    return ExcludeFocus(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          b(prev == null ? 'No previous clip' : 'Previous clip (${prev.name})', Icons.skip_previous,
              prev == null ? null : () => _openNeighbour(-1), key: const ValueKey('t-prev-clip')),
          const SizedBox(width: 12),
          b('Play backwards (J). Again: faster', Icons.play_arrow, has ? () => _play(-1) : null,
              active: _dir < 0, flip: true, key: const ValueKey('t-reverse')),
          b('Step back (←). Shift 10, ⌘/Ctrl 1000', Icons.chevron_left, has ? () => _step(-1) : null,
              key: const ValueKey('t-back')),
          b('Play (L or Space). Again: faster', Icons.play_arrow, has ? () => _play(1) : null,
              active: _dir > 0, key: const ValueKey('t-play')),
          b('Pause (K or Space)', Icons.pause, has && _dir != 0 ? _stop : null,
              key: const ValueKey('t-pause')),
          b('Stop: pause and return to the first frame', Icons.stop, has ? _stopAndRewind : null,
              key: const ValueKey('t-stop')),
          b('Step forward (→). Shift 10, ⌘/Ctrl 1000', Icons.chevron_right, has ? () => _step(1) : null,
              key: const ValueKey('t-forward')),
          const SizedBox(width: 12),
          b(next == null ? 'No next clip' : 'Next clip (${next.name})', Icons.skip_next,
              next == null ? null : () => _openNeighbour(1), key: const ValueKey('t-next-clip')),
        ],
      ),
    );
  }

  String _t(int frames) => '${(frames / (widget.clip.fps > 0 ? widget.clip.fps : 1)).toStringAsFixed(3)} s';

  @override
  Widget build(BuildContext context) {
    final c = widget.clip;
    final n = _index.frameCount;
    // The camera numbers records; where a record holds several frames, the
    // frame's place in it follows (camera #1234·2).
    final camN = n > 0 ? _index.cameraFrameNumber(_frame) : null;
    final subs = _index.subFrames;
    final camLabel = camN == null
        ? ''
        : '  (camera #$camN${subs > 1 ? '·${_index.frame(_frame)!.sub + 1}' : ''})';
    final pending = _marks.pendingCount;
    final exportable = pending > 0 && _index.complete;
    return Scaffold(
      appBar: AppBar(
        title: Text(c.name),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Tooltip(
              message: pending == 0
                  ? (_marks.exportedCount > 0
                      ? 'All marked ranges are exported (click a range\'s tick to export it again)'
                      : 'Mark ranges with I and O first')
                  : _index.complete
                      ? 'Export marked ranges to a folder'
                      : 'Wait for indexing to finish',
              child: FilledButton.icon(
                onPressed: exportable ? _export : null,
                icon: const Icon(Icons.save_alt),
                label: Text(pending == 0
                    ? 'Export'
                    : 'Export $pending range${pending == 1 ? '' : 's'}'),
              ),
            ),
          ),
        ],
      ),
      body: Focus(
        autofocus: true,
        focusNode: _focus,
        onKeyEvent: _onKey,
        child: Column(
          children: [
            Expanded(
              child: ColoredBox(
                color: Colors.black,
                child: Center(
                  child: _image == null
                      ? Text(_error ?? (n == 0 ? 'Indexing…' : 'Decoding…'))
                      : FrameView(
                          image: _full != null && _fullFrame == _frame ? _full : _image,
                          width: c.width,
                          height: c.height,
                          top: _crop.top,
                          bottom: _crop.bottom),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (c.chunkPaths.length > 1) ...[
                    Filmstrip(clip: c, current: _chunk, onPick: _pickChunk),
                    const SizedBox(height: 4),
                  ],
                  Timeline(
                    frameCount: n,
                    frame: _frame,
                    ranges: _marks.ranges,
                    pendingIn: _marks.pendingIn,
                    onSeek: _show,
                    onRangeChanged: _marks.setRange,
                  ),
                  Center(child: FittedBox(fit: BoxFit.scaleDown, child: _transport(n))),
                  Wrap(
                    spacing: 16,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text('Frame ${n == 0 ? 0 : _frame + 1} / $n$camLabel  ·  '
                          '${_t(_frame)} real time'),
                      OutlinedButton(onPressed: n == 0 ? null : _markIn, child: const Text('I  In')),
                      OutlinedButton(onPressed: n == 0 ? null : _markOut, child: const Text('O  Out')),
                      if (_dir != 0)
                        Text(_playLabel, style: const TextStyle(fontWeight: FontWeight.bold)),
                      Text(_index.complete
                          ? '${c.width}×${c.height} @ ${c.fps.round()} fps · '
                              '${_full != null && _fullFrame == _frame ? 'full resolution' : 'LL2 preview'}'
                          : 'Indexing ${_index.chunksDone}/${c.chunkPaths.length} chunks…'),
                    ],
                  ),
                  if (_error != null && _image != null)
                    Text(_error!, style: const TextStyle(color: Colors.redAccent)),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      if (_marks.pendingIn != null)
                        Chip(label: Text('In ${_marks.pendingIn! + 1} → press O')),
                      for (var i = 0; i < _marks.ranges.length; i++)
                        InputChip(
                          side: BorderSide(color: rangeColor(i)),
                          labelStyle: TextStyle(color: rangeColor(i), fontWeight: FontWeight.bold),
                          deleteIconColor: rangeColor(i),
                          avatar: _marks.ranges[i].exported
                              ? Tooltip(
                                  message: 'Exported. Click to export it again.',
                                  child: GestureDetector(
                                    onTap: () {
                                      _marks.setExported(i, false);
                                      _focus.requestFocus();
                                    },
                                    child: Icon(Icons.check_circle, color: rangeColor(i)),
                                  ),
                                )
                              : null,
                          label: Text('${i + 1}: ${_marks.ranges[i].start + 1} → '
                              '${_marks.ranges[i].end + 1}  '
                              '(${_marks.ranges[i].length} f, ${_t(_marks.ranges[i].length)})'),
                          onPressed: () {
                            _show(_marks.ranges[i].start);
                            _focus.requestFocus();
                          },
                          onDeleted: () => _marks.removeAt(i),
                        ),
                      if (_marks.ranges.isEmpty && _marks.pendingIn == null)
                        Text('I = In, O = Out (as many ranges as you like; drag a range edge on the bar to trim it). Space play/stop, '
                            'L/J play forward/back (press again for faster), K stop. '
                            '←/→ step 1, Shift 10, Page 100, ⌘/Ctrl 1000.',
                            style: Theme.of(context).textTheme.bodySmall),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
