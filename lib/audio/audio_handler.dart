import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/services.dart';

/// 通知栏媒体控件：负责后台播放、通知栏按钮与耳机线控。
///
/// 播放器实例由这里持有，[MusicController] 通过它更新通知与接收控制指令。
class DsmAudioHandler extends BaseAudioHandler with SeekHandler {
  static const MethodChannel _system = MethodChannel('dsm_helper/permissions');

  /// audio_service 的媒体通知固定 id。
  static const int _notificationId = 1124;

  final AudioPlayer _player = AudioPlayer();
  final List<StreamSubscription<dynamic>> _subs = [];

  /// 每秒推送一次播放进度：既让通知栏进度条走动，又避免高频 IPC 造成 ANR。
  Timer? _progressTimer;

  DsmAudioHandler() {
    _subs.add(_player.onDurationChanged.listen((d) {
      final item = mediaItem.valueOrNull;
      if (item == null) return;
      // 同步通知栏里的总时长（进度条需要 duration 才能显示）。
      mediaItem.add(item.copyWith(duration: d));
    }));
    // 注意：不要监听 onPositionChanged 逐次推送 playbackState——
    // 它每秒触发多次，每次都要跨进程送到 Android，长时间播放会堆积 IPC
    // 消息导致 ANR/崩溃。改为下面的每秒定时推送。
    _subs.add(_player.onPlayerStateChanged.listen((state) async {
      // 主动 stop() 时播放器同样会抛出 stopped。若照常把状态推回通知栏，
      // 通知会被「复活」——表现为：没有声音但进度条还在。
      if (state == PlayerState.stopped) return;
      final playing = state == PlayerState.playing;
      final pos = await _player.getCurrentPosition();
      playbackState.add(_state(playing: playing, position: pos));
      if (playing) {
        _progressTimer ??= Timer.periodic(const Duration(seconds: 1), (_) async {
          if (_player.state != PlayerState.playing) return;
          final p = await _player.getCurrentPosition();
          // 通知栏进度条依赖 MediaItem.duration，网络流/FLAC 的时长有时上报较晚，
          // 这里持续兜底同步一次，避免进度条因缺少时长而不显示。
          final d = await _player.getDuration();
          final item = mediaItem.valueOrNull;
          if (item != null && d != null && d > Duration.zero && item.duration != d) {
            mediaItem.add(item.copyWith(duration: d));
          }
          // 只更新进度，不改变控件状态，开销很小。
          final current = playbackState.valueOrNull;
          if (current != null && p != null) {
            playbackState.add(current.copyWith(updatePosition: p));
          }
        });
      } else {
        _progressTimer?.cancel();
        _progressTimer = null;
      }
    }));
    _subs.add(_player.onPlayerComplete.listen((_) {
      _progressTimer?.cancel();
      _progressTimer = null;
      playbackState.add(_state(playing: false, position: Duration.zero));
      // 播完：由控制器决定是否自动续播下一首。
      onCompleted?.call();
    }));
  }

  /// 通知栏「上一首 / 下一首」与「播完」的回调，由 [MusicController] 在绑定时注入。
  void Function(int delta)? onSkip;
  Future<void> Function()? onCompleted;

  /// 播放队列里是否有上一首 / 下一首（决定通知栏按钮是否出现）。
  bool _hasPrevious = false;
  bool _hasNext = false;

  void setQueue({required bool hasPrevious, required bool hasNext}) {
    // 只记录状态：下一次 _state()（开始播放 / 暂停恢复）会据此重排通知栏按钮。
    _hasPrevious = hasPrevious;
    _hasNext = hasNext;
  }

  @override
  Future<void> skipToPrevious() async {
    // 视频接管通知栏期间不切歌，否则会在视频播放途中把音乐切到下一首。
    if (_external != null) return;
    onSkip?.call(-1);
  }

  @override
  Future<void> skipToNext() async {
    if (_external != null) return;
    onSkip?.call(1);
  }

