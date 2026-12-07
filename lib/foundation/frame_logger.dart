import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart';
import 'package:venera/foundation/log.dart';

/// Temporary diagnostic helper: records slow frames so that we can tell
/// whether jank comes from the UI thread (build/layout) or the raster thread
/// (image decode/upload).
///
/// This is intentionally temporary and should be removed once the reader
/// performance work is done.
class FrameLogger {
  static bool _installed = false;

  /// Frames slower than this are logged.
  static const int _thresholdMs = 32;

  /// Upper bound of frames logged per session, to keep logs.txt readable.
  static const int _maxEntries = 400;

  static int _count = 0;

  static void install() {
    if (_installed) {
      return;
    }
    _installed = true;
    try {
      SchedulerBinding.instance.addTimingsCallback(_onTimings);
    } catch (e) {
      Log.warning("FrameLogger", "install failed: $e");
    }
  }

  static void _onTimings(List<FrameTiming> timings) {
    if (_count >= _maxEntries) {
      return;
    }
    for (final timing in timings) {
      final build = timing.buildDuration.inMilliseconds;
      final raster = timing.rasterDuration.inMilliseconds;
      final total = timing.totalSpan.inMilliseconds;
      if (build < _thresholdMs && raster < _thresholdMs) {
        continue;
      }
      _count++;
      final busy = (timing.totalSpan - timing.vsyncOverhead);
      final cache = PaintingBinding.instance.imageCache;
      Log.info(
        "FrameLogger",
        "slow frame #$_count "
        "build=${build}ms raster=${raster}ms "
        "total=${total}ms vsync=${timing.vsyncOverhead.inMicroseconds}us "
        "busy=${busy.inMilliseconds}ms "
        "cache=${cache.currentSize} entries/"
        "${(cache.currentSizeBytes / (1024 * 1024)).toStringAsFixed(1)}MB "
        "live=${cache.liveImageCount}",
      );
      if (_count >= _maxEntries) {
        return;
      }
    }
  }
}
