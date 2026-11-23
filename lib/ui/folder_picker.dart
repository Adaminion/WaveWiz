// 2026-11-23
// Chooser for an export destination folder. On macOS the app's own panel is
// used (macos/Runner/MainFlutterWindow.swift) because the file_picker
// plugin's folder panel has no New Folder button; elsewhere, or if that panel
// is unavailable, the plugin's (Windows and Linux choosers can already make
// folders).
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';

const MethodChannel _channel = MethodChannel('wavewiz/folders');

/// Asks for a folder to export into, offering to create a new one. Returns
/// its path, or null if the user cancelled.
Future<String?> pickDestinationFolder({required String title, String? initialDirectory}) async {
  if (Platform.isMacOS) {
    try {
      return await _channel.invokeMethod<String>('pickFolder', {
        'title': title,
        'initialDirectory': initialDirectory,
      });
    } on MissingPluginException {
      // Fall back to the plugin's panel below.
    } on PlatformException {
      // Same.
    }
  }
  final uri = await FilePicker.pickDirectory(
    dialogTitle: title,
    initialDirectory: initialDirectory,
  );
  return uri?.toFilePath();
}