  /// 通知栏「关闭播放」按钮。
  ///
  /// 用自定义动作而不是 [MediaControl.stop]：标准的 stop 动作由系统渲染成
  /// 方块图标、且会被塞在播放键左侧（看起来像「重置」）；自定义动作可以自带
  /// 图标（X），并且在 Android 13+ 上排在播放/暂停右侧。
  static final MediaControl closeControl = MediaControl.custom(
    androidIcon: 'drawable/ic_notif_close',
    label: '关闭播放',
    name: 'close',
  );

  @override
  Future<dynamic> customAction(String name, [Map<String, dynamic>? extras]) async {
    if (name == 'close') {
      await stop();
      return null;
    }
    return super.customAction(name, extras);
  }

  PlaybackState _state({required bool playing, Duration? position}) {
    // 播放列表里有多首时才出现上一首 / 下一首；到头 / 到尾的按钮仍然显示但禁用，
    // 保持按钮位置稳定，避免切歌时通知栏按钮左右跳动。
    final multi = _hasPrevious || _hasNext;
    final controls = <MediaControl>[
      if (multi) MediaControl.skipToPrevious,
      if (playing) MediaControl.pause else MediaControl.play,
      if (multi) MediaControl.skipToNext,
      closeControl,
    ];
    return PlaybackState(
      controls: controls,
      // 进度拖动 + 线控 / 蓝牙耳机的切歌键。
      systemActions: const {MediaAction.seek, MediaAction.skipToNext, MediaAction.skipToPrevious},
      // 紧凑视图：上一首 / 播放暂停 / 下一首（单曲时为 播放暂停 / 关闭）。
      androidCompactActionIndices: multi ? const [0, 1, 2] : const [0, 1],
      processingState: _player.state == PlayerState.completed
          ? AudioProcessingState.completed
          : (playing ? AudioProcessingState.ready : AudioProcessingState.ready),
      playing: playing,
      updatePosition: position ?? Duration.zero,
      bufferedPosition: position ?? Duration.zero,
      speed: 1.0,
    );
  }

  /// 开始播放并显示通知。
  Future<void> startPlayback({
    required String title,
    required String url,
    String? artist,
    String? album,
    String? artUri,
    Duration? duration,
  }) async {
    final item = MediaItem(
      id: url,
      title: title,
      artist: artist ?? '',
      album: album ?? '',
      artUri: artUri == null ? null : Uri.tryParse(artUri),
      duration: duration,
      playable: true,
    );
    _musicItem = item;
    mediaItem.add(item);
    playbackState.add(_state(playing: false, position: Duration.zero));
    // 先 stop 清掉上一次的播放状态，避免开头叠音/杂音。
    await _player.stop();
    await _player.play(UrlSource(url), mode: PlayerMode.mediaPlayer);
  }

  /// 外部传输控制：视频播放时接管通知栏按钮，置 null 恢复为音乐控制。
  Map<String, Future<void> Function()>? _external;

  /// 音乐自身的通知项，视频接管期间会被覆盖，退出视频后据此恢复。
  MediaItem? _musicItem;

  void setExternalTransport(Map<String, Future<void> Function()>? transport) {
    _external = transport;
  }

  /// 绕过视频接管的 transport，直接对音乐播放器执行暂停 / 播放。
  ///
  /// 视频跳转期间 `play()/pause()` 会被转发给视频控制器；而系统音频焦点
  /// 变化又可能让音乐被实际暂停、缓存状态却还是「播放中」。
  /// 这里提供不受 transport 影响的强制通道，并在操作后回读真实状态。
  Future<void> forcePauseMusic() async {
    await _player.pause();
  }

  Future<bool> forcePlayMusic() async {
    if (mediaItem.valueOrNull == null) return false;
    await _player.resume();
    final playing = _player.state == PlayerState.playing;
    final pos = await _player.getCurrentPosition() ?? Duration.zero;
    playbackState.add(_state(playing: playing, position: pos));
    return playing;
  }

  @override
  Future<void> play() async {
    final ext = _external;
    if (ext != null) return ext['play']?.call();
    // 「关闭播放」后媒体项已清空，通知栏残留卡片上的播放键不应再操作播放器。
    if (mediaItem.valueOrNull == null) return;
    await _player.resume();
  }

