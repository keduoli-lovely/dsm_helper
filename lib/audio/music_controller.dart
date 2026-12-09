import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../dsm/models.dart';
import 'audio_handler.dart';
import 'track_extras.dart';

/// 全局音乐播放控制器。
///
/// 实际播放交给 [DsmAudioHandler]（audio_service），这样退出播放页后音乐继续，
/// 通知栏也有播放控件；本类只负责业务状态（当前曲目、封面、歌词）并对外广播。
class MusicController extends ChangeNotifier {
  MusicController._();
  static final MusicController instance = MusicController._();

  DsmAudioHandler? _handler;
  final List<StreamSubscription<dynamic>> _subs = [];

  /// 全局 audio_service handler（供视频通知复用同一个 MediaSession）。
  DsmAudioHandler? get handler => _handler;

  bool _inited = false;
  FileEntry? _track;
  List<FileEntry> _playlist = const [];
  int _index = 0;

  bool _playing = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  String? _error;

  /// 同目录下的封面图与歌词（由曲目信息加载器写入）。
  String? _coverUrl;
  String? _lyrics;

  /// 音频文件内嵌的封面（优先级高于同目录图片文件）。
  Uint8List? _coverBytes;

  /// 曲目信息加载器：从来源读取内嵌封面 / 同目录封面 / 歌词。
  ///
  /// 由 AppState 注入（需要 service 与会话头），不依赖任何页面，
  /// 因此通知栏 / 悬浮条切歌时也能加载并发布新曲目的封面。
  Future<TrackExtras> Function(FileEntry entry)? _extrasResolver;

  void setExtrasResolver(Future<TrackExtras> Function(FileEntry entry) resolver) {
    _extrasResolver = resolver;
  }

  /// 当前曲目已经触发过信息加载的标识，避免同一次播放重复读取。
  String _extrasRequestedFor = '';

  /// 有多少个视频页面正在暂停音乐（详情页 → 播放页可能同时存在）。
  /// 用计数而非布尔值，避免内层页面退出时提前恢复音乐。
  int _videoPauseDepth = 0;

  /// 第一层视频页面进入前音乐是否在播（决定是否需要在退出后恢复）。
  bool _wasPlayingBeforeVideo = false;

  /// 音乐播放页是否在前台（在前台时悬浮按钮隐藏，避免遮挡播放页控件）。
  bool _pageOpen = false;
  bool get pageOpen => _pageOpen;
  void setPageOpen(bool value) {
    if (_pageOpen == value) return;
    _pageOpen = value;
    notifyListeners();
  }

  FileEntry? get track => _track;
  List<FileEntry> get playlist => _playlist;
  int get index => _index;
  bool get playing => _playing;
  Duration get position => _position;
  Duration get duration => _duration;
  String? get error => _error;
  String? get coverUrl => _coverUrl;
  String? get lyrics => _lyrics;
  Uint8List? get coverBytes => _coverBytes;
  bool get hasTrack => _track != null;

  /// 绑定已初始化的 audio_service handler。
  ///
  /// 注意：不能订阅 `handler.playbackState` 来推导音乐状态——视频播放时
  /// 会借用同一个 MediaSession 发布自己的状态，订阅它会让音乐状态被污染
  /// （表现为「控件显示暂停但实际还在播」）。这里改为直接向 handler 查询。
  void attach(DsmAudioHandler handler) {
    if (_inited) return;
    _inited = true;
    _handler = handler;
    // 通知栏 / 耳机线控的上一首、下一首与播完续播，都回到这里按播放列表切歌。
    handler.onSkip = (delta) => delta < 0 ? previous() : next();
    handler.onCompleted = onTrackCompleted;
    // 通知栏点「关闭播放」：同步清空悬浮条与当前曲目。
    handler.onClosed = () {
      if (_track == null) return;
      _track = null;
      _playing = false;
      _position = Duration.zero;
      _duration = Duration.zero;
      _playlist = const [];
      _coverUrl = null;
      _lyrics = null;
      _coverBytes = null;
      _syncQueue();
      notifyListeners();
    };
    _subs.add(handler.mediaItem.listen((item) {
      // 通知栏点「关闭」会把媒体项清空，这里同步清掉悬浮条状态。
      if (item == null) {
        if (_track != null) {
          _track = null;
          _playing = false;
          _position = Duration.zero;
          _duration = Duration.zero;
          _playlist = const [];
          _coverUrl = null;
          _lyrics = null;
          _coverBytes = null;
          notifyListeners();
        }
        return;
      }
      final d = item.duration;
      if (d != null && d != _duration) {
        _duration = d;
        notifyListeners();
      }
    }));
  }

  /// 音乐当前是否真的在播放（以播放器为准，不受通知栏状态影响）。
  Future<bool> refreshPlaying() async {
    final actual = await _handler?.isActuallyPlaying() ?? false;
    if (actual != _playing) {
      _playing = actual;
      notifyListeners();
    }
    return actual;
  }

