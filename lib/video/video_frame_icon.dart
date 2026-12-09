import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'media_server_client.dart';
import 'video_probe.dart';

/// 串行截帧锁：同一时间只允许一个视频初始化播放器，避免十几集同时解码把设备拖垮。
class _FrameLock {
  static Completer<void>? _active;
  static VoidCallback? _release;

  static Future<void> acquire() async {
    while (_active != null) {
      await _active!.future;
    }
    final completer = Completer<void>();
    _active = completer;
    _release = () {
      if (_active == completer) {
        _active = null;
        _release = null;
      }
      if (!completer.isCompleted) completer.complete();
    };
  }

  static void release() => _release?.call();
}

/// 单个视频的封面图标。
///
/// 优先级：已有封面（远端 URL）→ 该视频自身 20% 进度截图 → 传入的默认图标。
/// 截图成功后写入本地缓存，文件列表页也会复用同一张。
class VideoFrameIcon extends StatefulWidget {
  final VideoItem item;

  /// 已有封面地址；为空或加载失败时才回落到截帧。
  final String? remoteUrl;
  final Map<String, String> headers;

  /// 最后的兜底图标。
  final Widget fallback;

  /// 截帧时的渲染宽度（越大越清晰，但更耗资源）。
  final double captureWidth;

  /// 是否允许截帧。列表卡片可关掉以避免一次性开太多播放器。
  final bool allowCapture;

  const VideoFrameIcon({
    super.key,
    required this.item,
    required this.fallback,
    this.remoteUrl,
    this.headers = const {},
    this.captureWidth = 120,
    this.allowCapture = true,
  });

  @override
  State<VideoFrameIcon> createState() => _VideoFrameIconState();
}

class _VideoFrameIconState extends State<VideoFrameIcon> {
  Uint8List? _bytes;
  bool _capturing = false;
  bool _remoteFailed = false;

  @override
  void initState() {
    super.initState();
    _loadCache();
  }

  @override
  void didUpdateWidget(VideoFrameIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.id != widget.item.id) {
      _bytes = null;
      _remoteFailed = false;
      _loadCache();
    }
  }

  @override
  void dispose() {
    super.dispose();
  }

  Future<void> _loadCache() async {
    final cached = await VideoProbe.readCache(widget.item);
    if (!mounted) return;
    if (cached != null) {
      setState(() => _bytes = cached);
      return;
    }
    // 没有远端封面可试，直接自己截一帧（否则会永远停在默认图标）。
    final url = widget.remoteUrl;
    if (url == null || url.isEmpty) {
      await _capture();
    }
  }

  /// 没有可用封面时，给这个视频自己抽一帧（平台原生解码，不依赖渲染上屏）。
  Future<void> _capture() async {
    if (_capturing || !widget.allowCapture || !mounted) return;
    if (await VideoProbe.readCache(widget.item) != null) return;
    _capturing = true;
    await _FrameLock.acquire();
    try {
      final png = await VideoProbe.extractFrameAt(
        widget.item,
        headers: widget.headers,
        ratio: VideoProbe.defaultRatio,
      );
      if (png == null) return;
      await VideoProbe.writeCache(widget.item, png);
      if (mounted) setState(() => _bytes = png);
    } catch (_) {
      // 抽不到就保持默认图标，不影响列表可用性。
    } finally {
      _capturing = false;
      _FrameLock.release();
    }
  }

  void _onRemoteFailed() {
    if (_remoteFailed) return;
    _remoteFailed = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => _capture());
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    if (bytes != null && bytes.isNotEmpty) {
      return Image.memory(
        bytes,
        fit: BoxFit.cover,
        cacheWidth: widget.captureWidth.toInt(),
        errorBuilder: (_, __, ___) => widget.fallback,
      );
    }

    final url = widget.remoteUrl;
    if (url != null && url.isNotEmpty && !_remoteFailed) {
      return Image.network(
        url,
        headers: widget.headers,
        fit: BoxFit.cover,
        cacheWidth: widget.captureWidth.toInt(),
        errorBuilder: (_, __, ___) {
          _onRemoteFailed();
          return widget.fallback;
        },
      );
    }
    return widget.fallback;
  }
}