  @override
  Future<void> pause() async {
    final ext = _external;
    if (ext != null) return ext['pause']?.call();
    await _player.pause();
  }

  /// 「关闭播放」时通知外部清空当前曲目（悬浮条随之消失）。
  ///
  /// 注意：不能在这里直接 `mediaItem.add(null)`——那会在 idle 之后再次触发
  /// 一次通知刷新，把刚刚取消掉的通知又画回来。
  void Function()? onClosed;

  @override
  Future<void> stop() async {
    final ext = _external;
    if (ext != null) {
      await ext['stop']?.call();
      _external = null;
      return super.stop();
    }
    // 关闭播放：停掉播放器 → 置 idle（通知栏随之取消）→ 清空曲目状态。
    _progressTimer?.cancel();
    _progressTimer = null;
    await _player.stop();
    playbackState.add(playbackState.value.copyWith(
      playing: false,
      processingState: AudioProcessingState.idle,
      updatePosition: Duration.zero,
      bufferedPosition: Duration.zero,
    ));
    await super.stop();
    onClosed?.call();
    _scheduleNotificationCleanup();
  }

  /// 兜底清理媒体通知。
  ///
  /// audio_service 只在 Service.onDestroy 里停前台并取消通知，但系统会为了
  /// 「媒体恢复」长期绑定这个 Service，导致 onDestroy 不执行；停播之后迟到的
  /// 元数据刷新还会把通知重新贴回来。所以这里等状态稳定后再显式取消一次。
  void _scheduleNotificationCleanup() {
    Future.delayed(const Duration(milliseconds: 700), () {
      // 期间用户又点了播放就不要再取消，否则会把新的通知清掉。
      if (playbackState.valueOrNull?.processingState != AudioProcessingState.idle) {
        return;
      }
      _system.invokeMethod('cancelPlaybackNotification', {'id': _notificationId});
    });
  }

  @override
  Future<void> seek(Duration position) async {
    final ext = _external;
    if (ext != null) return ext['seek']?.call();
    await _player.seek(position);
  }

  @override
  Future<void> fastForward() async {
    final ext = _external;
    if (ext != null) return ext['fastForward']?.call();
    final now = await _player.getCurrentPosition() ?? Duration.zero;
    await _player.seek(now + const Duration(seconds: 10));
  }

  @override
  Future<void> rewind() async {
    final ext = _external;
    if (ext != null) return ext['rewind']?.call();
    final now = await _player.getCurrentPosition() ?? Duration.zero;
    final target = now - const Duration(seconds: 10);
    await _player.seek(target < Duration.zero ? Duration.zero : target);
  }

  /// 当前播放进度（供悬浮按钮等读取）。
  Future<Duration> currentPosition() async => await _player.getCurrentPosition() ?? Duration.zero;

  /// 播放器真实播放状态（不依赖通知栏状态）。
  Future<bool> isActuallyPlaying() async => _player.state == PlayerState.playing;

  /// 更新通知栏封面（音频文件内嵌封面读取到后调用）。
  /// [artUri] 是封面图片的本地文件或网络地址。
  Future<void> updateArtwork(Uri artUri) async {
    final item = _musicItem;
    if (item == null) return;
    final updated = item.copyWith(artUri: artUri);
    _musicItem = updated;
    mediaItem.add(updated);
  }

  /// 重新发布音乐的通知栏控件（视频退出后切回音乐时调用）。
  Future<void> republishMusic() async {
    final item = _musicItem;
    if (item == null) return;
    mediaItem.add(item);
    final pos = await _player.getCurrentPosition();
    playbackState.add(_state(playing: _player.state == PlayerState.playing, position: pos));
  }

  /// 停止并释放播放器资源。
  Future<void> disposePlayer() async {
    _progressTimer?.cancel();
    _progressTimer = null;
    for (final sub in _subs) {
      await sub.cancel();
    }
    _subs.clear();
    await _player.dispose();
  }
}