  /// 轮询同步播放进度与状态（悬浮按钮、播放页用）。
  Future<void> syncFromPlayer() async {
    final handler = _handler;
    if (handler == null || _track == null) return;
    final pos = await handler.currentPosition();
    final playing = await handler.isActuallyPlaying();
    var changed = false;
    if (pos != _position) {
      _position = pos;
      changed = true;
    }
    if (playing != _playing) {
      _playing = playing;
      changed = true;
    }
    if (changed) notifyListeners();
  }

  /// 视频开始播放时暂停音乐，并记下「原本在播」以便退出后恢复。
  Future<void> pauseForVideo() async {
    final handler = _handler;
    if (handler == null || _track == null) return;
    // 已经被上层视频页面暂停时，内层页面只是增加计数，不重复操作播放器。
    final shouldResume = _videoPauseDepth == 0 && await refreshPlaying();
    if (_videoPauseDepth == 0) {
      _wasPlayingBeforeVideo = shouldResume;
      if (shouldResume) {
        // 用强制通道，避免此时 transport 已被视频接管、pause 被转发给视频。
        await handler.forcePauseMusic();
      }
    }
    _videoPauseDepth++;
    _playing = false;
    notifyListeners();
  }

  /// 视频退出后：若此前在播则恢复，并重新发布音乐的通知栏控件。
  Future<void> resumeAfterVideo() async {
    final handler = _handler;
    if (handler == null || _track == null) return;
    if (_videoPauseDepth == 0) {
      // 没有视频页面在暂停音乐：校正一次缓存，避免「显示播放、实际暂停」。
      await syncFromPlayer();
      return;
    }
    _videoPauseDepth--;
    if (_videoPauseDepth == 0 && _wasPlayingBeforeVideo) {
      // 最后一层视频页面退出：恢复音乐。
      final playing = await handler.forcePlayMusic();
      // 以播放器真实状态为准，不再乐观地写成 true。
      _playing = playing;
      notifyListeners();
    } else if (_videoPauseDepth == 0) {
      await syncFromPlayer();
    }
    // 把通知栏控件切回音乐。
    await handler.republishMusic();
  }

  /// 播放指定曲目；[url] 由调用方用 service 生成（带会话参数）。
  ///
  /// [resolveUrl] 用于之后切歌（上一首 / 下一首 / 播完自动续播）时生成地址：
  /// 不同来源（DSM 文件夹 / Navidrome）规则不同，由调用方注入并在此记住。
  /// [canShare] 表示该来源能否拿到 DSM 文件路径（决定播放页是否显示分享）。
  Future<void> play(
    FileEntry entry,
    String url, {
    List<FileEntry>? playlist,
    int index = 0,
    String Function(FileEntry entry)? resolveUrl,
    bool? canShare,
  }) async {
    final handler = _handler;
    _track = entry;
    if (playlist != null) {
      _playlist = playlist;
      _index = index;
    }
    if (resolveUrl != null) _resolveUrl = resolveUrl;
    if (canShare != null) _canShare = canShare;
    _position = Duration.zero;
    _duration = Duration.zero;
    _error = null;
    // 换曲时清掉上一首的封面与歌词；但新曲目自带的封面（Navidrome）
    // 要立即传给通知栏，否则通知栏会一直显示上一首的背景 / 空白。
    final artUri = entry.coverUrl.trim();
    _coverUrl = artUri.isEmpty ? null : artUri;
    if (_coverUrl != null) {
      final uri = Uri.tryParse(_coverUrl!);
      if (uri != null) {
        _coverUrl = uri.replace(queryParameters: {
          ...uri.queryParameters,
          '_track': entry.path.hashCode.abs().toString(),
        }).toString();
      }
    }
    _lyrics = null;
    _coverBytes = null;
    // 切歌 / 首次播放都要主动加载新曲目的封面与歌词。这一步不再放在播放页，
    // 否则通知栏、悬浮条切歌（播放页不在前台）时封面永远不会更新。
    _extrasRequestedFor = '';
    unawaited(_requestExtras(entry));
    notifyListeners();
    _syncQueue();
    if (handler == null) {
      _error = '播放服务未初始化';
      notifyListeners();
      return;
    }
    try {
      await handler.startPlayback(
        title: entry.name,
        url: url,
        artist: entry.owner,
        album: entry.subtitle,
        artUri: _coverUrl,
      );
    } catch (e) {
      _error = '播放失败：$e';
      notifyListeners();
    }
  }

  /// 当前来源的地址生成器与「能否分享」（随最近一次 [play] 记住）。
  String Function(FileEntry entry)? _resolveUrl;
  bool _canShare = true;

  /// 当前来源是否支持创建 DSM 共享链接。
  bool get canShare => _canShare;

  /// 是否有上一首 / 下一首。
  bool get hasPrevious => _playlist.isNotEmpty && _index > 0;
  bool get hasNext => _playlist.isNotEmpty && _index < _playlist.length - 1;

  /// 生成某首曲目的播放地址。
  ///
  /// 优先用调用方注入的规则；没有规则时只有 DSM 路径（以 / 开头）能兜底——
  /// 由页面补上 service；这里无法生成时返回空串，调用方据此跳过。
  String urlOf(FileEntry entry) => _resolveUrl?.call(entry) ?? '';

