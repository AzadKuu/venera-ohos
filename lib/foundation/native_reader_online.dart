import 'dart:async';

import 'package:flutter/services.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/history.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/network/images.dart';
import 'package:venera/pages/settings/settings_page.dart';

/// 鸿蒙原生阅读器（在线漫画）Dart 侧封装。
///
/// 在线漫画的取图 URL/请求头由 JS 源在 Dart 侧算出来，ArkTS 无法复刻，
/// 因此采用「Dart 取字节 → ArkTS 渲染」：ArkTS 页面通过 getImage 反向调用
/// Dart，Dart 用 ImageDownloader.loadComicImage 拿到字节后原样返回，
/// ArkTS 落盘到 cacheDir 再交给 ImageKnife 以本地文件加载。
///
/// 仅在鸿蒙平台可用；其他平台 [isAvailable] 返回 false。
class NativeReaderOnline {
  static const _channel = MethodChannel('venera/native_reader_online');

  /// 是否可用：鸿蒙平台且设置开关开启。
  static bool get isAvailable =>
      App.isOhos && appdata.settings['useNativeReaderForOnline'] == true;

  /// 打开原生阅读器（在线漫画）。
  ///
  /// [imageKeys] 当前章节的图片 key 列表（ArkTS 只关心数量，key 留在 Dart 侧）。
  /// [chapters] 章节标题列表（用于章节边界判断与展示）。
  /// [chapter] 当前章节号（1-based）。
  /// [history] 阅读历史实例，翻页进度通过 onProgress 写回它。
  ///
  /// 返回 true 表示成功打开，false 表示失败或平台不支持（调用方回退到 Flutter 阅读器）。
  static Future<bool> openOnline({
    required String sourceKey,
    required String cid,
    required String eid,
    required String name,
    required List<String> imageKeys,
    required int initialPage,
    required List<String> chapters,
    required int chapter,
    required Map<String, String>? extra,
    History? history,
    String readerMode = 'galleryLeftToRight',
    bool limitImageWidth = true,
    bool replace = false,
    Future<void> Function(int chapter)? onChapterChange,
  }) async {
    if (!App.isOhos) {
      Log.warning("NativeReaderOnline", "not available on this platform");
      return false;
    }
    if (imageKeys.isEmpty) {
      Log.warning("NativeReaderOnline", "no images to show");
      return false;
    }
    // 拷贝，避免被上层清空。
    final keys = imageKeys.toList();
    try {
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'getImage') {
          final args = call.arguments;
          if (args is Map) {
            final index = args['index'];
            if (index is int && index >= 0 && index < keys.length) {
              try {
                return await _loadImageBytes(keys[index], sourceKey, cid, eid);
              } catch (e) {
                throw PlatformException(code: 'IMAGE_FAILED', message: '$e');
              }
            }
          }
          throw PlatformException(
            code: 'IMAGE_FAILED',
            message: 'invalid image index',
          );
        } else if (call.method == 'onProgress') {
          final args = call.arguments;
          if (args is Map) {
            final page = args['page'];
            final chapter = args['chapter'];
            if (page is int && history != null) {
              if (chapter is int) {
                history.ep = chapter;
              }
              history.page = page;
              unawaited(HistoryManager().addHistoryAsync(history));
            }
          }
        } else if (call.method == 'onChapterChange') {
          final args = call.arguments;
          if (args is Map) {
            final chapter = args['chapter'];
            if (chapter is int) {
              Log.info("NativeReaderOnline", "chapter change: $chapter");
              await onChapterChange?.call(chapter);
            }
          }
          return true;
        } else if (call.method == 'openSettings') {
          // ArkTS 顶部栏的「设置」按钮：打开 Flutter 阅读设置页。
          await App.rootContext.to(
            () => ReaderSettingsPage(comicId: cid, comicSource: sourceKey),
          );
          return true;
        }
        return null;
      });
      final result = await _channel.invokeMethod<bool>('open', {
        'name': name,
        'initialPage': initialPage,
        'chapter': chapter,
        'chapters': chapters,
        'total': keys.length,
        'extra': extra,
        'readerMode': readerMode,
        'limitImageWidth': limitImageWidth,
        'replace': replace,
      });
      Log.info("NativeReaderOnline", "open result: $result");
      return result ?? false;
    } catch (e) {
      Log.error("NativeReaderOnline", "open failed: $e");
      return false;
    }
  }

  /// 拉取单张漫画图片，返回最终字节。
  static Future<Uint8List> _loadImageBytes(
    String imageKey,
    String sourceKey,
    String cid,
    String eid,
  ) async {
    await for (final event in ImageDownloader.loadComicImage(
      imageKey,
      sourceKey,
      cid,
      eid,
    )) {
      if (event.imageBytes != null) {
        return event.imageBytes!;
      }
    }
    throw Exception('Empty image');
  }
}
