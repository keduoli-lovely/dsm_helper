import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import 'media_server_client.dart';

/// 简洁播放器：播放/暂停、进度拖拽、音量、倍速、全屏（参考 B 站，无弹幕）。
class VideoPlayerPage extends StatefulWidget {
  final VideoItem item;
  const VideoPlayerPage({super.key, required this.item});

  @override
  State<VideoPlayerPage> createState() => _VideoPlayerPageState();
}

class _VideoPlayerPageState extends State<VideoPlayerPage> {
  VideoPlayerController? _controller;
  bool _chrome = true;
  String? _error;
  double _speed = 1.0;
  static const _speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    final controller = VideoPlayerController.networkUrl(
      Uri.parse(widget.item.streamUrl),
      httpHeaders: widget.item.headers,
    );
    setState(() => _controller = controller);
    try {
      await controller.initialize();
      if (!mounted) return;
      setState(() {});
      await controller.play();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '视频加载失败：$e');
    }
  }

  void _togglePlay() {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    setState(() {
      if (c.value.isPlaying) {
        c.pause();
      } else {
        c.play();
      }
    });
  }

  bool _fullscreen = false;

  /// 拖动进度条期间冻结显示值，松手才真正 seek，避免 position 流把滑块拉回去。
  bool _seeking = false;
  Duration _seekTarget = Duration.zero;

  @override
  void dispose() {
    // 页面退出时恢复竖屏，避免遗留横屏状态影响后续页面。
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    _controller?.dispose();
    super.dispose();
  }

  Future<void> _toggleFullscreen() async {
    _fullscreen = !_fullscreen;
    if (_fullscreen) {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      await SystemChrome.setPreferredOrientations([DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
    } else {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      // values 只是「允许所有方向」，不会主动转回竖屏；必须显式指定 portraitUp。
      await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    }
    if (mounted) setState(() {});
  }

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Center(
            child: _error != null
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.error_outline_rounded, size: 48, color: Colors.white54),
                      const SizedBox(height: 12),
                      Padding(padding: const EdgeInsets.symmetric(horizontal: 24), child: Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, fontSize: 13))),
                    ],
                  )
                : (controller != null && controller.value.isInitialized)
                    ? AspectRatio(
                        aspectRatio: controller.value.aspectRatio,
                        child: VideoPlayer(controller),
                      )
                    : const CircularProgressIndicator(color: Colors.white70),
          ),
          // 点击画面切换控件显隐。
          Positioned.fill(
            child: GestureDetector(
              onTap: () => setState(() => _chrome = !_chrome),
              child: const SizedBox.expand(),
            ),
          ),
          if (_chrome) _buildTopBar(),
          if (_chrome) _buildControls(controller),
        ],
      ),
    );
  }

  Widget _buildTopBar() {
    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            children: [
              IconButton(icon: const Icon(Icons.arrow_back_ios_new_rounded, color: Colors.white), onPressed: () => Navigator.of(context).maybePop()),
              Expanded(child: Text(widget.item.name, style: const TextStyle(color: Colors.white, fontSize: 15), maxLines: 1, overflow: TextOverflow.ellipsis)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildControls(VideoPlayerController? controller) {
    final initialized = controller != null && controller.value.isInitialized;
    final playing = initialized && controller.value.isPlaying;
    final position = initialized ? controller.value.position : Duration.zero;
    final duration = initialized ? controller.value.duration : Duration.zero;
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: SafeArea(
        top: false,
        child: Container(
          padding: const EdgeInsets.fromLTRB(14, 18, 14, 12),
          decoration: const BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Colors.transparent, Color(0xCC000000)])),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Text(_fmt(position), style: const TextStyle(color: Colors.white, fontSize: 11)),
                Expanded(
                  child: Slider(
                    // 拖动期间用 _seekTarget，忽略 position 流回写，否则拖不动。
                    value: duration.inMilliseconds > 0
                        ? (_seeking ? _seekTarget : position).inMilliseconds.clamp(0, duration.inMilliseconds).toDouble()
                        : 0,
                    max: duration.inMilliseconds > 0 ? duration.inMilliseconds.toDouble() : 1,
                    onChangeStart: initialized
                        ? (_) => setState(() {
                            _seeking = true;
                            _seekTarget = position;
                          })
                        : null,
                    onChanged: initialized
                        ? (v) => setState(() => _seekTarget = Duration(milliseconds: v.toInt()))
                        : null,
                    onChangeEnd: initialized
                        ? (v) {
                            final target = Duration(milliseconds: v.toInt());
                            unawaited(controller.seekTo(target));
                            setState(() {
                              _seekTarget = target;
                              _seeking = false;
                            });
                          }
                        : null,
                    activeColor: Colors.white,
                    inactiveColor: Colors.white38,
                  ),
                ),
                  Text(_fmt(duration), style: const TextStyle(color: Colors.white, fontSize: 11)),
                ],
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    children: [
                      IconButton(icon: Icon(playing ? Icons.pause_circle_filled_rounded : Icons.play_circle_filled_rounded, color: Colors.white, size: 32), onPressed: initialized ? _togglePlay : null),
                      const Icon(Icons.volume_up_rounded, color: Colors.white70, size: 18),
                      SizedBox(
                        width: 80,
                        child: Slider(
                          value: initialized ? controller.value.volume : 1,
                          onChanged: initialized ? (v) => controller.setVolume(v) : null,
                          activeColor: Colors.white,
                          inactiveColor: Colors.white38,
                        ),
                      ),
                    ],
                  ),
                  Row(
                    children: [
                      TextButton(
                        onPressed: initialized
                            ? () {
                                final next = _speeds[( _speeds.indexOf(_speed) + 1) % _speeds.length];
                                setState(() {
                                  _speed = next;
                                  controller.setPlaybackSpeed(next);
                                });
                              }
                            : null,
                        child: Text('${_speed}x', style: const TextStyle(color: Colors.white, fontSize: 13)),
                      ),
                      IconButton(icon: const Icon(Icons.fullscreen_rounded, color: Colors.white), onPressed: _toggleFullscreen),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
