import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../audio/mini_bar_layout.dart';
import '../audio/music_controller.dart';
import '../dsm/models.dart' show VideoSourceType;
import '../state/app_state.dart';
import '../widgets/feedback.dart';
import '../widgets/ui_kit.dart';
import 'media_server_client.dart';
import 'video_notification.dart';
import 'video_pip.dart';
import 'video_probe.dart';
import 'video_surface_layout.dart';

/// 播放器：播放/暂停、进度拖拽、倍速、全屏与手势操作。
///
/// 手势：
/// - 单击画面：显示/隐藏控件（显示后 3 秒自动隐藏）
/// - 双击画面：暂停/播放
/// - 左半屏上下滑动：调节亮度
/// - 右半屏上下滑动：调节音量
class VideoPlayerPage extends StatefulWidget {
  final VideoItem item;

  /// 选集列表（当前所在目录的全部视频）。为空或只有一个时不显示选集入口。
  final List<VideoItem> episodes;

  /// 当前视频在 [episodes] 里的下标。
  final int initialIndex;

  /// 服务端转码地址（带 PlaySessionId），切换码率时复用。
  final String transcodingUrl;
  /// 媒体源 id / 播放会话 id：服务端没给转码地址时，自行拼装转码端点必须带上。
  final String mediaSourceId;
  final String playSessionId;
  /// 媒体源 ETag（Tag）：自行拼装转码地址时带上，服务端才不会 404。
  final String tag;
  /// 服务端真实码率（bps），用于统计面板。
  final int bitrateBps;
  /// 当前转码档位；null 表示原始流。
  final TranscodeProfile? profile;
  /// 服务端是否支持转码（由上游透传，避免新页面重新查询导致按钮闪烁/消失）。
  final bool canTranscode;

  const VideoPlayerPage({
    super.key,
    required this.item,
    this.episodes = const [],
    this.initialIndex = 0,
    this.transcodingUrl = '',
    this.mediaSourceId = '',
    this.playSessionId = '',
    this.tag = '',
    this.bitrateBps = 0,
    this.profile,
    this.canTranscode = false,
  });

  @override
  State<VideoPlayerPage> createState() => _VideoPlayerPageState();
}

class _VideoPlayerPageState extends State<VideoPlayerPage> {
  /// 当前播放的视频（切换选集是重新开一个页面，本字段不再变）。
  late final VideoItem _item = widget.item;
  late final int _index = widget.initialIndex;

