// 2026-11-28
import 'package:flutter/foundation.dart';

import '../app_store.dart';
import 'kwi.dart';

/// An inclusive range of frames (global frame indices within a clip).
class FrameRange {
  const FrameRange(this.start, this.end, {this.exported = false});
  final int start;
  final int end;

  /// True once this exact range has been exported; editing the range clears it.
  final bool exported;
  int get length => end - start + 1;
}

/// Sorts and merges overlapping or adjacent ranges.
List<FrameRange> mergeRanges(Iterable<FrameRange> input) {
  final r = input.toList()..sort((a, b) => a.start.compareTo(b.start));
  final out = <FrameRange>[];
  for (final x in r) {
    if (out.isNotEmpty && x.start <= out.last.end + 1) {
      final l = out.removeLast();
      out.add(FrameRange(l.start, x.end > l.end ? x.end : l.end));
    } else {
      out.add(x);
    }
  }
  return out;
}

/// In/out marks for one clip: any number of ranges, plus an open in-point.
/// Saved to disk on every change.
class ClipMarks extends ChangeNotifier {
  ClipMarks._(this.id, this.name, int Function()? framesPerRecord) {
    final s = AppStore.loadMarks(id, framesPerRecord: framesPerRecord);
    _ranges.addAll(s.ranges);
    _pendingIn = s.pendingIn;
  }

  final String id;
  final String name;
  final List<FrameRange> _ranges = [];
  int? _pendingIn;

  List<FrameRange> get ranges => List.unmodifiable(_ranges);
  int? get pendingIn => _pendingIn;

  /// Number of clips the next export will make: ranges not yet exported,
  /// overlaps merged.
  int get pendingCount => mergeRanges(_ranges.where((r) => !r.exported)).length;

  /// Ranges that have been exported.
  int get exportedCount => _ranges.where((r) => r.exported).length;

  void setPendingIn(int? f) {
    _pendingIn = f;
    _changed();
  }

  void addRange(FrameRange r) {
    _ranges.add(r);
    _pendingIn = null;
    _changed();
  }

  /// Replaces range [i]; the new range counts as not exported.
  void setRange(int i, FrameRange r) {
    _ranges[i] = FrameRange(r.start, r.end);
    _changed();
  }

  /// Flags range [i] as exported (or not, to export it again).
  void setExported(int i, bool v) {
    final r = _ranges[i];
    _ranges[i] = FrameRange(r.start, r.end, exported: v);
    _changed();
  }

  /// Flags every not-yet-exported range inside one of [done] as exported.
  void markExported(Iterable<FrameRange> done) {
    for (var i = 0; i < _ranges.length; i++) {
      final r = _ranges[i];
      if (!r.exported && done.any((d) => r.start >= d.start && r.end <= d.end)) {
        _ranges[i] = FrameRange(r.start, r.end, exported: true);
      }
    }
    _changed();
  }

  /// Removes every range and the open in-point.
  void clear() {
    _ranges.clear();
    _pendingIn = null;
    _changed();
  }

  void removeAt(int i) {
    _ranges.removeAt(i);
    _changed();
  }

  void _changed() {
    AppStore.saveMarks(id, name, _ranges, _pendingIn);
    notifyListeners();
  }

  static final Map<String, ClipMarks> _byClip = {};

  /// The marks of the clip with identity [id]. [framesPerRecord] converts
  /// marks saved by versions that counted records (see AppStore.loadMarks).
  static ClipMarks forClip(String id, String name, {int Function()? framesPerRecord}) =>
      _byClip.putIfAbsent(id, () => ClipMarks._(id, name, framesPerRecord));

  /// The marks of [clip].
  static ClipMarks of(ClipInfo clip) =>
      forClip(clip.id, clip.name, framesPerRecord: () => clip.subFrames);
}
