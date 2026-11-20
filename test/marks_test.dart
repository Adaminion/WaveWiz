// 2026-11-19
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wavewiz/app_store.dart';
import 'package:wavewiz/wave/ranges.dart';

void main() {
  test('exported ranges are remembered, skipped, and reset by editing', () {
    final dir = Directory.systemTemp.createTempSync('wavewiz_marks');
    try {
      AppStore.initAt(dir.path);
      final m = ClipMarks.forClip('marks-test-clip', 'c1');
      m.addRange(const FrameRange(10, 20));
      m.addRange(const FrameRange(30, 40));
      m.addRange(const FrameRange(35, 50)); // overlaps the second: merges with it
      expect(m.pendingCount, 2);

      // Exporting the merged ranges flags every range inside them.
      m.markExported(mergeRanges(m.ranges));
      expect(m.pendingCount, 0);
      expect(m.exportedCount, 3);

      // Survives a restart.
      AppStore.initAt(dir.path);
      final s = AppStore.loadMarks('marks-test-clip');
      expect([for (final r in s.ranges) r.exported], [true, true, true]);

      // Old files without the flag load as not exported.
      expect(const FrameRange(1, 2).exported, isFalse);

      // Trimming a range makes it exportable again; the others stay exported.
      m.setRange(0, const FrameRange(10, 18));
      expect(m.ranges[0].exported, isFalse);
      expect(m.pendingCount, 1);
      expect(m.exportedCount, 2);

      // The tick on a chip clears the flag explicitly.
      m.setExported(1, false);
      expect(m.pendingCount, 2);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });
}