  VideoPlayerController? _controller;
  bool _chrome = true;
  String? _error;
  double _speed = 1.0;
  bool _fullscreen = false;
  static const _speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0];

  /// 选集切换时正在探测，避免重复点击。
  bool _probing = false;

  /// 码率弹窗里「原始（不转码）」的返回值。
  /// 弹窗本身关闭时也返回 null，用这个哨兵把两种情况区分开。
  static const Object _kOriginalSentinel = Object();

  /// 剩余 15 秒的自动下一集只尝试一次。
  bool _autoNextTriggered = false;

  /// 服务端是否支持转码（仅 Emby / Jellyfin 有意义）。
  bool _canTranscode = false;
  MediaServerClient? _mediaClient;

  /// 服务端真实码率（bps），0 表示未知（DSM 文件夹来源）。
  int _bitrateBps = 0;
  /// 服务端给出的转码地址（带 PlaySessionId）。
  String _transcodingUrl = '';
  /// 媒体源 id / 播放会话 id：服务端没给转码地址时，自行拼装转码端点必须带上。
  String _mediaSourceId = '';
  String _playSessionId = '';
  /// 媒体源 ETag（Tag）：自行拼装转码地址时带上，服务端才不会 404。
  String _tag = '';
  /// 当前选中的转码档位；null 表示直连原始流。
  TranscodeProfile? _currentProfile;
  /// 进入本页时的原始流地址（切档位回「原始」时用）。
  late String _originalStreamUrl;
  /// 原始流的请求头与真实码率：切回「原始」时要恢复，不能沿用转码流的。
  late Map<String, String> _originalHeaders;
  late int _originalBitrateBps;

  /// 是否显示统计面板（左上角）。
  bool _statsVisible = false;
  Timer? _statsTimer;

  /// 实时读取速度（字节/秒），由每秒采样推算。
  double _netSpeed = 0;
  Duration _lastBuffered = Duration.zero;
  DateTime _lastSample = DateTime.now();

  /// 采样预热：换流 / 打开面板后的前几秒丢弃。
  ///
  /// 播放器初始化与换流瞬间，缓冲前沿会从 0 一次性跳到很大（预读整段），
  /// 第一次采样把这个跳变当成「一秒内下载的量」，算出来的速度会离谱地高。
  /// 这里记录基准点并跳过预热期，采样稳定后才显示数值。
  DateTime? _samplingSince;

  /// 采样预热时长：换流后缓冲行为尚未稳定，这段时间不产出数值。
  static const _kSamplingWarmup = Duration(seconds: 3);

  /// 画面比例：适应 / 填充 / 拉伸。
  VideoFitMode _fitMode = VideoFitMode.contain;

  /// 是否已进入画中画小窗（小窗里只留画面，控件全部收起）。
  bool _inPip = false;
  bool _pipSupported = false;

  /// 拖动进度条期间冻结显示值，松手才真正 seek，避免 position 流把滑块拉回去。
  bool _seeking = false;
  Duration _seekTarget = Duration.zero;

  /// 控件自动隐藏计时器。
  Timer? _hideTimer;

  /// 进度记忆：定期写入本地，下次打开同一视频时跳转。
  Timer? _progressTimer;
  static const _kProgressPrefix = 'video_progress_v1_';

  /// 手势方向：0 未定 / 1 亮度 / 2 音量 / 3 进度。
  /// 竖向：左半屏调亮度、右半屏调音量；横向：前后拖动调进度。
  int _panKind = 0;
  Offset _panStart = Offset.zero;
  double _brightness = 0.5;
  double _volume = 1.0;
  /// 横向拖动时的目标进度（松手才真正 seek）。
  Duration _seekBase = Duration.zero;
  Duration _panSeekTarget = Duration.zero;
  /// 调节时的浮层提示（亮度/音量图标 + 数值）。
  String? _adjustHint;

  @override
  void initState() {
    super.initState();
    // 全屏播放视频时隐藏音乐悬浮窗。
    MiniBarLayout.instance.pushFullscreen();
    // 只有本页放开方向限制，让系统跟随手机旋转。
    // 全局默认锁竖屏（见 main.dart），本页退出时恢复。
    unawaited(SystemChrome.setPreferredOrientations(DeviceOrientation.values));
    // 播放期间保持屏幕常亮，退出页面时在 dispose 里移除。
    WakelockPlus.enable();
    // 从上一页透传转码上下文，避免切换码率后重新查询、黑屏。
    _transcodingUrl = widget.transcodingUrl;
    _mediaSourceId = widget.mediaSourceId;
    _playSessionId = widget.playSessionId;
    _tag = widget.tag;
    _bitrateBps = widget.bitrateBps;
    _currentProfile = widget.profile;
    // 上游已确认服务端可转码：立即同步状态并重建 client，
    // 否则新页面会因「已透传转码上下文」跳过查询，导致码率按钮消失。
    if (widget.canTranscode) {
      _canTranscode = true;
      _mediaClient = _buildMediaClient();
    }
    // 若本页已是转码流，原始地址要从 episodes 里找第一条未转码的；
    // 否则用 item 自身的地址。
    _originalStreamUrl = widget.profile == null
        ? widget.item.streamUrl
        : (widget.episodes.isNotEmpty ? widget.episodes[widget.initialIndex].streamUrl : widget.item.streamUrl);
    _originalHeaders = widget.profile == null
        ? widget.item.headers
        : (widget.episodes.isNotEmpty ? widget.episodes[widget.initialIndex].headers : widget.item.headers);
    // 原始流码率：转码档位下 widget.bitrateBps 是档位值，不能当原始码率用。
    _originalBitrateBps = widget.profile == null
        ? (widget.bitrateBps > 0 ? widget.bitrateBps : widget.item.bitrateBps)
        : (widget.episodes.isNotEmpty ? widget.episodes[widget.initialIndex].bitrateBps : widget.item.bitrateBps);
    if (_bitrateBps <= 0 && widget.item.bitrateBps > 0) _bitrateBps = widget.item.bitrateBps;
    // 画中画：进入小窗时收起控件，退出时恢复。
    VideoPip.instance.onChanged = (inPip) {
      if (!mounted) return;
      setState(() => _inPip = inPip);
    };
    VideoPip.instance.startListening();
    unawaited(VideoPip.instance.isSupported().then((ok) {
      if (mounted) setState(() => _pipSupported = ok);
    }));
    _init();
    _checkTranscode();
  }

  /// 按当前视频来源构建媒体服务器客户端（仅 Emby / Jellyfin 有意义）。
  MediaServerClient? _buildMediaClient() {
    final source = context.read<AppState>().videoSource;
    if (source.type != VideoSourceType.emby && source.type != VideoSourceType.jellyfin) return null;
    if (_item.id.isEmpty) return null;
    return MediaServerClient(
      baseUrl: source.serverUrl,
      apiKey: source.apiKey,
      trustSelfSigned: source.trustSelfSigned,
    );
  }

  /// 询问媒体服务器播放信息：转码能力、真实码率、分辨率、服务端转码地址。
  /// DSM 文件夹来源不适用，码率退而用「文件大小 ÷ 时长」估算。
  Future<void> _checkTranscode() async {
    final source = context.read<AppState>().videoSource;
    if (source.type != VideoSourceType.emby && source.type != VideoSourceType.jellyfin) {
      // 本地/DSM 来源：码率用文件大小估算。
      if (_item.bitrateBps <= 0 && _item.size > 0) {
        // 时长要等播放器初始化完才知道，这里先记下 size，_bitrate getter 会算。
      }
      return;
    }
    if (_item.id.isEmpty) return;
    // 无论上游是否已透传转码能力，都再查一次 PlaybackInfo：
    // 码率切换面向所有视频（服务端能转码即可切档），不只 HEVC 这类必须转码的；
    // 早先「已透传就跳过」会让普通视频拿不到 _canTranscode，码率按钮直接消失。
    final client = widget.canTranscode && _mediaClient != null ? _mediaClient! : MediaServerClient(
      baseUrl: source.serverUrl,
      apiKey: source.apiKey,
      trustSelfSigned: source.trustSelfSigned,
    );
    final detail = await client.playbackDetail(_item.id);
    if (!mounted) {
      if (!identical(client, _mediaClient)) client.dispose();
      return;
    }
    // 服务端码率优先；拿不到时用条目自带的（library 里的 Bitrate）。
    final bps = detail.bitrateBps > 0 ? detail.bitrateBps : _item.bitrateBps;
    setState(() {
      _bitrateBps = bps;
      // 仍在原始流时，服务端码率就是原始码率；已切档则保留进入时的值。
      if (_currentProfile == null) _originalBitrateBps = bps;
      _transcodingUrl = detail.transcodingUrl;
      _mediaSourceId = detail.mediaSourceId;
      _playSessionId = detail.playSessionId;
      _tag = detail.tag;
      _canTranscode = detail.canTranscode;
      if (detail.canTranscode) {
        _mediaClient?.dispose();
        _mediaClient = client;
      }
    });
    if (!detail.canTranscode && !identical(client, _mediaClient)) client.dispose();
  }

  Future<void> _init() async {
    final controller = VideoPlayerController.networkUrl(
      Uri.parse(_item.streamUrl),
      httpHeaders: _item.headers,
    );
    setState(() => _controller = controller);
    try {
      await controller.initialize();
      if (!mounted) return;
      // 恢复上次播放进度（距结尾 3 秒内不恢复，避免一打开就结束）。
      final saved = await _loadProgress();
      if (saved > 0 && saved < controller.value.duration.inMilliseconds - 3000) {
        await controller.seekTo(Duration(milliseconds: saved));
      }
      if (!mounted) return;
      setState(() {});
      // 播放视频前先暂停音乐，避免两个音频同时出声；
      // 退出本页时由 resumeAfterVideo 恢复。
      await MusicController.instance.pauseForVideo();
      await controller.play();
      // 发布通知栏播放控件（接管 MediaSession）。
      VideoNotification.instance.bind(controller, _item.name);
      _scheduleHide();
      _startProgressSave();
      _startStatsSampling();
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '视频加载失败：${VideoProbe.friendlyError(e)}');
    }
  }

  // ---------------------------------------------------------------------------
  // 播放进度记忆
  // ---------------------------------------------------------------------------

  String get _progressKey => '$_kProgressPrefix${_item.id.isEmpty ? _item.streamUrl : _item.id}';

  Future<int> _loadProgress() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getInt(_progressKey) ?? 0;
    } catch (_) {
      return 0;
    }
  }

  Future<void> _saveProgress(int ms) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_progressKey, ms);
    } catch (_) {}
  }

  void _startProgressSave() {
    _progressTimer?.cancel();
    _progressTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      final c = _controller;
      if (c == null || !c.value.isInitialized || !c.value.isPlaying) return;
      unawaited(_saveProgress(c.value.position.inMilliseconds));

      // 剩余 15 秒时探测下一集，可播就无缝接上（只触发一次）。
      if (_autoNextTriggered || _index + 1 >= _episodes.length || _probing) return;
      final remain = c.value.duration - c.value.position;
      if (remain.inSeconds > 0 && remain.inSeconds <= 15) {
        _autoNextTriggered = true;
        unawaited(_autoNext());
      }
    });
  }

  /// 剩余 15 秒时检查下一集能否播放，能播就自动接上。
  Future<void> _autoNext() async {
    final nextIndex = _index + 1;
    if (nextIndex >= _episodes.length) return;
    final outcome = await VideoProbe.check(_episodes[nextIndex]);
    if (!mounted || !outcome.playable) return;
    await _switchEpisode(nextIndex, skipProbe: true);
  }

  // ---------------------------------------------------------------------------
  // 统计：分辨率 / 缓冲 / 码率 / 实时读取速度
  // ---------------------------------------------------------------------------

  /// 平均码率（字节/秒）。
  /// 优先用服务端 PlaybackInfo 的真实码率（Jellyfin/Emby，转码流下 size=0 也能显示）；
  /// 否则退回「文件大小 ÷ 时长」估算（DSM 文件夹来源）。
  double get _bitrate {
    if (_bitrateBps > 0) return _bitrateBps / 8;
    final c = _controller;
    if (c == null || !c.value.isInitialized || _item.size <= 0) return 0;
    final seconds = c.value.duration.inMilliseconds / 1000.0;
    if (seconds <= 0) return 0;
    return _item.size / seconds;
  }

  /// 每秒采样一次缓冲前沿与播放状态，推算当前从 NAS 读取视频流的速度。
  ///
  /// 播放器插件不暴露真实字节计数，这里用「缓冲推进的秒数 × 码率」得到预读量，
  /// 再加上正在播放时按倍速消耗的量——缓冲已满时网络仍按码率持续供应。
  ///
  /// 预热期（[_kSamplingWarmup]）内不产出数值：换流瞬间缓冲前沿会从 0 跳到很大，
  /// 首次采样把这个跳变当成一秒的下载量，速度会离谱地高。
  void _startStatsSampling() {
    _statsTimer?.cancel();
    _resetSampling();
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || !_statsVisible) return;
      final c = _controller;
      if (c == null || !c.value.isInitialized) return;
      final now = DateTime.now();
      final elapsed = now.difference(_lastSample).inMilliseconds / 1000.0;
      if (elapsed <= 0) return;
      final buffered = _bufferedEnd();
      final deltaSeconds = (buffered - _lastBuffered).inMilliseconds / 1000.0;
      _lastBuffered = buffered;
      _lastSample = now;
      // 预热期内只更新基准，不产出数值。
      final since = _samplingSince;
      if (since == null || now.difference(since) < _kSamplingWarmup) return;
      final bitrate = _bitrate;
      if (bitrate <= 0) return;
      final consumed = c.value.isPlaying ? bitrate * _speed : 0.0;
      // 缓冲前沿回退（seek / 换流）不是真实下载量，按 0 处理。
      final prefetch = deltaSeconds > 0 ? deltaSeconds * bitrate : 0.0;
      setState(() => _netSpeed = consumed + prefetch);
    });
  }

  /// 重新设定采样基准：换流、打开统计面板时调用，让预热期从此刻起算。
  void _resetSampling() {
    _lastSample = DateTime.now();
    _lastBuffered = _bufferedEnd();
    _samplingSince = DateTime.now();
    _netSpeed = 0;
  }

  Duration _bufferedEnd() {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return Duration.zero;
    final buffered = c.value.buffered;
    return buffered.isEmpty ? c.value.position : buffered.last.end;
  }

  /// 缓冲前沿比当前位置领先多少秒（低于 2 秒基本就是卡顿边缘）。
  Duration get _bufferAhead {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return Duration.zero;
    return _bufferedEnd() - c.value.position;
  }

  static String _fmtBytes(double bytesPerSecond) {
    if (bytesPerSecond <= 0) return '—';
    if (bytesPerSecond >= 1024 * 1024) {
      return '${(bytesPerSecond / (1024 * 1024)).toStringAsFixed(2)} MB/s';
    }
    return '${(bytesPerSecond / 1024).toStringAsFixed(0)} KB/s';
  }

  static String _fmtBitrate(double bytesPerSecond) {
    if (bytesPerSecond <= 0) return '—';
    return '${(bytesPerSecond * 8 / 1000 / 1000).toStringAsFixed(1)} Mbps';
  }

  /// 底部按钮显示当前码率：转码时用所选档位，原始流用实际码率。
  /// 画质由码率决定，Jellyfin 已移除分辨率限制，故不再显示分辨率。
  ///
  /// 三级兜底，始终给出真实数值而不是「码率」这两个字（那对用户没有信息量）：
  /// 服务端码率 → 「文件大小 ÷ 时长」估算 → 实测下载速度（缓冲推进推算）。
  /// 三者都拿不到时按钮不显示文字，避免误导。
  String _bitrateLabel() {
    final profile = _currentProfile;
    if (profile != null) return profile.label;
    if (_bitrateBps > 0) return _fmtBitrate(_bitrateBps / 8);
    final estimated = _bitrate;
    if (estimated > 0) return _fmtBitrate(estimated);
    // 源文件大小未知（如转码流 / 服务端未返回 size）时，退回实测读取速度。
    if (_netSpeed > 0) return _fmtBitrate(_netSpeed);
    return '';
  }

  // ---------------------------------------------------------------------------
  // 播放控制
  // ---------------------------------------------------------------------------

  void _togglePlay() {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    setState(() {
      if (c.value.isPlaying) {
        c.pause();
        // 暂停时保留控件，方便用户操作。
        _hideTimer?.cancel();
      } else {
        c.play();
        _scheduleHide();
      }
    });
  }

  /// 显示控件并在若干秒无操作后自动隐藏。
  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted) return;
      // 暂停或拖动中不隐藏，避免打断操作。
      if (_seeking) return;
      if (_controller?.value.isPlaying ?? false) {
        setState(() => _chrome = false);
      }
    });
  }

  void _showChrome() {
    if (!_chrome) setState(() => _chrome = true);
    _scheduleHide();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _progressTimer?.cancel();
    _statsTimer?.cancel();
    _mediaClient?.dispose();
    VideoPip.instance.onChanged = null;
    VideoPip.instance.stopListening();
    MiniBarLayout.instance.popFullscreen();
    // 收起通知栏控件，把 MediaSession 还给音乐。
    VideoNotification.instance.unbind();
    // 视频退出后恢复音乐播放（若此前在播）并切回音乐的通知栏控件。
    unawaited(MusicController.instance.resumeAfterVideo());
    // 退出前记录当前进度，下次可续播。
    final c = _controller;
    if (c != null && c.value.isInitialized) {
      unawaited(_saveProgress(c.value.position.inMilliseconds));
    }
    // 移除常亮标记，避免离开播放页后屏幕一直不熄灭。
    WakelockPlus.disable();
    // 页面退出时恢复竖屏与系统 UI，避免遗留横屏状态影响后续页面。
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    _controller?.dispose();
    super.dispose();
  }

  /// 屏幕方向是否已锁定。锁定后不再跟随手机旋转。
  bool _locked = false;

  Future<void> _setFullscreen(bool value) async {
    _fullscreen = value;
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    if (_fullscreen) {
      await SystemChrome.setPreferredOrientations([DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
    } else {
      // 退出横屏必须「真正切回竖屏」：设 values（跟随传感器）时若设备横着拿，
      // 系统不会转竖屏，表现为「点顶部没反应/直接退出」。这里强制锁 portraitUp。
      // 同时清掉锁定，让退出播放页后 AppState 恢复它自己的方向偏好。
      _locked = false;
      await SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]);
    }
    if (mounted) {
      setState(() {});
      _scheduleHide();
    }
  }

  /// 锁定/解锁屏幕方向。锁定时固定为当前方向，不再跟随传感器。
  Future<void> _toggleLock() async {
    _locked = !_locked;
    if (_locked) {
      // 固定为当前屏幕方向。
      final landscape = MediaQuery.orientationOf(context) == Orientation.landscape;
      await SystemChrome.setPreferredOrientations(
        landscape ? const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight] : const [DeviceOrientation.portraitUp],
      );
    } else {
      await SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    }
    if (mounted) {
      setState(() {});
      _scheduleHide();
    }
  }

  /// 倍速选择：弹出可滚动列表直接选（横屏高度有限，必须可滚动才能显示全部档位）。
  Future<void> _pickSpeed() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    final selected = await showModalBottomSheet<double>(
      context: context,
      backgroundColor: const Color(0xFF1C1C1E),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          // 横屏可视高度较小，限制最大高度并允许内部滚动。
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Text('播放速度', style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600)),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final s in _speeds)
                      ListTile(
                        dense: true,
                        visualDensity: VisualDensity.compact,
                        title: Text('${s}x', style: TextStyle(color: s == _speed ? const Color(0xFF4FA8FF) : Colors.white, fontSize: 14)),
                        trailing: s == _speed ? const Icon(Icons.check_rounded, color: Color(0xFF4FA8FF), size: 18) : null,
                        onTap: () => Navigator.of(ctx).pop(s),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
            ],
          ),
        ),
      ),
    );
    if (selected == null || !mounted) return;
    setState(() => _speed = selected);
    await controller.setPlaybackSpeed(selected);
    _scheduleHide();
  }

  /// 画面比例选择：适应 / 填充 / 拉伸。
  Future<void> _pickFitMode() async {
    final selected = await showModalBottomSheet<VideoFitMode>(
      context: context,
      backgroundColor: const Color(0xFF1C1C1E),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text('画面比例', style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600)),
            ),
            for (final mode in VideoFitMode.values)
              ListTile(
                dense: true,
                visualDensity: VisualDensity.compact,
                title: Text(mode.label, style: const TextStyle(color: Colors.white, fontSize: 14)),
                trailing: mode == _fitMode ? const Icon(Icons.check_rounded, color: Color(0xFF4FA8FF), size: 18) : null,
                onTap: () => Navigator.of(ctx).pop(mode),
              ),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
    if (selected == null || !mounted) return;
    setState(() => _fitMode = selected);
    _scheduleHide();
  }

  /// 进入画中画小窗。
  Future<void> _enterPip() async {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    final ratio = c.value.aspectRatio > 0 ? c.value.aspectRatio : 16.0 / 9.0;
    final ok = await VideoPip.instance.enter(ratio);
    if (!mounted) return;
    if (!ok) {
      showErrorToast(context, '当前设备或系统不支持画中画');
      return;
    }
    // 进入小窗后原生侧会回调 onPipModeChanged，这里先收起控件。
    setState(() => _inPip = true);
  }

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  // ---------------------------------------------------------------------------
  // 选集
  // ---------------------------------------------------------------------------

  List<VideoItem> get _episodes => widget.episodes;

  /// 切到指定选集。
  ///
  /// 这里用「退出当前播放页 → 重新 push 一个新播放页」，而不是在本页里替换
  /// controller。实测在同一个页面里 dispose 旧控制器再建新的，ExoPlayer 会撞上
  /// Source error；走正常的页面打开路径则稳定。
  Future<void> _switchEpisode(int index, {bool skipProbe = false}) async {
    if (index == _index || index < 0 || index >= _episodes.length || _probing) return;
    var next = _episodes[index];
    // 当前处于转码档位时，切集也用同档位的转码流，保持码率一致。
    final client = _mediaClient;
    if (_currentProfile != null && client != null) {
      next = next.copyWith(
        streamUrl: client.transcodeUri(
          next.id,
          _currentProfile!,
          transcodingUrl: _transcodingUrl,
          mediaSourceId: _mediaSourceId,
          playSessionId: _playSessionId,
        ).toString(),
        bitrateBps: _currentProfile!.bitrate,
      );
    }
    if (!skipProbe) {
      setState(() => _probing = true);
      // 和详情页入口一致：先探测（同时也是一次预热），通过后才切。
      // 直接初始化新视频在 MuMu 上会偶发 Source error。
      final outcome = await VideoProbe.check(next);
      if (!mounted) return;
      setState(() => _probing = false);
      if (!outcome.playable) {
        showErrorToast(context, outcome.error ?? '视频无法播放');
        return;
      }
    }

    final c = _controller;
    if (c != null && c.value.isInitialized) {
      unawaited(_saveProgress(c.value.position.inMilliseconds));
    }
    final nav = Navigator.of(context);
    nav.pop();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    if (!mounted) return;
    await nav.push(noAnimRoute(VideoPlayerPage(
      item: next,
      episodes: _episodes,
      initialIndex: index,
      transcodingUrl: _transcodingUrl,
      mediaSourceId: _mediaSourceId,
      playSessionId: _playSessionId,
      bitrateBps: _bitrateBps,
      profile: _currentProfile,
      canTranscode: _canTranscode,
    )));
  }

  /// 码率选择：按服务端支持的码率生成转码流。
  /// 选「原始」回到直连；选档位则切到服务端转码流。
  Future<void> _pickQuality() async {
    final client = _mediaClient;
    if (client == null) return;
    final picked = await showModalBottomSheet<Object>(
      context: context,
      backgroundColor: const Color(0xFF1C1C1E),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text('切换码率', style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600)),
            ),
            // 原始流选项：用哨兵对象标识「不转码」，以便和「直接关掉弹窗」区分开。
            ListTile(
              dense: true,
              visualDensity: VisualDensity.compact,
              title: const Text('原始（不转码）', style: TextStyle(color: Colors.white, fontSize: 13)),
              trailing: _currentProfile == null ? const Icon(Icons.check_rounded, color: Color(0xFF4FA8FF), size: 18) : null,
              onTap: () => Navigator.of(ctx).pop(_kOriginalSentinel),
            ),
            for (final profile in TranscodeProfile.presets)
              ListTile(
                dense: true,
                visualDensity: VisualDensity.compact,
                title: Text(profile.label, style: const TextStyle(color: Colors.white, fontSize: 13)),
                trailing: _currentProfile?.label == profile.label
                    ? const Icon(Icons.check_rounded, color: Color(0xFF4FA8FF), size: 18)
                    : null,
                onTap: () => Navigator.of(ctx).pop(profile),
              ),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
    // 直接关掉弹窗（返回 null）时什么都不做；选「原始」返回的是哨兵对象。
    if (picked == null || !mounted) return;
    final useOriginal = identical(picked, _kOriginalSentinel);
    final TranscodeProfile? target = useOriginal ? null : picked as TranscodeProfile;
    // 选中的和当前一致就不必换流。
    if (useOriginal && _currentProfile == null) return;
    if (!useOriginal && target?.label == _currentProfile?.label) return;

    // 生成新流地址：原始流用进入本页时保存的地址；档位用服务端转码地址。
    final finalUrl = target == null
        ? _originalStreamUrl
        : client.transcodeUri(
            _item.id,
            target,
            transcodingUrl: _transcodingUrl,
            mediaSourceId: _mediaSourceId,
            playSessionId: _playSessionId,
            tag: _tag,
          ).toString();
    final headers = target == null ? _originalHeaders : client.streamHeaders;

    // 原地换流：只换 controller，不 pop/push 页面。
    // 早先 pop + push 会重建整个播放页，表现为「像刷新了页面」，
    // 统计面板、全屏、倍速等状态全部丢失。
    final old = _controller;
    final resumeAt = old?.value.position ?? Duration.zero;
    final wasPlaying = old?.value.isPlaying ?? true;
    final next = VideoPlayerController.networkUrl(Uri.parse(finalUrl), httpHeaders: headers);
    setState(() {
      _controller = next;
      _currentProfile = target;
      _bitrateBps = target == null ? _originalBitrateBps : target.bitrate;
      _error = null;
    });
    // 旧控制器要等新流就绪后再释放，避免画面闪黑。
    try {
      await next.initialize();
      if (!mounted) {
        await next.dispose();
        return;
      }
      // 续上原来的进度：换流后从头播会丢掉观看位置。
      if (resumeAt > Duration.zero && resumeAt < next.value.duration) {
        await next.seekTo(resumeAt);
      }
      if (!mounted) return;
      setState(() {});
      if (wasPlaying) await next.play();
      if (!mounted) return;
      VideoNotification.instance.bind(next, _item.name);
      // 换流后缓冲会瞬间预读，采样基准必须重置，否则下载速度显示夸张数值。
      _resetSampling();
      _scheduleHide();
      showToast(context, target == null ? '已切换到原始码率' : '已切换到 ${target.label}');
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '视频加载失败：${VideoProbe.friendlyError(e)}');
    } finally {
      // 新流已接管（成功或失败都算），释放旧控制器。
      try {
        await old?.dispose();
      } catch (_) {}
    }
  }

  /// 选集弹窗：当前集高亮，点击即切换。
  Future<void> _pickEpisode() async {
    if (_episodes.length < 2) return;
    final selected = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: const Color(0xFF1C1C1E),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.7),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text('选集（${_episodes.length}）', style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600)),
              ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: _episodes.length,
                  itemBuilder: (context, i) {
                    final current = i == _index;
                    return ListTile(
                      dense: true,
                      visualDensity: VisualDensity.compact,
                      leading: Icon(
                        current ? Icons.play_circle_fill_rounded : Icons.play_circle_outline_rounded,
                        color: current ? const Color(0xFF4FA8FF) : Colors.white54,
                        size: 20,
                      ),
                      title: Text(
                        '${i + 1}. ${_episodes[i].name}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: current ? const Color(0xFF4FA8FF) : Colors.white, fontSize: 13),
                      ),
                      onTap: () => Navigator.of(ctx).pop(i),
                    );
                  },
                ),
              ),
              const SizedBox(height: 6),
            ],
          ),
        ),
      ),
    );
    if (selected == null || !mounted) return;
    await _switchEpisode(selected);
  }

  // ---------------------------------------------------------------------------
  // 手势：竖向 = 左半屏亮度 / 右半屏音量；横向 = 前进后退调进度
  // ---------------------------------------------------------------------------

  void _onPanStart(DragStartDetails details) {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    _panStart = details.localPosition;
    _panKind = 0;
    _volume = c.value.volume;
    _seekBase = c.value.position;
    _panSeekTarget = c.value.position;
    _hideTimer?.cancel();
    if (!_chrome) setState(() => _chrome = true);
    // 读取当前屏幕亮度作为基准。
    unawaited(ScreenBrightness().application.then((v) => _brightness = v).catchError((_) => _brightness));
  }

  void _onPanUpdate(DragUpdateDetails details) {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    final size = MediaQuery.sizeOf(context);
    final offset = details.localPosition - _panStart;
    // 首次移动时按主导方向锁定手势类型，避免斜着滑时在「调进度」和「调音量」间来回跳。
    if (_panKind == 0) {
      if (offset.distance < 12) return;
      _panKind = offset.dx.abs() > offset.dy.abs() ? 3 : (_panStart.dx < size.width / 2 ? 1 : 2);
    }
    if (_panKind == 3) {
      final total = c.value.duration;
      if (total <= Duration.zero) return;
      // 横向拖满整屏 ≈ 90 秒（短视频则等于全长），便于精细定位。
      final span = total.inSeconds <= 120 ? total.inSeconds : 90;
      final deltaMs = (offset.dx / size.width) * span * 1000;
      var target = _seekBase + Duration(milliseconds: deltaMs.round());
      if (target < Duration.zero) target = Duration.zero;
      if (target > total) target = total;
      setState(() {
        _panSeekTarget = target;
        _adjustHint = '${_fmt(target)} / ${_fmt(total)}';
      });
      return;
    }
    final delta = -offset.dy / size.height;
    if (_panKind == 1) {
      final next = (_brightness + delta).clamp(0.0, 1.0);
      setState(() {
        _brightness = next;
        _adjustHint = '亮度 ${(next * 100).round()}%';
      });
      unawaited(ScreenBrightness().setApplicationScreenBrightness(next).catchError((_) {}));
    } else {
      final next = (_volume + delta).clamp(0.0, 1.0);
      setState(() {
        _volume = next;
        _adjustHint = '音量 ${(next * 100).round()}%';
      });
      unawaited(c.setVolume(next));
    }
  }

  void _onPanEnd(DragEndDetails _) {
    final c = _controller;
    // 横向拖动松手时才真正跳转，避免频繁 seek 卡顿。
    if (_panKind == 3 && c != null && _panSeekTarget != _seekBase) {
      unawaited(c.seekTo(_panSeekTarget));
    }
    _panKind = 0;
    // 提示稍作停留后消失。
    Future<void>.delayed(const Duration(milliseconds: 700), () {
      if (mounted) setState(() => _adjustHint = null);
    });
    _scheduleHide();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    // 以实际方向为准：自动旋转进横屏时 _fullscreen 仍为 false，
    // 若用它做 canPop 会导致系统返回键直接退出播放页而非先切竖屏。
    final landscape = MediaQuery.orientationOf(context) == Orientation.landscape;
    final backAction = playerBackAction(landscape: landscape);
    return PopScope(
      // 横屏时返回键先转竖屏，而不是直接退出播放。
      canPop: backAction == PlayerBackAction.exit,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && backAction == PlayerBackAction.toPortrait) {
          unawaited(_setFullscreen(false));
        }
      },
      child: Scaffold(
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
                      ? _buildVideoSurface(controller)
                      : const CircularProgressIndicator(color: Colors.white70),
            ),
            // 手势层：单击显隐控件、双击暂停/播放、上下滑调亮度音量、左右滑调进度。
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  if (_chrome) {
                    setState(() => _chrome = false);
                    _hideTimer?.cancel();
                  } else {
                    _showChrome();
                  }
                },
                onDoubleTap: _togglePlay,
                onPanStart: _onPanStart,
                onPanUpdate: _onPanUpdate,
                onPanEnd: _onPanEnd,
                child: const SizedBox.expand(),
              ),
            ),
            // 亮度/音量调节提示。
            if (_adjustHint != null)
              Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.6), borderRadius: BorderRadius.circular(10)),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _panKind == 3
                            ? Icons.fast_forward_rounded
                            : (_panKind == 1 ? Icons.brightness_6_rounded : Icons.volume_up_rounded),
                        color: Colors.white,
                        size: 20,
                      ),
                      const SizedBox(width: 8),
                      Text(_adjustHint!, style: const TextStyle(color: Colors.white, fontSize: 13)),
                    ],
                  ),
                ),
              ),
            // 小窗里只留视频画面：控件、统计面板、选集入口全部收起。
            if (_chrome && !_inPip) _buildTopBar(),
            if (_chrome && !_inPip) _buildControls(controller),
            // 统计面板常驻：只受自身开关控制，不跟随控件自动隐藏。
            if (_statsVisible && !_inPip) _buildStatsPanel(),
            if (_chrome && !_inPip && _episodes.length >= 2) _buildEpisodeButton(),
            // 横屏时左侧垂直居中靠边显示方向锁定按钮。
            if (_chrome && !_inPip && MediaQuery.orientationOf(context) == Orientation.landscape)
              Positioned(
                left: 10,
                top: 0,
                bottom: 0,
                child: Center(
                  child: Material(
                    color: Colors.black.withValues(alpha: 0.45),
                    shape: const CircleBorder(),
                    child: IconButton(
                      tooltip: _locked ? '解除锁定' : '锁定方向',
                      icon: Icon(_locked ? Icons.lock_rounded : Icons.lock_open_rounded, color: _locked ? const Color(0xFF4FA8FF) : Colors.white, size: 20),
                      onPressed: _toggleLock,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 视频画面：按当前比例模式铺放。
  ///
  /// - 适应：保持宽高比完整显示，四周可能留黑边（默认行为）。
  /// - 填充：保持宽高比铺满，超出部分裁掉。
  /// - 拉伸：铺满整个区域，不保持宽高比（画面会变形）。
  Widget _buildVideoSurface(VideoPlayerController controller) {
    // 关键：VideoPlayer 必须拿到「有确定尺寸的紧约束」才能正常渲染。
    // 旧实现用 FittedBox 直接包 VideoPlayer，FittedBox 给的是无界约束，
    // VideoPlayer 在无界约束下尺寸塌成 0 → 画面黑屏（声音照常）。
    // 现在先算好画面矩形，再用 Positioned.fromRect + SizedBox.expand 给紧约束。
    return LayoutBuilder(
      builder: (context, constraints) {
        final box = constraints.biggest;
        final rect = videoSurfaceRect(
          mode: _fitMode,
          aspectRatio: controller.value.aspectRatio,
          box: box,
        );
        // 外层 ClipRect 裁掉 cover 模式超出视口的画面，实现「铺满并裁剪」。
        return ClipRect(
          child: SizedBox.fromSize(
            size: box,
            child: Stack(
              children: [
                Positioned.fromRect(
                  rect: rect,
                  child: SizedBox.expand(child: VideoPlayer(controller)),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildTopBar() {
    // 顶栏背景延伸覆盖状态栏/摄像头区域，横屏时不会出现「控件没盖住」的遮罩边。
    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      child: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xE6000000), Color(0x66000000), Colors.transparent],
            stops: [0, 0.6, 1],
          ),
        ),
        child: SafeArea(
          bottom: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 22),
            child: Row(
              children: [
                IconButton(
                  // 按「实际屏幕方向」决定返回语义，而不是 _fullscreen 标志：
                  // 自动旋转进入横屏时 _fullscreen 仍为 false，用它会直接退出而非切竖屏。
                  icon: Icon(
                    playerBackAction(landscape: MediaQuery.orientationOf(context) == Orientation.landscape) == PlayerBackAction.toPortrait
                        ? Icons.screen_rotation_alt_rounded
                        : Icons.arrow_back_ios_new_rounded,
                    color: Colors.white,
                  ),
                  onPressed: () {
                    final action = playerBackAction(landscape: MediaQuery.orientationOf(context) == Orientation.landscape);
                    if (action == PlayerBackAction.toPortrait) {
                      unawaited(_setFullscreen(false));
                    } else {
                      Navigator.of(context).maybePop();
                    }
                  },
                ),
                // 标题过长时自动滚动显示，避免被截断。
                Expanded(
                  child: _MarqueeTitle(
                    text: _item.name,
                    style: const TextStyle(color: Colors.white, fontSize: 15),
                  ),
                ),
                if (_pipSupported)
                  IconButton(
                    tooltip: '画中画',
                    icon: const Icon(Icons.picture_in_picture_alt_rounded, color: Colors.white),
                    onPressed: _enterPip,
                  ),
                IconButton(
                  tooltip: _statsVisible ? '统计面板已打开' : '显示统计',
                  icon: const Icon(Icons.info_outline_rounded, color: Colors.white),
                  // 面板已打开时点击无效（空回调），但保持白色不变色；
                  // 关闭请用面板自身的 X。
                  onPressed: _statsVisible
                      ? () {}
                      : () {
                          setState(() => _statsVisible = true);
                          // 打开面板时重置采样基准：此刻缓冲可能刚跳变过，
                          // 不重置的话首个读数会是夸张的预读量。
                          _resetSampling();
                        },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 左上角的统计面板：分辨率 / 位置 / 倍速 / 缓冲 / 码率 / 实时读取速度。
  Widget _buildStatsPanel() {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return const SizedBox.shrink();
    return Positioned(
      left: 12,
      top: MediaQuery.paddingOf(context).top + 56,
      child: ValueListenableBuilder<VideoPlayerValue>(
        valueListenable: c,
        builder: (context, value, _) {
          final size = value.size;
          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.74),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(
                      width: 62,
                      child: Text('播放统计', style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600)),
                    ),
                    InkWell(
                      onTap: () {
                        setState(() => _statsVisible = false);
                        _scheduleHide();
                      },
                      child: const Padding(
                        padding: EdgeInsets.all(2),
                        child: Icon(Icons.close_rounded, color: Colors.white70, size: 15),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                _statRow('分辨率', size.width > 0 ? '${size.width.toInt()}×${size.height.toInt()}' : '—'),
                _statRow('位置', '${_fmt(value.position)} / ${_fmt(value.duration)}'),
                _statRow('倍速', '${_speed}x'),
                _statRow('缓冲', '领先 ${_fmt(_bufferAhead)}'),
                _statRow('码率', _fmtBitrate(_bitrate)),
                _statRow('下载速度', _fmtBytes(_netSpeed)),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _statRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 62,
            child: Text(label, style: const TextStyle(color: Colors.white60, fontSize: 11.5)),
          ),
          Text(value, style: const TextStyle(color: Colors.white, fontSize: 11.5, fontFeatures: [FontFeature.tabularFigures()])),
        ],
      ),
    );
  }

  /// 右下角的选集入口：同目录视频 >= 2 个时才出现。
  Widget _buildEpisodeButton() {
    return Positioned(
      right: 14,
      bottom: MediaQuery.paddingOf(context).bottom + 96,
      child: Material(
        color: Colors.black.withValues(alpha: 0.45),
        shape: const CircleBorder(),
        child: IconButton(
          tooltip: '选集',
          icon: const Icon(Icons.playlist_play_rounded, color: Colors.white, size: 22),
          onPressed: _pickEpisode,
        ),
      ),
    );
  }

  Widget _buildControls(VideoPlayerController? controller) {
    final initialized = controller != null && controller.value.isInitialized;
    if (!initialized) return const SizedBox.shrink();
    // 监听 controller：播放时 position 变化会重建这里，进度条与时间才会跟着走。
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: ValueListenableBuilder<VideoPlayerValue>(
        valueListenable: controller,
        builder: (context, value, _) {
          final playing = value.isPlaying;
          final position = value.position;
          final duration = value.duration;
          // 拖动期间用预览值，忽略 position 流回写，否则会被拉回去。
          final shown = _seeking ? _seekTarget : position;
          return Container(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.transparent, Color(0x99000000), Color(0xE6000000)],
                stops: [0, 0.45, 1],
              ),
            ),
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 26, 14, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Text(_fmt(shown), style: const TextStyle(color: Colors.white, fontSize: 11)),
                        Expanded(
                          child: Slider(
                            value: duration.inMilliseconds > 0
                                ? shown.inMilliseconds.clamp(0, duration.inMilliseconds).toDouble()
                                : 0,
                            max: duration.inMilliseconds > 0 ? duration.inMilliseconds.toDouble() : 1,
                            onChangeStart: (_) {
                              _hideTimer?.cancel();
                              setState(() {
                                _seeking = true;
                                _seekTarget = position;
                              });
                            },
                            onChanged: (v) => setState(() => _seekTarget = Duration(milliseconds: v.toInt())),
                            onChangeEnd: (v) {
                              final target = Duration(milliseconds: v.toInt());
                              unawaited(controller.seekTo(target));
                              unawaited(_saveProgress(target.inMilliseconds));
                              setState(() {
                                _seekTarget = target;
                                _seeking = false;
                              });
                              _scheduleHide();
                            },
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
                        IconButton(icon: Icon(playing ? Icons.pause_circle_filled_rounded : Icons.play_circle_filled_rounded, color: Colors.white, size: 32), onPressed: _togglePlay),
                        Row(
                          children: [
                            // 画面比例只在横屏时有意义（竖屏时画面本就窄，切换收益低），
                            // 放在下方控制栏与倍速、码率并列。
                            if (MediaQuery.orientationOf(context) == Orientation.landscape)
                              TextButton(
                                onPressed: _pickFitMode,
                                child: Text(_fitMode.label, style: const TextStyle(color: Colors.white, fontSize: 13)),
                              ),
                            // 只要服务端能转码就显示码率入口；拿不到数值时用「码率」占位，
                            // 否则用户会以为没有码率切换功能。
                            if (_canTranscode)
                              TextButton(
                                onPressed: _pickQuality,
                                child: Text(
                                  _bitrateLabel().isEmpty ? '码率' : _bitrateLabel(),
                                  style: const TextStyle(color: Colors.white, fontSize: 13),
                                ),
                              ),
                            TextButton(
                              onPressed: _pickSpeed,
                              child: Text('${_speed}x', style: const TextStyle(color: Colors.white, fontSize: 13)),
                            ),
                            IconButton(
                              icon: Icon(
                                MediaQuery.orientationOf(context) == Orientation.landscape ? Icons.fullscreen_exit_rounded : Icons.fullscreen_rounded,
                                color: Colors.white,
                              ),
                              onPressed: () => unawaited(_setFullscreen(MediaQuery.orientationOf(context) != Orientation.landscape)),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 标题过长时自动来回滚动（跑马灯），避免被截断。
class _MarqueeTitle extends StatefulWidget {
  final String text;
  final TextStyle style;
  const _MarqueeTitle({required this.text, required this.style});

  @override
  State<_MarqueeTitle> createState() => _MarqueeTitleState();
}

class _MarqueeTitleState extends State<_MarqueeTitle> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(vsync: this, duration: const Duration(seconds: 6));
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    // 首帧渲染后测量是否需要滚动；需要则启动往返动画。
    WidgetsBinding.instance.addPostFrameCallback((_) => _startIfNeeded());
  }

  Future<void> _startIfNeeded() async {
    if (!mounted || !_scroll.hasClients) return;
    if (_scroll.position.maxScrollExtent <= 0) return;
    await _ctrl.forward();
    if (!mounted) return;
    await _ctrl.reverse();
    if (!mounted) return;
    // 循环滚动，保留 1 秒停留。
    await Future<void>.delayed(const Duration(seconds: 1));
    if (mounted) _startIfNeeded();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      controller: _scroll,
      scrollDirection: Axis.horizontal,
      physics: const NeverScrollableScrollPhysics(),
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (context, child) {
          // 动画进度映射到滚动偏移。
          if (_scroll.hasClients) {
            final max = _scroll.position.maxScrollExtent;
            _scroll.jumpTo(max * _ctrl.value);
          }
          return child!;
        },
        child: Text(widget.text, maxLines: 1, softWrap: false, style: widget.style),
      ),
    );
  }
}
