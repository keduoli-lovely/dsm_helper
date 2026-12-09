import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../dsm/dsm_client.dart';
import '../dsm/models.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/app_icon_tile.dart';
import '../widgets/feedback.dart';
import '../widgets/marquee_text.dart';
import '../widgets/share_sheet.dart';
import '../widgets/surfaces.dart';
import '../widgets/ui_kit.dart';
import 'lyric_parser.dart';
import 'music_controller.dart';

/// 音乐播放页：唱机造型 + 进度 + 歌词 + 上一首/下一首 + 分享。
///
/// 播放实例在 [MusicController]（全局），退出本页不会停止播放，
/// 由 [MiniMusicBar] 悬浮按钮继续提供控制。
class AudioPlayerPage extends StatefulWidget {
  final List<FileEntry> tracks;
  final int initialIndex;

  /// 流地址生成器：不同来源（DSM 文件夹 / Navidrome）地址规则不同，
  /// 由调用方传入。缺省用 DSM 的下载接口。
  final String Function(FileEntry entry)? urlBuilder;

  /// 是否支持分享（需要能拿到 DSM 文件路径）。
  /// Navidrome 等外部来源拿不到路径，传 false 时不显示分享按钮。
  final bool canShare;

  const AudioPlayerPage({
    super.key,
    required this.tracks,
    this.initialIndex = 0,
    this.urlBuilder,
    this.canShare = true,
  });

  @override
  State<AudioPlayerPage> createState() => _AudioPlayerPageState();
}

class _AudioPlayerPageState extends State<AudioPlayerPage> with SingleTickerProviderStateMixin {
  final MusicController _music = MusicController.instance;

  /// 播放时缓慢旋转的唱片。
  late final AnimationController _spin = AnimationController(vsync: this, duration: const Duration(seconds: 16));

  /// 是否显示歌词面板。
  bool _showLyrics = false;

  /// 轮询播放器真实状态的计时器。
  Timer? _syncTimer;

  /// 歌词列表滚动控制器：随高亮行自动滚动。
  final ScrollController _lyricScroll = ScrollController();

  /// 上一次滚动到的歌词行，避免每行重复触发动画。
  int _lastLyricLine = -1;

  /// 曲目被「关闭播放」清空后，避免重复触发退出。
  bool _closing = false;

  /// 页面刚打开、曲目还没开始播的这段时间。
  ///
  /// initState 里 `setPageOpen(true)` 会立刻通知监听者，此时曲目尚未设置；
  /// 不加区分的话 `_onMusicChanged` 会把「还没有曲目」当成「被关闭播放」，
  /// 页面一打开就被弹掉。
  bool _starting = true;

