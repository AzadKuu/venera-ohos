import 'dart:async';

import 'package:flutter/services.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/pages/settings/settings_page.dart';

/// 鸿蒙原生阅读器（ArkTS + @ohos/imageknifepro + AI 超分）Dart 侧封装。
///
/// 通过 venera/native_reader MethodChannel 通知鸿蒙侧打开 NativeReader.ets 页面。
/// 仅在鸿蒙平台可用；其他平台 [isAvailable] 返回 false。
///
/// 设计：Flutter 侧负责收集图片路径列表（LocalManager.getImages），
/// 通过 channel 传递给鸿蒙侧，鸿蒙侧用 ImageKnifeComponent 显示图片，
/// AI 超分在 ArkTS 侧直接执行（AiSuperResolutionHelper），不经过 Flutter。
class NativeReader {
  static const _channel = MethodChannel('venera/native_reader');

  /// 是否可用：鸿蒙平台且设置开关开启。
  static bool get isAvailable =>
      App.isOhos && appdata.settings['useNativeReaderForLocal'] == true;

  /// 打开原生阅读器。
  ///
  /// [images] 图片路径列表（file:// 格式或绝对路径）。
  /// [initialPage] 初始页码（0-based）。
  /// [chapter] 章节号（1-based）。
  /// [totalChapters] 总章节数（用于切章边界判断）。
  /// [canPrev] 是否存在上一话。
  /// [canNext] 是否存在下一话。
  /// [replace] 是否替换当前原生阅读器页面（切章时置 true，避免路由栈无限增长）。
  /// [title] 漫画标题（显示在顶部栏）。
  /// [enableAiSuperResolution] 是否启用 AI 超分。
  /// [onProgress] 翻页回调，参数为当前页码（1-based，图片在 images 中的真实序号 + 1）。
  /// [onChapterChange] 切章回调，参数为 delta（+1 下一话 / -1 上一话）。
  ///
  /// 返回 true 表示成功打开，false 表示失败或平台不支持。
  static Future<bool> open({
    required List<String> images,
    int initialPage = 0,
    int chapter = 1,
    int totalChapters = 1,
    bool canPrev = false,
    bool canNext = false,
    bool replace = false,
    String title = '',
    bool enableAiSuperResolution = false,
    String readerMode = 'galleryLeftToRight',
    bool limitImageWidth = true,
    String comicId = '',
    String comicSource = 'local',
    void Function(int page)? onProgress,
    Future<void> Function(int delta)? onChapterChange,
  }) async {
    if (!App.isOhos) {
      Log.warning("NativeReader", "not available on this platform");
      return false;
    }
    if (images.isEmpty) {
      Log.warning("NativeReader", "no images to show");
      return false;
    }
    try {
      // 注册反向回调：ArkTS 翻页/退出时通过 onProgress 上报当前页码（1-based），
      // 在末页/首页继续翻页时通过 onChapterChange 上报切章请求（delta = ±1）。
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'onProgress') {
          final args = call.arguments;
          if (args is Map) {
            final page = args['page'];
            if (page is int) {
              onProgress?.call(page);
            }
          }
        } else if (call.method == 'onChapterChange') {
          final args = call.arguments;
          if (args is Map) {
            final delta = args['delta'];
            if (delta is int) {
              unawaited(onChapterChange?.call(delta));
            }
          }
        } else if (call.method == 'openSettings') {
          // ArkTS 顶部栏的「设置」按钮：打开 Flutter 阅读设置页。
          await App.rootContext.to(
            () => ReaderSettingsPage(
              comicId: comicId.isEmpty ? null : comicId,
              comicSource: comicSource,
            ),
          );
        }
        return null;
      });
      final result = await _channel.invokeMethod<bool>('open', {
        'images': images,
        'initialPage': initialPage,
        'chapter': chapter,
        'totalChapters': totalChapters,
        'canPrev': canPrev,
        'canNext': canNext,
        'replace': replace,
        'title': title,
        'enableAiSuperResolution': enableAiSuperResolution,
        'readerMode': readerMode,
        'limitImageWidth': limitImageWidth,
      });
      Log.info("NativeReader", "open result: $result");
      return result ?? false;
    } catch (e) {
      Log.error("NativeReader", "open failed: $e");
      return false;
    }
  }
}
