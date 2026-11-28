// 2026-11-27
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../wave/offload.dart';

/// Shows copy progress for [plan] into [dest]. The user dismisses it with
/// Cancel (while running) or Close (when done). With [autoClose] it closes
/// itself as soon as everything is written (another step follows, so there is
/// nothing to stop for); a failed or cancelled copy still waits for Close.
/// Returns true if everything was written without error.
Future<bool> showExportDialog(
    BuildContext context, OffloadPlan plan, String dest, {bool autoClose = false}) async {
  return (await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _ExportDialog(plan: plan, dest: dest, autoClose: autoClose),
  )) ?? false;
}

/// "42 s", "3 min 05 s" or "1 h 02 min".
String fmtDuration(num seconds) {
  final s = seconds.round();
  if (s < 60) return '$s s';
  if (s < 3600) return '${s ~/ 60} min ${(s % 60).toString().padLeft(2, '0')} s';
  return '${s ~/ 3600} h ${((s % 3600) ~/ 60).toString().padLeft(2, '0')} min';
}

/// Elapsed time and a rough estimate of what is left, from progress so far.
String fmtElapsedEta(double elapsed, double fraction, bool running) {
  final eta = running && elapsed > 3 && fraction > 0.01 && fraction < 1
      ? '  ·  about ${fmtDuration(elapsed * (1 - fraction) / fraction)} left'
      : '';
  return 'Elapsed ${fmtDuration(elapsed)}$eta';
}

String fmtBytes(num b) => b >= 1e9
    ? '${(b / 1e9).toStringAsFixed(2)} GB'
    : '${(b / 1e6).toStringAsFixed(1)} MB';

class _ExportDialog extends StatefulWidget {
  const _ExportDialog({required this.plan, required this.dest, required this.autoClose});
  final OffloadPlan plan;
  final String dest;
  final bool autoClose;
  @override
  State<_ExportDialog> createState() => _ExportDialogState();
}

class _ExportDialogState extends State<_ExportDialog> {
  late final OffloadJob _job;
  final Stopwatch _clock = Stopwatch()..start();
  late final Timer _tick;
  bool _closed = false; // popped itself (autoClose)

  @override
  void initState() {
    super.initState();
    _job = OffloadJob.start(widget.plan, widget.dest, () {
      if (!mounted) return;
      if (widget.autoClose && !_closed && _job.finished && _job.error == null && !_job.cancelled) {
        _closed = true;
        Navigator.of(context).pop(true);
        return;
      }
      setState(() {});
    });
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_job.finished) _clock.stop();
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick.cancel();
    if (!_job.finished) _job.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final total = widget.plan.totalBytes;
    final frac = total == 0 ? 1.0 : _job.doneBytes / total;
    final ok = _job.finished && _job.error == null && !_job.cancelled;
    final secs = _clock.elapsedMilliseconds / 1000;
    final rate = secs > 0.5 ? _job.doneBytes / secs : 0;
    return AlertDialog(
      title: Text(ok
          ? 'Offload complete'
          : _job.error != null
              ? 'Offload failed'
              : _job.cancelled
                  ? 'Offload cancelled'
                  : 'Offloading…'),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            LinearProgressIndicator(value: _job.finished && !ok ? null : frac),
            const SizedBox(height: 8),
            Text('${fmtBytes(_job.doneBytes)} of ${fmtBytes(total)}'
                '${rate > 0 ? '  ·  ${fmtBytes(rate)}/s' : ''}'),
            Text(fmtElapsedEta(secs, frac, !_job.finished)),
            const SizedBox(height: 8),
            for (final o in _job.outputs) Text('✓ $o', style: Theme.of(context).textTheme.bodySmall),
            if (_job.error != null)
              Text(_job.error!, style: const TextStyle(color: Colors.redAccent)),
            if (_job.cancelled)
              const Text('Folders already written are left in place.'),
          ],
        ),
      ),
      actions: [
        if (ok && Platform.isMacOS)
          TextButton(
            onPressed: () => Process.run('open', [widget.dest]),
            child: const Text('Show in Finder'),
          ),
        TextButton(
          onPressed: () {
            if (!_job.finished) _job.cancel();
            Navigator.of(context).pop(ok);
          },
          child: Text(_job.finished ? 'Close' : 'Cancel'),
        ),
      ],
    );
  }
}
