import 'dart:convert';

import 'package:flutter/painting.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/utils/io.dart';

/// Captures a diagnostic snapshot (performance counters + in-memory logs) and
/// lets the user save it as a text file, so it can be shared back for analysis.
///
/// Used by the "Capture Log" action in the reader. The frame timings recorded
/// by `FrameLogger` are already part of the log buffer, so the exported file
/// contains the slow frames right before the user pressed the button.
Future<bool> capturePerfLog({String source = "user"}) async {
  final now = DateTime.now();
  final cache = PaintingBinding.instance.imageCache;

  // Write a marker into the log first so the file contains an explicit point
  // in time that the user considered "laggy".
  Log.info(
    "PerfCapture",
    "=== user captured a log (source=$source) ===",
  );

  final buffer = StringBuffer();
  buffer.writeln("=== Venera diagnostic snapshot ===");
  buffer.writeln("time: ${now.toIso8601String()}");
  buffer.writeln("source: $source");
  buffer.writeln(
    "platform: isOhos=${App.isOhos} isAndroid=${App.isAndroid} "
    "isIOS=${App.isIOS} isDesktop=${App.isDesktop}",
  );
  buffer.writeln(
    "imageCache: entries=${cache.currentSize} "
    "bytes=${cache.currentSizeBytes} "
    "(${(cache.currentSizeBytes / (1024 * 1024)).toStringAsFixed(1)}MB) "
    "liveImages=${cache.liveImageCount} "
    "maxBytes=${(cache.maximumSizeBytes / (1024 * 1024)).toStringAsFixed(0)}MB "
    "maxEntries=${cache.maximumSize}",
  );
  buffer.writeln("");
  buffer.write(Log().toString());

  final filename = "venera_logs_${_stamp(now)}.txt";
  try {
    return await saveFile(
      data: utf8.encode(buffer.toString()),
      filename: filename,
    );
  } catch (e, s) {
    Log.error("PerfCapture", e, s);
    return false;
  }
}

String _stamp(DateTime time) {
  String two(int value) => value.toString().padLeft(2, "0");
  return "${time.year}${two(time.month)}${two(time.day)}_"
      "${two(time.hour)}${two(time.minute)}${two(time.second)}";
}
