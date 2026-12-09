import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';
import 'package:video_thumbnail/video_thumbnail.dart';

import 'media_server_client.dart';

/// 视频探测结果。
class ProbeOutcome {
  /// 是否可以正常播放。
  final bool playable;

  /// 不可播放时的原因（直接展示给用户）。
  final String? error;

  const ProbeOutcome.playable()
      : playable = true,
        error = null;

  const ProbeOutcome.failed(this.error) : playable = false;
}

/// 视频探测与截帧。
///
/// 「能否播放」比「是否下载完成」更适合作为拦截依据：它不依赖下载任务列表，
/// 同时把格式不支持、文件损坏、NAS 无响应这些异常一并挡在播放页之外。
///
/// 判定方式：初始化 → 跳到 [ratio] 处 → 静音播放一小段。
/// 未下载完成的文件通常头部完整（能初始化），但跳到中间位置会读不到数据，
/// 于是这里就能把它和「正常视频」区分开。
class VideoProbe {
  /// 默认截取 20% 进度处的画面作为封面。
  static const double defaultRatio = 0.2;

  /// 缓存文件名前缀。改为平台原生抽帧后递增，让旧的黑帧缓存全部失效。
  static const String _cachePrefix = 'vframe_v2_';

  static Directory? _cacheDir;

  // ---------------------------------------------------------------------------
  // 可播放性探测
  // ---------------------------------------------------------------------------

  /// 探测视频能否播放。
  ///
  /// 只做校验，不截帧（截帧需要把画面渲染到屏幕上），所以可以安全地在
  /// 文件列表、详情页的点击入口里调用。
  static Future<ProbeOutcome> check(
    VideoItem item, {
    double ratio = defaultRatio,
    Duration initTimeout = const Duration(seconds: 15),
    Duration seekTimeout = const Duration(seconds: 20),
  }) async {
    if (item.streamUrl.isEmpty) {
      return const ProbeOutcome.failed('视频地址为空');
    }
    final controller = VideoPlayerController.networkUrl(
      Uri.parse(item.streamUrl),
      httpHeaders: item.headers,
    );
    try {
      await controller.initialize().timeout(initTimeout);
      final total = controller.value.duration;
      // 跳到中间位置：未下载完成的文件在这里读不到数据，会抛错或超时。
      if (total.inMilliseconds > 2000) {
        final target = Duration(milliseconds: (total.inMilliseconds * ratio).round());
        await controller.seekTo(target).timeout(seekTimeout);
      }
      // 静音播一小段，确认解码链路真的能出画面（同时不会出声）。
      await controller.setVolume(0);
      await controller.play();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      if (!controller.value.isPlaying) {
        return const ProbeOutcome.failed('视频无法开始播放');
      }
      await controller.pause();
      return const ProbeOutcome.playable();
    } on TimeoutException {
      return const ProbeOutcome.failed('读取超时，文件可能尚未下载完成');
    } catch (e) {
      return ProbeOutcome.failed(friendlyError(e));
    } finally {
      // dispose 可能抛错（控制器已释放），吞掉以免影响调用方。
      try {
        await controller.dispose();
      } catch (_) {}
    }
  }

  /// 把播放器抛出的底层异常翻译成用户看得懂的话。
  static String friendlyError(Object e) {
    final raw = '$e';
    final lower = raw.toLowerCase();
    if (lower.contains('exceeds_capabilities') ||
        lower.contains('mediacodec') ||
        lower.contains('decoder')) {
      return '设备不支持该视频的编码格式';
    }
    if (lower.contains('source error') ||
        lower.contains('404') ||
        lower.contains('403') ||
        lower.contains('http')) {
      return '无法读取视频文件，可能尚未下载完成或已被移动';
    }
    if (lower.contains('format') || lower.contains('source')) {
      return '视频文件不完整或格式无法识别';
    }
    return '视频无法播放（$raw）';
  }

  // ---------------------------------------------------------------------------
  // 截帧与缓存
  // ---------------------------------------------------------------------------