  @override
  void initState() {
    super.initState();
    _music.addListener(_onMusicChanged);
    // 播放页在前台：隐藏悬浮按钮，并轮询同步播放器的真实状态。
    _music.setPageOpen(true);
    _syncTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      unawaited(_music.syncFromPlayer());
    });
    unawaited(_start());
  }

  @override
  void dispose() {
    _syncTimer?.cancel();
    // 先摘掉监听再改全局状态：setPageOpen 会广播，此时本页已卸载，
    // 再回调到 _onMusicChanged 的 setState 会抛「State 已销毁」。
    _music.removeListener(_onMusicChanged);
    _music.setPageOpen(false);
    _spin.dispose();
    _lyricScroll.dispose();
    // 不停止播放：退出页面后音乐继续，由悬浮按钮控制。
    super.dispose();
  }

  void _onMusicChanged() {
    if (!mounted) return;
    // 从通知栏「关闭播放」后当前曲目被清空，播放页没有意义，直接退回上一页。
    // 刚打开、尚未开始播放时不算（见 _starting）。
    if (!_music.hasTrack && !_closing && !_starting) {
      _closing = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).maybePop();
      });
      return;
    }
    final playing = _music.playing;
    if (playing && !_spin.isAnimating) {
      unawaited(_spin.repeat());
    } else if (!playing && _spin.isAnimating) {
      _spin.stop();
    }
    // 曲目变了（通知栏切歌 / 播完自动续播）：controller 已在 play() 时加载封面，
    // 这里只做一次兜底（例如进程重建后直接进播放页的情况）。
    final track = _music.track;
    if (track != null && track.path != _extrasForPath) {
      _extrasForPath = track.path;
      unawaited(_music.ensureExtras(track));
    }
    // 歌词行变化：把当前行滚动到可见区域。
    _maybeScrollLyrics();
    setState(() {});
  }

  /// 已读取过封面 / 歌词的曲目路径，避免同一首重复读取。
  String _extrasForPath = '';

  Future<void> _start() async {
    if (widget.tracks.isEmpty) return;
    final entry = widget.tracks[widget.initialIndex];
    try {
      // 从悬浮按钮重新进入时，当前曲目可能正在播放：此时只接管界面，
      // 不能重新 play，否则进度会归零并重新缓冲。
      final current = _music.track;
      if (current != null && current.path == entry.path) {
        // 仅补齐封面与歌词（若此前未读到）。
        if (_music.coverUrl == null && _music.coverBytes == null && _music.lyrics == null) {
          _extrasForPath = entry.path;
          unawaited(_music.ensureExtras(entry));
        }
        return;
      }
      await _music.play(
        entry,
        _urlOf(entry),
        playlist: widget.tracks,
        index: widget.initialIndex,
        // 记住地址规则与能否分享：通知栏切歌、从悬浮条重开播放页都靠它。
        resolveUrl: _urlOf,
        canShare: _canShare(entry),
      );
      // 封面与歌词由 controller 在 play() 中统一加载，这里只记录已处理路径。
      _extrasForPath = entry.path;
    } finally {
      _starting = false;
    }
  }

  /// 当前来源能否分享：调用方允许，且条目确实是 DSM 路径。
  bool _canShare(FileEntry entry) => widget.canShare && entry.path.startsWith('/');

  /// 生成某首曲目的播放地址。
  ///
  /// 优先用调用方给的规则；其次用上次播放时记住的规则（从悬浮条重开时没有调用方）；
  /// 都没有时，DSM 路径（以 / 开头）走下载接口兜底。
  String _urlOf(FileEntry entry) {
    final builder = widget.urlBuilder;
    if (builder != null) return builder(entry);
    final remembered = _music.urlOf(entry);
    if (remembered.isNotEmpty) return remembered;
    if (!entry.path.startsWith('/')) return '';
    final service = context.read<AppState>().service;
    return service == null ? '' : service.downloadUri(entry.path, open: true).toString();
  }

  /// 上一首 / 下一首：切歌后补齐封面与歌词。
  Future<void> _skip(int delta) async {
    final target = _music.index + delta;
    if (target < 0 || target >= _music.playlist.length) return;
    await _music.jumpTo(target);
    // 切歌后的封面 / 歌词由 _onMusicChanged 统一补齐。
  }

  /// 创建 DSM 共享链接。仅在来源能提供 DSM 文件路径时可用。
  Future<void> _share() async {
    final entry = _music.track;
    final service = context.read<AppState>().service;
    if (entry == null || service == null || !_canShare(entry)) return;
    final options = await showShareOptions(context, fileName: entry.name);
    if (options == null || !mounted) return;
    final expireDate = options.days <= 0 ? null : DateTime.now().add(Duration(days: options.days));
    try {
      final link = await service.createSharingLink(
        entry.path,
        password: options.password,
        expireDate: expireDate,
        expireTimes: options.times,
      );
      if (!mounted) return;
      await Clipboard.setData(ClipboardData(text: link.url));
      if (!mounted) return;
      showToast(context, '共享链接已创建并复制');
    } on DsmException catch (e) {
      if (mounted) showErrorToast(context, e.message);
    } catch (e) {
      if (mounted) showErrorToast(context, '创建共享链接失败：$e');
    }
  }

  /// 唱机 / 歌词视图互切。进入歌词时强制滚回当前播放行。
  void _toggleView() {
    setState(() => _showLyrics = !_showLyrics);
    if (_showLyrics) {
      _lastLyricLine = -1;
      WidgetsBinding.instance.addPostFrameCallback((_) => _maybeScrollLyrics());
    }
  }

  /// 长按某一行歌词：记住文本并弹出复制/分享菜单。
  void _onLyricLongPress(String text) {
    if (text.isEmpty || text == '♪') return;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (_) => _LyricActionsSheet(
        text: text,
        song: _music.track?.name ?? '',
        onCopy: () async {
          await Clipboard.setData(ClipboardData(text: text));
          if (mounted) showToast(context, '歌词已复制');
        },
        onShare: () {
          final song = _music.track?.name ?? '';
          unawaited(SharePlus.instance.share(ShareParams(text: lyricShareText(song: song, lyric: text), subject: song.isEmpty ? null : song)));
        },
      ),
    );
  }

  /// 歌词行高与可视区高度：用于计算自动滚动位置。
  static const _lyricItemExtent = 34.0;
  static const _lyricViewport = 300.0;

  /// 把当前播放时间所在歌词行滚动到可视区中央。
  ///
  /// 用 [lyricScrollOffset] 计算目标偏移，只在行号变化时动画，避免每 500ms
  /// 的进度轮询都重复滚动。用户手动滑动歌词时同样会被下一拍校正——这是
  /// 期望行为（当前行优先）。
  void _maybeScrollLyrics() {
    if (!_showLyrics || !_lyricScroll.hasClients) return;
    final lines = parseLyrics(_music.lyrics ?? '');
    if (lines.isEmpty) return;
    final active = activeLyricIndex(lines, _music.position);
    if (active < 0 || active == _lastLyricLine) return;
    _lastLyricLine = active;
    final offset = lyricScrollOffset(
      activeIndex: active,
      itemCount: lines.length,
      itemExtent: _lyricItemExtent,
      viewportHeight: _lyricViewport,
    );
    _lyricScroll.animateTo(
      offset,
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOut,
    );
  }

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final entry = _music.track ?? (widget.tracks.isEmpty ? null : widget.tracks[widget.initialIndex]);
    final progress = _music.duration.inMilliseconds > 0
        ? (_music.position.inMilliseconds / _music.duration.inMilliseconds).clamp(0.0, 1.0)
        : 0.0;
    final hasLyrics = (_music.lyrics ?? '').trim().isNotEmpty;
    // 顶部标题栏显示「当前播放的一行歌词」：限制在 Expanded 宽度内，
    // 歌词过长时用跑马灯滚动；没有歌词/还没到第一行时回退显示歌曲名。
    final lyricLines = hasLyrics ? parseLyrics(_music.lyrics ?? '') : const <LyricLine>[];
    final currentLyric = currentLyricText(lyricLines, _music.position);
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: PageScaffold(
        child: Column(
          children: [
            DetailHeader(
              title: currentLyric.isNotEmpty ? currentLyric : (entry?.name ?? '音乐'),
              titleWidget: currentLyric.isNotEmpty
                  ? Align(
                      alignment: Alignment.centerLeft,
                      child: MarqueeText(text: currentLyric, style: context.texts.headlineSmall),
                    )
                  : null,
              subtitle: currentLyric.isNotEmpty
                  ? (entry?.name ?? '')
                  : '音乐 · ${(entry?.extension.isEmpty ?? true) ? '音频' : entry!.extension.toUpperCase()}',
              actions: [
                if (hasLyrics)
                  CircleIconButton(
                    icon: _showLyrics ? Icons.album_rounded : Icons.lyrics_rounded,
                    onTap: _toggleView,
                    size: 20,
                  ),
                // 分享需要 DSM 文件路径；Navidrome 等来源拿不到，按钮不显示。
                if (entry != null && _canShare(entry))
                  CircleIconButton(
                    icon: Icons.share_rounded,
                    onTap: _share,
                    size: 19,
                  ),
              ],
            ),
            // 上半区：唱机 / 歌词独立滚动，切换视图不影响底部控件。
            Expanded(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // 唱机 ↔ 歌词双向点击切换。
                      if (_showLyrics && hasLyrics)
                        GestureDetector(
                          behavior: HitTestBehavior.translucent,
                          onTap: _toggleView,
                          child: _buildLyrics(c),
                        )
                      else
                        GestureDetector(
                          behavior: HitTestBehavior.translucent,
                          onTap: hasLyrics ? _toggleView : null,
                          child: _buildTurntable(c),
                        ),
                      // 歌词模式隐藏文件名：歌词区已经占满视觉中心。
                      if (!_showLyrics || !hasLyrics) ...[
                        const SizedBox(height: 22),
                        Text(
                          entry?.name ?? '',
                          textAlign: TextAlign.center,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: context.texts.titleMedium?.copyWith(fontSize: 17),
                        ),
                      ],
                      if (_music.error != null) ...[
                        const SizedBox(height: 14),
                        SoftCard(
                          shadow: false,
                          color: c.surfaceAlt,
                          child: Column(
                            children: [
                              Icon(Icons.error_outline_rounded, size: 26, color: c.danger),
                              const SizedBox(height: 8),
                              Text(_music.error!, textAlign: TextAlign.center, style: context.texts.bodySmall?.copyWith(color: c.textSecondary)),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
            // 底部控件固定在页面底部：切换唱机 / 歌词时位置始终不变。
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 6, 24, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Text(_fmt(_music.position), style: context.texts.labelSmall?.copyWith(color: c.textTertiary)),
                      Expanded(
                        child: SliderTheme(
                          data: SliderTheme.of(context).copyWith(trackHeight: 3, thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6)),
                          child: Slider(
                            value: progress,
                            onChanged: (v) {
                              final target = Duration(milliseconds: (_music.duration.inMilliseconds * v).round());
                              unawaited(_music.seek(target));
                            },
                            activeColor: c.primary,
                            inactiveColor: c.border.withValues(alpha: 0.5),
                          ),
                        ),
                      ),
                      Text(_fmt(_music.duration), style: context.texts.labelSmall?.copyWith(color: c.textTertiary)),
                    ],
                  ),
                  const SizedBox(height: 6),
                  // 上一首 / 播放暂停 / 下一首。
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (_music.playlist.length > 1)
                        IconButton(
                          iconSize: 34,
                          tooltip: '上一首',
                          onPressed: _music.hasPrevious ? () => unawaited(_skip(-1)) : null,
                          icon: Icon(
                            Icons.skip_previous_rounded,
                            color: _music.hasPrevious ? c.textSecondary : c.textTertiary.withValues(alpha: 0.4),
                          ),
                        ),
                      IconButton(
                        iconSize: 56,
                        onPressed: () => unawaited(_music.togglePlay()),
                        icon: Icon(_music.playing ? Icons.pause_circle_filled_rounded : Icons.play_circle_fill_rounded, color: c.primary),
                      ),
                      if (_music.playlist.length > 1)
                        IconButton(
                          iconSize: 34,
                          tooltip: '下一首',
                          onPressed: _music.hasNext ? () => unawaited(_skip(1)) : null,
                          icon: Icon(
                            Icons.skip_next_rounded,
                            color: _music.hasNext ? c.textSecondary : c.textTertiary.withValues(alpha: 0.4),
                          ),
                        ),
                    ],
                  ),
                  if (_music.playlist.length > 1)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '第 ${_music.index + 1} / ${_music.playlist.length} 首',
                        style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 唱机：唱片 + 唱臂，播放时唱片旋转。
  Widget _buildTurntable(AppColors c) {
    // 高度保持不变（300），宽度加大（280）；胶片放大到 180，
    // 于是左右留白 50、上下留白 60，都比上一版少。
    const baseWidth = 280.0;
    const baseHeight = 300.0;
    const disc = 180.0;
    final topGap = (baseHeight - disc) / 2;
    // 不做额外位移：与歌词面板保持相同占位，切换视图时下方进度条不跳动。
    return SizedBox(
        width: baseWidth,
        height: baseHeight,
        child: Stack(
          alignment: Alignment.center,
          children: [
            // 唱机底座（竖向长方形）。
            Positioned.fill(
              child: Container(
                decoration: BoxDecoration(
                  color: c.surfaceAlt,
                  borderRadius: BorderRadius.circular(28),
                  boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.12), blurRadius: 24, offset: const Offset(0, 10))],
                ),
              ),
            ),
            // 唱片（旋转）。
            Positioned(
              top: topGap,
              child: RotationTransition(
                turns: _spin,
                child: Container(
                  width: disc,
                  height: disc,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(
                      colors: [Color(0xFF2B2B2E), Color(0xFF111113), Color(0xFF2B2B2E)],
                      stops: [0.0, 0.5, 1.0],
                    ),
                  ),
                  child: Center(
                    child: Container(
                      // 封面占唱片一半，黑色唱片环保持较宽。
                      width: disc * 0.5,
                      height: disc * 0.5,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: c.surfaceAlt,
                        border: Border.all(color: Colors.black.withValues(alpha: 0.4), width: 2),
                      ),
                      child: ClipOval(child: _buildCover(c, disc * 0.5)),
                    ),
                  ),
                ),
              ),
            ),
            // 唱臂：支点固定在底座右下角（不位移），只有臂身绕底部支点旋转。
            // 暂停时臂身向外抬起（离开唱片）；播放时向内摆，针头落到黑色唱片环上。
            Positioned(
              right: 40,
              bottom: 40,
              child: AnimatedRotation(
                // 单位是「圈」：-0.055≈-20° 摆到唱片上，+0.018≈+6.5° 抬离唱片。
                turns: _music.playing ? -0.055 : 0.018,
                duration: const Duration(milliseconds: 700),
                curve: Curves.easeInOut,
                // 关键：绕「底部中心」旋转，支点不动。
                alignment: Alignment.bottomCenter,
                child: Column(
                  children: [
                    // 针头 / 唱头（臂的最外端）。
                    Container(width: 12, height: 16, decoration: BoxDecoration(color: c.textSecondary.withValues(alpha: 0.85), borderRadius: BorderRadius.circular(3))),
                    // 臂管。
                    Container(width: 5, height: 96, decoration: BoxDecoration(color: c.textSecondary.withValues(alpha: 0.6), borderRadius: BorderRadius.circular(3))),
                    // 底部支点（固定不动）。
                    Container(width: 22, height: 22, decoration: BoxDecoration(shape: BoxShape.circle, color: c.textSecondary.withValues(alpha: 0.5))),
                  ],
                ),
              ),
            ),
          ],
        ),
    );
  }

  Widget _buildCover(AppColors c, double size) {
    // 内嵌封面优先（ID3 APIC / FLAC PICTURE / MP4 covr）。
    final bytes = _music.coverBytes;
    if (bytes != null && bytes.isNotEmpty) {
      return Image.memory(
        bytes,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => _coverFallback(c, size),
      );
    }
    final url = _music.coverUrl;
    if (url != null && url.isNotEmpty) {
      // 只有 DSM 自己的地址才带会话头；Navidrome 等外部地址带 DSM Cookie 既无用又泄露会话。
      final isDsm = url.startsWith('/') || _isDsmHost(url);
      return Image.network(
        url,
        fit: BoxFit.cover,
        headers: isDsm ? context.read<AppState>().imageHeaders : const {},
        cacheWidth: (size * MediaQuery.devicePixelRatioOf(context)).round().clamp(1, 1024),
        errorBuilder: (_, __, ___) => _coverFallback(c, size),
      );
    }
    return _coverFallback(c, size);
  }

  /// 封面地址是否指向当前登录的群晖。
  bool _isDsmHost(String url) {
    final uri = Uri.tryParse(url);
    final host = context.read<AppState>().server?.host ?? '';
    return uri != null && host.isNotEmpty && uri.host == host;
  }

  Widget _coverFallback(AppColors c, double size) {
    final colors = unifiedAccentColors(context, const [Color(0xFFFF9FB6), Color(0xFFFF6E93)]);
    return Container(
      decoration: BoxDecoration(shape: BoxShape.circle, gradient: LinearGradient(colors: colors, begin: Alignment.topLeft, end: Alignment.bottomRight)),
      child: Center(
        child: Container(
          width: size * 0.3,
          height: size * 0.3,
          decoration: const BoxDecoration(shape: BoxShape.circle, color: Colors.white),
          child: Icon(Icons.music_note_rounded, size: size * 0.16, color: colors.last),
        ),
      ),
    );
  }

  /// 歌词面板：按当前播放时间高亮对应行。
  Widget _buildLyrics(AppColors c) {
    // 用统一解析器：毫秒级时间戳 + 按时间升序，高亮与滚动共用同一份结果。
    final lines = parseLyrics(_music.lyrics ?? '');
    final active = activeLyricIndex(lines, _music.position);
    // 首帧 controller 可能还没 attach（_maybeScrollLyrics 会跳过），
    // 这里在布局完成后补一次滚动；行号去重在 _maybeScrollLyrics 内部完成。
    if (_showLyrics && active >= 0 && active != _lastLyricLine) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _maybeScrollLyrics());
    }
    if (lines.isEmpty) {
      return SizedBox(
        height: _lyricViewport,
        child: Center(
          child: Text('暂无歌词', style: context.texts.bodySmall?.copyWith(color: c.textTertiary)),
        ),
      );
    }
    return SizedBox(
      // 与唱机底座同为 300 高，切换视图时下方进度条不跳动。
      height: _lyricViewport,
      // 上下渐隐：当前行居中高亮，越靠近上下边缘（被遮盖处）透明度越低。
      child: ShaderMask(
        shaderCallback: (rect) => LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: const [
            Colors.transparent,
            Colors.white,
            Colors.white,
            Colors.transparent,
          ],
          stops: const [0.0, 0.32, 0.68, 1.0],
        ).createShader(rect),
        blendMode: BlendMode.dstIn,
        child: ListView.builder(
          controller: _lyricScroll,
          itemCount: lines.length,
          itemExtent: _lyricItemExtent,
          padding: const EdgeInsets.symmetric(vertical: (_lyricViewport - _lyricItemExtent) / 2),
          itemBuilder: (context, i) {
            final line = lines[i];
            final isActive = i == active;
            final text = line.text.isEmpty ? '♪' : line.text;
            return GestureDetector(
              // 长按选中这一行，弹出复制/分享菜单（长按获胜后不会触发外层的点击切换）。
              onLongPress: () => _onLyricLongPress(text),
              behavior: HitTestBehavior.translucent,
              child: Center(
                child: Text(
                  text,
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.texts.bodyMedium?.copyWith(
                    color: isActive ? c.primary : c.textTertiary,
                    fontSize: isActive ? 15 : 13,
                    fontWeight: isActive ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

}

/// 长按歌词行弹出的操作面板：复制 + 系统分享（QQ / 微信等由系统分享面板提供）。
class _LyricActionsSheet extends StatelessWidget {
  final String text;
  final String song;
  final VoidCallback onCopy;
  final VoidCallback onShare;

  const _LyricActionsSheet({
    required this.text,
    required this.song,
    required this.onCopy,
    required this.onShare,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      decoration: BoxDecoration(color: c.surface, borderRadius: const BorderRadius.vertical(top: Radius.circular(26))),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Center(
                child: Container(width: 38, height: 4, decoration: BoxDecoration(color: c.textTertiary.withValues(alpha: 0.3), borderRadius: BorderRadius.circular(2))),
              ),
              const SizedBox(height: 16),
              Text('选中歌词', style: context.texts.titleSmall?.copyWith(color: c.textSecondary)),
              const SizedBox(height: 8),
              Text(
                song.isEmpty ? text : '$song\n$text',
                textAlign: TextAlign.center,
                style: context.texts.bodyLarge,
              ),
              const SizedBox(height: 18),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: onCopy,
                      icon: const Icon(Icons.copy_rounded, size: 18),
                      label: const Text('复制'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: onShare,
                      icon: const Icon(Icons.share_rounded, size: 18),
                      label: const Text('分享'),
                    ),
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
