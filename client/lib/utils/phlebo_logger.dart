import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Writes [PHLEBO] debug entries to a persistent log file.
/// File: <Documents>/phlebo_debug.log
/// Each entry is a timestamped line so logs survive app restarts.
class PhleboLogger {
  static IOSink? _sink;
  static String? _filePath;

  static Future<void> _open() async {
    if (_sink != null) return;
    try {
      final dir = await getApplicationDocumentsDirectory();
      _filePath = '${dir.path}/phlebo_debug.log';
      final file = File(_filePath!);
      _sink = file.openWrite(mode: FileMode.append);
      _sink!.writeln('──── session started ${DateTime.now()} ────');
    } catch (e) {
      debugPrint('[PHLEBO-LOG] could not open log file: $e');
    }
  }

  static Future<void> log(String message) async {
    final ts = DateTime.now().toIso8601String();
    final line = '$ts  $message';
    debugPrint('[PHLEBO] $line');
    if (kIsWeb) return; // no file system on web
    await _open();
    _sink?.writeln(line);
    await _sink?.flush();
  }

  /// Returns the path so the user/developer can pull the file.
  static String? get filePath => _filePath;

  static Future<void> close() async {
    await _sink?.flush();
    await _sink?.close();
    _sink = null;
  }
}