  /// 把 [boundaryKey] 指向的 [RepaintBoundary] 当前画面截成 PNG。
  ///
  /// 必须在该组件已经渲染出画面之后调用（首帧之后）。
  static Future<Uint8List?> capture(GlobalKey boundaryKey) async {
    try {
      final boundary = boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) return null;
      // 像素比取 1，避免按屏幕密度截出超大图（只用来当封面 / 文件图标）。
      final image = await boundary.toImage(pixelRatio: 1);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      return data?.buffer.asUint8List();
    } catch (_) {
      return null;
    }
  }

  /// 抽取指定毫秒处的帧（[extractFrameAt] 的精确时间版本）。
  ///
  /// video_thumbnail 的 timeMs 需要真实时长才能定位 20%，这里先用
  /// video_player 读一次元数据拿到时长（只读头，不渲染，很快），再抽帧。
  static Future<Uint8List?> extractFrameAt(
    VideoItem item, {
    double ratio = defaultRatio,
    int maxWidth = 640,
    Map<String, String>? headers,
  }) async {
    if (item.streamUrl.isEmpty) return null;
    final requestHeaders = headers ?? item.headers;
    final durationMs = await _probeDurationMs(item, headers: requestHeaders);
    if (durationMs <= 0) return null;
    final base = (durationMs * ratio).round();
    // 转场可能是纯黑，依次尝试邻近时间点。
    final offsets = <int>[0, (durationMs * 0.07).round(), -(durationMs * 0.06).round(),
      (durationMs * 0.15).round(), -(durationMs * 0.1).round()];
    for (final off in offsets) {
      final ms = (base + off).clamp(1, durationMs - 1);
      try {
        final png = await VideoThumbnail.thumbnailData(
          video: item.streamUrl,
          headers: requestHeaders.isEmpty ? null : requestHeaders,
          imageFormat: ImageFormat.PNG,
          timeMs: ms,
          maxWidth: maxWidth,
        ).timeout(const Duration(seconds: 20));
        if (png == null || png.isEmpty) continue;
        if (!await _isBlackFrame(png)) return png;
      } on TimeoutException {
        continue;
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  /// 只读元数据拿时长，不渲染画面。
  static Future<int> _probeDurationMs(VideoItem item, {Map<String, String>? headers}) async {
    final controller = VideoPlayerController.networkUrl(
      Uri.parse(item.streamUrl),
      httpHeaders: headers ?? item.headers,
    );
    try {
      await controller.initialize().timeout(const Duration(seconds: 15));
      return controller.value.duration.inMilliseconds;
    } catch (_) {
      return 0;
    } finally {
      try {
        await controller.dispose();
      } catch (_) {}
    }
  }

  /// 判断一张 PNG 是否接近纯黑（采样像素平均亮度）。
  static Future<bool> _isBlackFrame(Uint8List png) async {
    try {
      final codec = await ui.instantiateImageCodec(png);
      final frame = await codec.getNextFrame();
      final image = frame.image;
      final byteData = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      image.dispose();
      codec.dispose();
      if (byteData == null) return true;
      final pixels = byteData.buffer.asUint8List();
      final step = (pixels.length ~/ 4 ~/ 200).clamp(1, 97);
      var sum = 0;
      var count = 0;
      for (var i = 0; i < pixels.length ~/ 4; i += step) {
        final p = i * 4;
        // 忽略 alpha 通道，看 RGB 亮度。
        sum += pixels[p] + pixels[p + 1] + pixels[p + 2];
        count++;
      }
      if (count == 0) return true;
      final avg = sum / (count * 3);
      return avg < 12; // 0~255，低于 12 视为黑帧
    } catch (_) {
      return false; // 检测不了就当作正常帧，总比返回 null 强
    }
  }

  /// 离屏抽取某个视频 [ratio] 处的画面并写缓存。
  ///
  /// 用于详情页里非主视频的图标：它们没有出现在屏幕上的播放器，
  /// 这里用平台原生解码，截完写缓存。必须串行调用，避免同时开多个解码器。
  static Future<bool> captureFrameToCache(
    VideoItem item, {
    double ratio = defaultRatio,
  }) async {
    if (item.streamUrl.isEmpty) return false;
    if (await readCache(item) != null) return true; // 已有缓存，跳过
    final png = await extractFrameAt(item, ratio: ratio);
    if (png == null) return false;
    await writeCache(item, png);
    return true;
  }

  /// 读取某个视频已缓存的截图；没有缓存返回 null。
  static Future<Uint8List?> readCache(VideoItem item) async {
    try {
      final file = await _cacheFile(item);
      if (!await file.exists()) return null;
      return await file.readAsBytes();
    } catch (_) {
      return null;
    }
  }

  /// 把截图写进缓存，供文件列表当视频图标复用。
  static Future<void> writeCache(VideoItem item, Uint8List png) async {
    try {
      final file = await _cacheFile(item);
      await file.writeAsBytes(png, flush: true);
    } catch (_) {
      // 缓存写失败不影响主流程（详情页仍会显示动态封面）。
    }
  }

  static Future<Directory> _cacheDirectory() async {
    final cached = _cacheDir;
    if (cached != null) return cached;
    final base = await getTemporaryDirectory();
    final dir = Directory('${base.path}/video_frames');
    if (!await dir.exists()) await dir.create(recursive: true);
    _cacheDir = dir;
    return dir;
  }

  static Future<File> _cacheFile(VideoItem item) async {
    final dir = await _cacheDirectory();
    // path 里可能有 Windows 不允许的字符，统一走稳定哈希。
    final key = '${_stableHash(item.path)}_${item.size}';
    return File('${dir.path}/$_cachePrefix$key.png');
  }

  /// FNV-1a：跨进程、跨版本稳定（Dart 自带 hashCode 不保证）。
  static String _stableHash(String input) {
    var hash = 0x811c9dc5;
    for (final unit in input.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }
}
