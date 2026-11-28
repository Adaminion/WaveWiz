// 2026-11-27
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../app_store.dart';
import '../wave/kwi.dart';
import '../wave/ranges.dart';
import 'clip_page.dart';
import 'export_dialog.dart';
import 'export_flow.dart';
import 'frame_image.dart';

class BrowserPage extends StatefulWidget {
  const BrowserPage({super.key});
  @override
  State<BrowserPage> createState() => _BrowserPageState();
}

class _BrowserPageState extends State<BrowserPage> {
  String? _folder;
  List<ClipInfo> _clips = [];
  bool _loading = false;

  Future<void> _open() async {
    // Marks are kept on disk, but this page only shows the open folder's, so
    // warn before switching away from clips that have some.
    var n = 0, clipsWith = 0;
    for (final c in _clips) {
      final m = ClipMarks.forClip(c.id, c.name).pendingCount;
      n += m;
      if (m > 0) clipsWith++;
    }
    if (n > 0) {
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Open another folder?'),
          content: Text(
              'This folder has $n marked range${n == 1 ? '' : 's'} in $clipsWith '
              'clip${clipsWith == 1 ? '' : 's'} that haven\'t been exported.\n\n'
              'The marks are saved and will be back when you open this folder '
              'again, but they won\'t be included in "Export all marked" for '
              'the new folder.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Open another folder')),
          ],
        ),
      );
      if (go != true || !mounted) return;
    }
    final uri = await FilePicker.pickDirectory(
      dialogTitle: 'Open Wave footage folder',
      initialDirectory: AppStore.lastOpenFolder,
    );
    if (uri == null) return;
    final path = uri.toFilePath();
    AppStore.lastOpenFolder = path;
    setState(() {
      _folder = path;
      _loading = true;
    });
    final clips = await Future(() => ClipInfo.findClips(path));
    if (!mounted) return;
    setState(() {
      _clips = clips;
      _loading = false;
    });
  }

  Future<void> _clearMarks(int n, int clipsWith) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clear all marks?'),
        content: Text(
            'This removes $n marked range${n == 1 ? '' : 's'} in $clipsWith '
            'clip${clipsWith == 1 ? '' : 's'} of this folder (exported or not). '
            'Footage files and exported files are not touched.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Clear marks')),
        ],
      ),
    );
    if (ok != true) return;
    for (final c in _clips) {
      ClipMarks.forClip(c.id, c.name).clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_folder ?? 'WaveWiz'),
        actions: [
          IconButton(
            tooltip: 'About / licences',
            icon: const Icon(Icons.info_outline),
            onPressed: () =>
                showLicensePage(context: context, applicationName: 'WaveWiz'),
          ),
          if (_clips.isNotEmpty)
            ListenableBuilder(
              listenable: Listenable.merge([
                for (final c in _clips) ClipMarks.forClip(c.id, c.name),
              ]),
              builder: (context, _) {
                var n = 0, clipsWith = 0, all = 0, clipsAll = 0;
                for (final c in _clips) {
                  final marks = ClipMarks.forClip(c.id, c.name);
                  final m = marks.pendingCount;
                  n += m;
                  if (m > 0) clipsWith++;
                  all += marks.ranges.length;
                  if (marks.ranges.isNotEmpty) clipsAll++;
                }
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Row(
                    children: [
                      IconButton(
                        tooltip: 'Clear all marks in this folder',
                        onPressed: all == 0 ? null : () => _clearMarks(all, clipsAll),
                        icon: const Icon(Icons.layers_clear),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: n == 0
                            ? null
                            : () => runExportFlow(context, _clips),
                        icon: const Icon(Icons.save_alt),
                        label: Text(
                          n == 0
                              ? (all == 0 ? 'Export all marked' : 'All marked ranges exported')
                              : 'Export all marked ($n from $clipsWith clip${clipsWith == 1 ? '' : 's'})',
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton.icon(
              onPressed: _open,
              icon: const Icon(Icons.folder_open),
              label: const Text('Open folder'),
            ),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _clips.isEmpty
          ? Center(
              child: Text(
                _folder == null
                    ? 'Open a folder of Wave clips (or a single clip folder).'
                    : 'No Wave clips found in this folder.',
              ),
            )
          : GridView.builder(
              padding: const EdgeInsets.all(16),
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 300,
                mainAxisSpacing: 16,
                crossAxisSpacing: 16,
                childAspectRatio: 1.25,
              ),
              itemCount: _clips.length,
              itemBuilder: (_, i) => ClipCard(clip: _clips[i], clips: _clips),
            ),
    );
  }
}

/// One clip in the folder grid: thumbnail with the clip's size on it (bottom
/// left, always readable whatever the card width) and the number of marked
/// ranges (top right); name and shooting details underneath.
class ClipCard extends StatelessWidget {
  const ClipCard({super.key, required this.clip, this.clips = const []});
  final ClipInfo clip;

  /// The folder's clips, handed to the clip page for previous / next clip.
  final List<ClipInfo> clips;

  @override
  Widget build(BuildContext context) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () =>
            Navigator.of(context)
                .push(MaterialPageRoute(builder: (_) => ClipPage(clip: clip, clips: clips))),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ColoredBox(
                    color: Colors.black,
                    child: FutureBuilder<ui.Image?>(
                      future: ThumbnailService.instance.thumbnail(
                        clip.id,
                        clip.chunkPaths.first,
                        clip.width,
                        clip.height,
                        clip.colorMatrix,
                        kwiPath: clip.kwiPath,
                      ),
                      builder: (_, s) {
                        if (s.connectionState != ConnectionState.done) {
                          return const Center(
                            child: SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          );
                        }
                        if (s.data == null) {
                          return const Center(
                            child: Icon(Icons.broken_image_outlined),
                          );
                        }
                        return RawImage(
                          image: s.data,
                          fit: BoxFit.contain,
                          filterQuality: FilterQuality.medium,
                        );
                      },
                    ),
                  ),
                  Positioned(
                    top: 6,
                    right: 6,
                    child: ListenableBuilder(
                      listenable: ClipMarks.forClip(clip.id, clip.name),
                      builder: (context, _) {
                        final marks = ClipMarks.forClip(clip.id, clip.name);
                        final n = marks.pendingCount;
                        final done = marks.exportedCount;
                        if (n == 0 && done == 0) return const SizedBox.shrink();
                        if (n == 0) {
                          return Tooltip(
                            message: '$done range${done == 1 ? '' : 's'} exported',
                            child: const CircleAvatar(
                              radius: 13,
                              backgroundColor: Colors.green,
                              foregroundColor: Colors.white,
                              child: Icon(Icons.check, size: 16),
                            ),
                          );
                        }
                        return Tooltip(
                          message: '$n range${n == 1 ? '' : 's'} marked for export'
                              '${done > 0 ? ', $done already exported' : ''}',
                          child: CircleAvatar(
                            radius: 13,
                            backgroundColor: Theme.of(context)
                                .colorScheme
                                .tertiary,
                            foregroundColor: Theme.of(context)
                                .colorScheme
                                .onTertiary,
                            child: Text(
                              '$n',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  Positioned(
                    left: 6,
                    bottom: 6,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.72),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                        child: Text(
                          fmtBytes(clip.totalBytes),
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    clip.name,
                    style: Theme.of(context).textTheme.titleSmall,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  // Separate pieces that wrap onto a second line on a narrow
                  // card instead of being cut off.
                  Wrap(
                    spacing: 10,
                    children: [
                      for (final t in [
                        '${clip.width}×${clip.height}',
                        '${clip.fps.round()} fps',
                        '${clip.shutterAngle.round()}°',
                      ])
                        Text(t, style: Theme.of(context).textTheme.bodySmall),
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
