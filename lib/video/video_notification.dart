import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:video_player/video_player.dart';

import '../audio/music_controller.dart';

/// 视频播放的媒体通知。
///
/// video_player 自身不带通知栏控件，这里借用全局 audio_service handler 的
/// MediaSession 发布通知，并把通知栏按钮反向接到当前 [VideoPlayerController]。
class VideoNotification {
  VideoNotification._();
  static final VideoNotification instance = VideoNotification._();

  VideoPlayerController? _controller;
  final List<StreamSubscription<dynamic>> _subs = [];

  /// 绑定当前播放控制器：状态变化同步到通知栏。
  void bind(VideoPlayerController controller, String title) {
    unbind();
    _controller = controller;
    final handler = MusicController.instance.handler;
    if (handler == null) return;
    handler.setExternalTransport(_transport);
    _publish(controller.value, title);
    // 只在播放状态变化时推送，避免逐次 position 推送造成 IPC 堆积（ANR）。
    var lastPlaying = controller.value.isPlaying;
    void listener() {
      final playing = controller.value.isPlaying;
      if (playing != lastPlaying) {
        lastPlaying = playing;
        _publish(controller.value, title);
      }
    }
    controller.addListener(listener);
    _subs.add(_ListenerSub(controller, listener));
  }

  void _publish(VideoPlayerValue value, String title) {
    final handler = MusicController.instance.handler;
    if (handler == null) return;
    handler.mediaItem.add(MediaItem(
      id: title,
      title: title,
      artist: '视频',
      duration: value.duration,
      playable: true,
    ));
    handler.playbackState.add(PlaybackState(
      controls: [
        if (value.isPlaying) MediaControl.pause else MediaControl.play,
        MediaControl.stop,
      ],
      systemActions: const {
        MediaAction.seek,
        MediaAction.stop,
      },
      // 紧凑视图：播放/暂停、关闭。
      androidCompactActionIndices: const [0, 1],
      processingState: value.isInitialized ? AudioProcessingState.ready : AudioProcessingState.buffering,
      playing: value.isPlaying,
      updatePosition: value.position,
      bufferedPosition: value.buffered.isEmpty ? value.position : value.buffered.last.end,
      speed: value.playbackSpeed,
    ));
  }

  /// 解绑并收起通知，同时把控制权还给音乐。
  void unbind() {
    for (final sub in _subs) {
      sub.cancel();
    }
    _subs.clear();
    _controller = null;    final handler = MusicController.instance.handler;
    if (handler == null) return;
    handler.setExternalTransport(null);
    handler.playbackState.add(PlaybackState(
      controls: const [MediaControl.play],
      processingState: AudioProcessingState.idle,
      playing: false,
    ));
    handler.mediaItem.add(null);
  }

  /// 通知栏按钮 → 当前视频控制器。
  late final Map<String, Future<void> Function()> _transport = {
    'play': () async => _controller?.play(),
    'pause': () async => _controller?.pause(),
    'seek': () async {},
    'stop': () async {
      await _controller?.pause();
      unbind();
    },
    'fastForward': () async {
      final c = _controller;
      if (c == null) return;
      await c.seekTo(c.value.position + const Duration(seconds: 10));
    },
    'rewind': () async {
      final c = _controller;
      if (c == null) return;
      final target = c.value.position - const Duration(seconds: 10);
      await c.seekTo(target < Duration.zero ? Duration.zero : target);
    },
  };
}

/// 把 ValueListenable 的监听包装成与 StreamSubscription 一致的接口。
class _ListenerSub implements StreamSubscription<dynamic> {
  final ValueListenable<dynamic> _listenable;
  final VoidCallback _listener;
  _ListenerSub(this._listenable, this._listener) {
    _listenable.addListener(_listener);
  }

  @override
  Future<void> cancel() async => _listenable.removeListener(_listener);

  @override
  void onData(void Function(dynamic data)? handleData) {}
  @override
  void onError(Function? handleError) {}
  @override
  void onDone(void Function()? handleDone) {}
  @override
  void pause([Future<void>? resumeSignal]) {}
  @override
  void resume() {}
  @override
  bool get isPaused => false;
  @override
  Future<E> asFuture<E>([E? futureValue]) => Completer<E>().future;
}