  /// 把「是否有上一首 / 下一首」同步给通知栏，决定按钮是否出现。
  void _syncQueue() {
    _handler?.setQueue(hasPrevious: hasPrevious, hasNext: hasNext);
  }

  /// 切到播放列表里的第 [target] 首（越界时不动）。
  Future<void> jumpTo(int target) async {
    if (target < 0 || target >= _playlist.length) return;
    final entry = _playlist[target];
    final url = urlOf(entry);
    if (url.isEmpty) return;
    _index = target;
    await play(entry, url, playlist: _playlist, index: target);
  }

  /// 上一首。
  Future<void> previous() async {
    if (!hasPrevious) return;
    await jumpTo(_index - 1);
  }

  /// 下一首；到列表末尾时不动（由调用方决定是否循环）。
  Future<void> next() async {
    if (!hasNext) return;
    await jumpTo(_index + 1);
  }

  /// 当前曲目播完：有下一首就自动续播。
  Future<void> onTrackCompleted() async {
    if (hasNext) await next();
  }

  /// 读取当前曲目的封面与歌词，并发布到通知栏 / 悬浮条。
  ///
  /// 由 [play] 在切歌时自动调用；播放页也复用它，不再自己读文件。
  Future<void> _requestExtras(FileEntry entry) async {
    if (_extrasRequestedFor == entry.path) return;
    _extrasRequestedFor = entry.path;
    final resolver = _extrasResolver;
    if (resolver == null) return;
    try {
      final extras = await resolver(entry);
      // 读取期间可能已经切歌：只把结果写给仍在播放的这首。
      if (_track?.path != entry.path || extras.isEmpty) return;
      applyExtras(extras);
    } catch (_) {
      // 读取失败不影响播放，保留占位封面。
    }
  }

  /// 播放页重进 / 补加载时显式调用（无加载器时静默跳过）。
  Future<void> ensureExtras(FileEntry entry) => _requestExtras(entry);

  /// 把读到的封面与歌词写入状态并发布到通知栏。
  void applyExtras(TrackExtras extras) {
    setExtras(
      coverUrl: extras.coverUrl,
      lyrics: extras.lyrics,
      coverBytes: extras.coverBytes,
    );
  }

  /// 写入同目录读取到的封面与歌词。
  void setExtras({String? coverUrl, String? lyrics, Uint8List? coverBytes}) {
    if (coverUrl != null) {
      _coverUrl = coverUrl;
      // 同目录封面也同步到通知栏（内嵌封面优先，不覆盖）。
      if (_coverBytes == null) {
        final uri = Uri.tryParse(coverUrl);
        if (uri != null) {
          // 带曲目标识，避免通知栏复用上一首封面的缓存。
          final unique = uri.replace(queryParameters: {
            ...uri.queryParameters,
            '_track': (_track?.path ?? '').hashCode.abs().toString(),
          });
          unawaited(_handler?.updateArtwork(unique));
        }
      }
    }
    if (lyrics != null) _lyrics = lyrics;
    if (coverBytes != null) {
      _coverBytes = coverBytes;
      // 内嵌封面写成本地临时文件，让通知栏也能显示它。
      unawaited(_publishArtwork(coverBytes));
    }
    notifyListeners();
  }

  /// 把封面字节写到应用临时目录，并同步到通知栏。
  ///
  /// 文件名必须随曲目变化：早先固定写 `now_playing_cover.jpg`，
  /// Uri 不变，Android 媒体通知会复用缓存里的旧图，表现为「切歌背景不换」。
  Future<void> _publishArtwork(Uint8List bytes) async {
    try {
      final dir = await getTemporaryDirectory();
      final key = '${_track?.path ?? 'cover'}-${bytes.length}-${bytes.firstOrNull ?? 0}';
      final name = 'cover_${key.hashCode.abs()}.jpg';
      final file = File('${dir.path}${Platform.pathSeparator}$name');
      if (!await file.exists()) await file.writeAsBytes(bytes, flush: true);
      await _handler?.updateArtwork(Uri.file(file.path));
    } catch (_) {
      // 写文件失败不影响播放与界面封面。
    }
  }

  Future<void> togglePlay() async {
    final handler = _handler;
    if (handler == null) return;
    if (_playing) {
      await handler.pause();
    } else {
      await handler.play();
    }
  }

  Future<void> seek(Duration target) async {
    await _handler?.seek(target);
  }

  /// 停止并清空当前曲目（悬浮按钮的「关闭播放」）。
  Future<void> stopAndClear() async {
    await _handler?.stop();
    _track = null;
    _playlist = const [];
    _index = 0;
    _playing = false;
    _position = Duration.zero;
    _duration = Duration.zero;
    _coverUrl = null;
    _lyrics = null;
    _coverBytes = null;
    _error = null;
    _syncQueue();
    notifyListeners();
  }

  @override
  void dispose() {
    for (final sub in _subs) {
      sub.cancel();
    }
    _subs.clear();
    super.dispose();
  }
}
