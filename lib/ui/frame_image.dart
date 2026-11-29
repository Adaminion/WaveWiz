// 2026-11-28
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../wave/ll2.dart';

/// Converts decoded RGBA pixels to a GPU image, without the first [top] and
/// the last [bottom] rows.
Future<ui.Image> toUiImage(Ll2Image im, {int top = 0, int bottom = 0}) {
  final c = Completer<ui.Image>();
  final row = im.width * 4;
  // A view, not a copy: the pixels are copied once anyway on their way in.
  final px = top == 0 && bottom == 0
      ? im.rgba
      : Uint8List.sublistView(im.rgba, top * row, (im.height - bottom) * row);
  ui.decodeImageFromPixels(px, im.width, im.height - top - bottom, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

/// A frame of a [width] x [height] clip shown without its edge rows ([top]
/// rows at the top, [bottom] at the bottom), as large as the space allows.
/// [image] is either the whole picture at any size, of which only the part in
/// between is shown, or a picture that already lacks those rows.
class FrameView extends StatelessWidget {
  const FrameView(
      {super.key, required this.image, required this.width, required this.height, this.top = 0, this.bottom = 0});
  final ui.Image? image;
  final int width, height, top, bottom;

  @override
  Widget build(BuildContext context) {
    final cut = top + bottom;
    return AspectRatio(
      aspectRatio: width / (height - cut),
      // The box has the shape of the picture without its edge rows. A picture
      // that has them is taller than the box: fitWidth lets it overflow, and
      // the alignment splits what is left out between top and bottom.
      child: RawImage(
          image: image,
          fit: BoxFit.fitWidth,
          alignment: Alignment(0, cut == 0 ? 0 : 2 * top / cut - 1),
          filterQuality: FilterQuality.medium),
    );
  }
}

/// Limits how many thumbnails decode at once so browsing a big card stays smooth.
class ThumbnailService {
  ThumbnailService._();
  static final ThumbnailService instance = ThumbnailService._();

  final Map<String, Future<ui.Image?>> _cache = {};
  int _running = 0;
  final List<void Function()> _queue = [];
  static const int _maxParallel = 2;

  Future<ui.Image?> thumbnail(String clipId, String firstChunk, int w, int h, List<double> matrix,
          {String? kwiPath}) =>
      // Keyed by clip id too: the camera reuses folder names (c0000, …) after a
      // format or a new shoot, so the path alone would show an older picture.
      _cache.putIfAbsent('$clipId|$firstChunk', () => _run(firstChunk, w, h, matrix, kwiPath));

  Future<ui.Image?> _run(String chunk, int w, int h, List<double> matrix, String? kwiPath) {
    final c = Completer<ui.Image?>();
    void go() async {
      _running++;
      try {
        c.complete(await toUiImage(await decodeThumbnail(chunk, w, h, matrix, kwiPath: kwiPath)));
      } catch (_) {
        c.complete(null); // unreadable clip: show a placeholder, never crash
      } finally {
        _running--;
        if (_queue.isNotEmpty) _queue.removeAt(0)();
      }
    }

    if (_running < _maxParallel) {
      go();
    } else {
      _queue.add(go);
    }
    return c.future;
  }
}
