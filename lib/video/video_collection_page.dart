import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';
import 'package:video_player/video_player.dart';

import 'dart:async';

import '../audio/mini_bar_layout.dart';
import '../audio/music_controller.dart';
import '../dsm/dsm_service.dart';
import '../dsm/models.dart' show formatBytes, VideoSourceType;
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/feedback.dart';
import '../widgets/surfaces.dart';
import '../widgets/ui_kit.dart';
import 'media_server_client.dart';
import 'device_codec.dart';
import 'dsm_transcode_fallback.dart';
import 'video_library.dart';
import 'video_player_page.dart';
import 'video_frame_icon.dart';
import 'video_probe.dart';

/// 影片详情页：展示一个「视频上一级文件夹」里的封面、刮削信息和全部视频文件。
///
/// 没有刮削海报时，会初始化主视频并停在某一帧上作为动态封面（等价于手动截一帧），
/// 也可以点「换一帧」换一个画面。
class VideoCollectionPage extends StatefulWidget {
  final VideoCollection collection;
  final DsmService? service;
  const VideoCollectionPage({super.key, required this.collection, this.service});

  @override
  State<VideoCollectionPage> createState() => _VideoCollectionPageState();
}

class _VideoCollectionPageState extends State<VideoCollectionPage> {
  late VideoCollection _info = widget.collection;
  int _frameSeek = 0;

  /// 正在探测可播放性的视频 id（用于按钮 loading）。
  String? _probingId;

  @override
  void initState() {
    super.initState();
    // 视频详情页隐藏音乐悬浮窗，避免遮挡播放入口。
    MiniBarLayout.instance.pushFullscreen();
    // 详情页会用 VideoPlayerController 截帧，可能抢走音频焦点导致音乐被暂停；
    // 显式记录并在退出时恢复，避免「显示播放中但没声音」。
    unawaited(MusicController.instance.pauseForVideo());
    _loadNfo();
    _loadMediaDetail();
  }

  /// 媒体服务器来源：拉取首个视频的媒体详情（编码/码率/音频等），
  /// 供详情页展示，同时避免点播放时再查一次。失败不影响其它功能。
  Future<void> _loadMediaDetail() async {
    final source = context.read<AppState>().videoSource;
    if (source.type != VideoSourceType.jellyfin && source.type != VideoSourceType.emby) return;
    final primaryId = _info.primary.id;
    if (primaryId.isEmpty) return;
    final client = MediaServerClient(
      baseUrl: source.serverUrl,
      apiKey: source.apiKey,
      trustSelfSigned: source.trustSelfSigned,
    );
    try {
      final detail = await client.playbackDetail(primaryId);
      if (!mounted) return;
      setState(() {
        _playbackDetail = detail;
        _detailLoadedFor = primaryId;
      });
    } catch (_) {
      // 详情不可用就不展示媒体信息区。
    } finally {
      client.dispose();
    }
  }

  @override
  void dispose() {
    MiniBarLayout.instance.popFullscreen();
    unawaited(MusicController.instance.resumeAfterVideo());
    super.dispose();
  }

  /// 异步读取刮削 nfo，补齐片名 / 年份 / 简介；失败不影响播放。
  Future<void> _loadNfo() async {
    final path = widget.collection.nfoPath;
    final service = widget.service;
    if (path == null || path.isEmpty || service == null) return;
    try {
      final uri = service.downloadUri(path, open: true);
      final response = await http.get(uri).timeout(const Duration(seconds: 8));
      if (response.statusCode != 200 || !mounted) return;
      final text = utf8.decode(response.bodyBytes, allowMalformed: true);
      final nfo = parseNfo(text);
      if (nfo.isEmpty || !mounted) return;
      setState(() {
        _info = _info.copyWith(
          name: (nfo.title != null && nfo.title!.isNotEmpty) ? nfo.title : null,
          year: (nfo.year != null && nfo.year!.isNotEmpty) ? (extractYear(nfo.year!) ?? nfo.year) : null,
          overview: (nfo.plot != null && nfo.plot!.isNotEmpty) ? nfo.plot : null,
        );
      });
    } catch (_) {
      // 刮削详情不可用（权限 / 格式 / 网络）时保持文件名与文件夹名。
    }
  }

  /// 当前详情对应视频的媒体详情（媒体服务器来源异步获取后缓存，供展示与决策）。
  PlaybackDetail? _playbackDetail;
  /// 媒体服务器来源是否已经尝试过拉取详情（避免每个视频重复请求）。
  String? _detailLoadedFor;

  /// 进入播放页前先探测能否播放：未下载完成的文件头部完整（能初始化），
  /// 但跳到中间位置会读不到数据；格式不支持、设备解码失败也会在这里暴露。
  /// 探测不通过就提示，不进播放页。
  ///
  /// 媒体服务器来源会先查 PlaybackInfo：若本机解不了源编码且服务端支持转码，
  /// 直接请求服务端转成 H.264/AAC，避免「编码导致无法播放」。
  Future<void> _play(VideoItem item) async {
    if (_probingId != null) return;
    // 在 await 之前取来源，避免跨异步使用 BuildContext。
    final source = context.read<AppState>().videoSource;
    final dsmService = context.read<AppState>().service;
    final isMediaServer = source.type == VideoSourceType.jellyfin || source.type == VideoSourceType.emby;
    // 封面截帧失败不代表视频不能播（截帧用的是另一种解码路径），
    // 仍要走下面的探测与 @eaDir 转码兜底，不能直接拒绝播放。
    setState(() => _probingId = item.id);

    MediaServerClient? client;
    PlaybackDetail detail = const PlaybackDetail();
    if (isMediaServer && item.id.isNotEmpty) {
      client = MediaServerClient(
        baseUrl: source.serverUrl,
        apiKey: source.apiKey,
        trustSelfSigned: source.trustSelfSigned,
      );
      detail = await client.playbackDetail(item.id);
      if (!mounted) {
        client.dispose();
        return;
      }
      _playbackDetail = detail;
      _detailLoadedFor = item.id;
    }

    VideoItem resolved = item;
    String transcodingUrl = '';
    String mediaSourceId = '';
    String playSessionId = '';
    String tag = '';
    int bitrateBps = item.bitrateBps;
    TranscodeProfile? profile;
    ProbeOutcome outcome = const ProbeOutcome.playable();

    // 决策一：设备解不了源编码 + 服务端可转码 → 直接走转码流（优先，不再探原始流）。
    final transcodeClient = client;
    bool triedTranscode = false;
    if (transcodeClient != null && await DeviceCodecSupport.needsTranscode(detail)) {
      profile = TranscodeProfile.presets.first;
      final url = transcodeClient.transcodeUri(
        item.id,
        profile,
        transcodingUrl: detail.transcodingUrl,
        mediaSourceId: detail.mediaSourceId,
        playSessionId: detail.playSessionId,
        tag: detail.tag,
      ).toString();
      final tcItem = item.copyWith(
        streamUrl: url,
        bitrateBps: profile.bitrate,
        headers: transcodeClient.streamHeaders,
      );
      outcome = await VideoProbe.check(tcItem);
      triedTranscode = true;
      if (outcome.playable) {
        resolved = tcItem;
        transcodingUrl = detail.transcodingUrl;
        mediaSourceId = detail.mediaSourceId;
        playSessionId = detail.playSessionId;
        tag = detail.tag;
        bitrateBps = tcItem.bitrateBps;
      } else {
        profile = null; // 转码也失败，回退原始流
      }
    }

    // 决策二：还没成功（能直连的原始流 或 转码失败后回退原始流）。
    if (!outcome.playable) {
      outcome = await VideoProbe.check(item);
      if (!mounted) {
        client?.dispose();
        return;
      }
    }

    // 决策三：原始流仍失败但服务端支持转码，兜底再试一次转码。
    if (!outcome.playable && !triedTranscode && client != null && detail.canTranscode) {
      profile = TranscodeProfile.presets.first;
      final url = client.transcodeUri(
        item.id,
        profile,
        transcodingUrl: detail.transcodingUrl,
        mediaSourceId: detail.mediaSourceId,
        playSessionId: detail.playSessionId,
        tag: detail.tag,
      ).toString();
      final tcItem = item.copyWith(
        streamUrl: url,
        bitrateBps: profile.bitrate,
        headers: client.streamHeaders,
      );
      outcome = await VideoProbe.check(tcItem);
      if (outcome.playable) {
        resolved = tcItem;
        transcodingUrl = detail.transcodingUrl;
        mediaSourceId = detail.mediaSourceId;
        playSessionId = detail.playSessionId;
        tag = detail.tag;
        bitrateBps = tcItem.bitrateBps;
      } else {
        profile = null;
      }
    }
    client?.dispose();

    // 决策四：DSM 文件夹来源。群晖 7.2.2+ 已无服务端转码，
    // 只能尝试 Photos / 旧版 Video Station 预生成在 @eaDir 的兼容版本（B），
    // 仍失败则明确告知用户服务端无法转码并给出替代方案（C）。
    if (!outcome.playable && !isMediaServer) {
      if (dsmService != null) {
        final fallback = await DsmTranscodeFallback.findPlayable(item, dsmService);
        if (!mounted) return;
        if (fallback != null) {
          resolved = fallback;
          outcome = const ProbeOutcome.playable();
          showToast(context, '已使用 DSM 预生成的兼容版本（画质可能较低）');
        }
      }
    }

    if (!mounted) return;
    setState(() => _probingId = null);
    if (!outcome.playable) {
      // DSM 来源给出完整的转码说明，媒体服务器来源保留简短错误。
      if (!isMediaServer) {
        await DsmTranscodeFallback.explain(context);
      } else {
        showErrorToast(context, outcome.error ?? '视频无法播放');
      }
      return;
    }
    final navigator = Navigator.of(context);
    final episodes = _info.videos;
    final index = episodes.indexWhere((e) => e.id == item.id);
    await navigator.push(appRoute(VideoPlayerPage(
      item: resolved,
      episodes: episodes,
      initialIndex: index < 0 ? 0 : index,
      transcodingUrl: transcodingUrl,
      mediaSourceId: mediaSourceId,
      playSessionId: playSessionId,
      tag: tag,
      bitrateBps: bitrateBps,
      profile: profile,
      canTranscode: detail.canTranscode,
    )));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: PageScaffold(
        child: Column(
          children: [
            DetailHeader(
              title: _info.name,
              subtitle: _info.folderPath.isEmpty ? '媒体服务器' : _info.folderPath,
            ),
            Expanded(
              child: ListView(
                physics: const BouncingScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
                children: [
                  _buildHero(),
                  const SizedBox(height: 18),
                  _buildTitle(),
                  if (_info.overview != null && _info.overview!.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Text(
                      _info.overview!,
                      style: context.texts.bodySmall?.copyWith(color: context.colors.textTertiary, height: 1.6),
                    ),
                  ],
                  const SizedBox(height: 16),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _probingId == null ? () => _play(_info.primary) : null,
                      icon: _probingId == _info.primary.id
                          ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2.2, color: Colors.white))
                          : const Icon(Icons.play_arrow_rounded),
                      label: Text(
                        _probingId == _info.primary.id
                            ? '正在检查视频…'
                            : (_info.videoCount > 1 ? '播放第一个视频' : '立即播放'),
                      ),
                    ),
                  ),
                  const SizedBox(height: 22),
                  Row(
                    children: [
                      Text('视频文件', style: context.texts.titleSmall),
                      const SizedBox(width: 8),
                      Text('${_info.videoCount} 个', style: context.texts.labelSmall?.copyWith(color: context.colors.textTertiary)),
                    ],
                  ),
                  const SizedBox(height: 10),
                  for (var i = 0; i < _info.videos.length; i++) ...[
                    _videoTile(_info.videos[i], i),
                    const SizedBox(height: 8),
                  ],
                  const SizedBox(height: 18),
                  _buildMeta(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHero() {
    // 封面优先级：同文件夹内的图片（刮削海报 / 同名图）> 视频截图 > 默认占位。
    // 找到同目录图片才用图片；否则直接用视频画面（客户端截帧）当封面。
    final hasScraped = _info.hasScrapedPoster && _info.posterUrl.isNotEmpty;
    final backgroundUrl = hasScraped
        ? ((_info.backdropUrl != null && _info.backdropUrl!.isNotEmpty) ? _info.backdropUrl! : _info.posterUrl)
        : '';

    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: SizedBox(
        height: 240,
        width: double.infinity,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (backgroundUrl.isNotEmpty)
              Image.network(
                backgroundUrl,
                fit: BoxFit.cover,
                // 背景区高 240 逻辑像素，按 3x 屏取 720，避免按原图解码。
                cacheWidth: 720,
                color: Colors.black.withValues(alpha: 0.62),
                colorBlendMode: BlendMode.darken,
                errorBuilder: (_, __, ___) => _framePreview(),
              )
            else
              _framePreview(),
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.transparent, Colors.black.withValues(alpha: 0.35)],
                  ),
                ),
              ),
            ),
            if (hasScraped)
              Positioned(
                left: 16,
                bottom: 16,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: SizedBox(
                    width: 92,
                    height: 138,
                    child: Image.network(
                      _info.posterUrl,
                      fit: BoxFit.cover,
                      // 海报显示 92×138，按 3x 屏取 276。
                      cacheWidth: 276,
                      errorBuilder: (_, __, ___) => Container(
                        color: Colors.black26,
                        child: const Icon(Icons.movie_rounded, color: Colors.white54, size: 30),
                      ),
                    ),
                  ),
                ),
              ),
            Positioned(
              right: 14,
              bottom: 14,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                    decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.55), borderRadius: BorderRadius.circular(10)),
                    child: Text(
                      _info.hasScrapedPoster ? '刮削海报' : '自动封面',
                      style: const TextStyle(color: Colors.white, fontSize: 10.5),
                    ),
                  ),
                  if (!hasScraped) ...[
                    const SizedBox(height: 8),
                    GestureDetector(
                      onTap: () => setState(() => _frameSeek++),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                        decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.18), borderRadius: BorderRadius.circular(10)),
                        child: const Row(mainAxisSize: MainAxisSize.min, children: [
                          Icon(Icons.refresh_rounded, color: Colors.white, size: 14),
                          SizedBox(width: 4),
                          Text('换一帧', style: TextStyle(color: Colors.white, fontSize: 11)),
                        ]),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _framePreview() => VideoFramePreview(
        streamUrl: _info.primary.streamUrl,
        headers: _info.primary.headers,
        seekToken: _frameSeek,
        // 截帧也失败时回落到 DSM 的视频缩略图（若条目有可用地址）。
        fallbackUrl: _info.hasScrapedPoster ? '' : _info.posterUrl,
        // 截到的这一帧会缓存下来，文件列表里这个视频就显示它当图标。
        item: _info.primary,
      );

  Widget _buildTitle() {
    final c = context.colors;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Text(_info.name, style: context.texts.titleLarge),
        ),
        if (_info.year != null && _info.year!.isNotEmpty) ...[
          const SizedBox(width: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(color: c.primary.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(8)),
            child: Text(_info.year!, style: context.texts.labelSmall?.copyWith(color: c.primary)),
          ),
        ],
      ],
    );
  }

  Widget _videoTile(VideoItem item, int index) {
    final c = context.colors;
    final probing = _probingId == item.id;
    return SoftCard(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      radius: 14,
      onTap: probing ? null : () => _play(item),
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(color: c.primary.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(10)),
            clipBehavior: Clip.antiAlias,
            child: probing
                ? Padding(
                    padding: const EdgeInsets.all(9),
                    child: CircularProgressIndicator(strokeWidth: 2.2, color: c.primary),
                  )
                : VideoFrameIcon(
                    item: item,
                    remoteUrl: item.imageUrl.isNotEmpty
                        ? item.imageUrl
                        : (widget.service?.thumbnailUri(item.path, size: 'small')?.toString() ?? ''),
                    headers: item.headers,
                    fallback: _videoFallbackIcon(c),
                    captureWidth: 120,
                  ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.texts.bodyMedium),
                const SizedBox(height: 2),
                // 拿不到文件大小时（DSM 未返回 size）不显示「0 B」，只留序号。
                Text(
                  item.size > 0 ? '文件 ${index + 1} · ${formatBytes(item.size)}' : '文件 ${index + 1}',
                  style: context.texts.labelSmall?.copyWith(color: c.textTertiary),
                ),
              ],
            ),
          ),
          Icon(Icons.chevron_right_rounded, size: 18, color: c.textTertiary),
        ],
      ),
    );
  }

  Widget _videoFallbackIcon(AppColors c) => Icon(Icons.play_arrow_rounded, size: 20, color: c.primary);

  Widget _buildMeta() {
    // 只要有一个视频拿不到大小，总大小就不准，此时整行不显示。
    final allSizesKnown = _info.videos.isNotEmpty && _info.videos.every((v) => v.size > 0);
    final total = _info.videos.fold<int>(0, (sum, v) => sum + v.size);
    final d = _playbackDetail;
    final hasMediaInfo = d != null && _detailLoadedFor == _info.primary.id && d.videoCodec.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SoftCard(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          radius: 16,
          child: Column(
            children: [
              if (_info.folderPath.isNotEmpty) InfoRow(label: '所在目录', value: _info.folderPath),
              InfoRow(label: '视频数量', value: '${_info.videoCount} 个'),
              if (allSizesKnown) InfoRow(label: '总大小', value: formatBytes(total)),
              if (_info.nfoPath != null) const InfoRow(label: '刮削信息', value: 'nfo'),
            ],
          ),
        ),
        if (hasMediaInfo) ...[
          const SizedBox(height: 12),
          SoftCard(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            radius: 16,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 8),
                  child: Text('媒体信息', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Colors.white)),
                ),
                InfoRow(label: '容器', value: d.container.isEmpty ? '—' : d.container),
                InfoRow(label: '视频编码', value: _codecLabel(d.videoCodec, d.videoCodecTag)),
                if (d.videoProfile.isNotEmpty)
                  InfoRow(label: '配置', value: d.videoLevel > 0 ? '${d.videoProfile} · Level ${d.videoLevel}' : d.videoProfile),
                InfoRow(
                  label: '分辨率',
                  value: d.width > 0 && d.height > 0 ? '${d.width}×${d.height}' : '—',
                ),
                InfoRow(label: '码率', value: d.bitrateBps > 0 ? '${(d.bitrateBps / 1000).toStringAsFixed(0)} kbps' : '—'),
                if (d.frameRate > 0) InfoRow(label: '帧率', value: d.frameRate.toStringAsFixed(3)),
                if (d.bitDepth > 0) InfoRow(label: '位深', value: '${d.bitDepth} bit'),
                if (d.videoRange.isNotEmpty) InfoRow(label: '动态范围', value: d.videoRange),
                if (d.pixelFormat.isNotEmpty) InfoRow(label: '像素格式', value: d.pixelFormat),
                if (d.audioCodec.isNotEmpty) ...[
                  const Padding(padding: EdgeInsets.only(top: 6), child: SizedBox(height: 1)),
                  InfoRow(label: '音频编码', value: _codecLabel(d.audioCodec, '')),
                  if (d.audioChannels > 0) InfoRow(label: '声道', value: '${d.audioChannels} ch'),
                  if (d.audioSampleRate > 0) InfoRow(label: '采样率', value: '${(d.audioSampleRate / 1000).toStringAsFixed(1)} kHz'),
                  if (d.audioBitrateBps > 0)
                    InfoRow(label: '音频码率', value: '${(d.audioBitrateBps / 1000).toStringAsFixed(0)} kbps'),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }

  /// 编码名 + 标签，如「H.264 (avc1)」。
  static String _codecLabel(String codec, String tag) {
    if (codec.isEmpty) return '—';
    final upper = codec.toUpperCase();
    final name = switch (upper) {
      'H264' || 'AVC' => 'H.264',
      'HEVC' || 'H265' => 'H.265 / HEVC',
      'AV1' => 'AV1',
      'VP9' => 'VP9',
      'MPEG4' => 'MPEG-4',
      _ => upper,
    };
    return tag.isEmpty ? name : '$name ($tag)';
  }
}

/// 没有刮削海报时的动态封面：初始化视频、跳到某一帧后暂停，把那一帧当作封面。
/// 不引入额外的原生依赖，只在用户进入详情页时才会初始化一个播放器。
class VideoFramePreview extends StatefulWidget {
  final String streamUrl;
  final Map<String, String> headers;
  final int seekToken;
  final String fallbackUrl;

  /// 传入后会把截到的画面写进本地缓存，文件列表里该视频直接拿它当图标。
  final VideoItem? item;

  /// 截帧失败（未下载完 / 编码不支持）时回调，父组件据此拦截播放入口。
  final VoidCallback? onFailed;

  /// 截到画面后回调，父组件拿它当同剧集其它视频的兜底图标。
  final ValueChanged<Uint8List>? onFrameCaptured;

  const VideoFramePreview({
    super.key,
    required this.streamUrl,
    this.headers = const {},
    this.seekToken = 0,
    this.fallbackUrl = '',
    this.item,
    this.onFailed,
    this.onFrameCaptured,
  });

  @override
  State<VideoFramePreview> createState() => _VideoFramePreviewState();
}

class _VideoFramePreviewState extends State<VideoFramePreview> {
  VideoPlayerController? _controller;
  bool _failed = false;
  double _ratio = VideoProbe.defaultRatio;
  final GlobalKey _boundaryKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void didUpdateWidget(VideoFramePreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.seekToken != widget.seekToken) _seekNext();
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    if (widget.streamUrl.isEmpty) {
      _markFailed();
      return;
    }
    final controller = VideoPlayerController.networkUrl(
      Uri.parse(widget.streamUrl),
      httpHeaders: widget.headers,
    );
    try {
      await controller.initialize().timeout(const Duration(seconds: 20));
      await _showFrame(controller);
      if (!mounted) {
        controller.dispose();
        return;
      }
      setState(() => _controller = controller);
      await _captureAndCache();
    } catch (_) {
      controller.dispose();
      _markFailed();
    }
  }

  void _markFailed() {
    if (!mounted) {
      widget.onFailed?.call();
      return;
    }
    setState(() => _failed = true);
    widget.onFailed?.call();
  }

  /// 抽一帧存进缓存（失败就算了，不影响详情页展示）。
  ///
  /// 不用 RepaintBoundary 抓播放器纹理——Android 上会拿到黑帧。
  /// 改用平台原生解码，传入当前预览比例对应的时间点。
  Future<void> _captureAndCache() async {
    final item = widget.item;
    if (item == null) return;
    final png = await VideoProbe.extractFrameAt(
      item,
      headers: widget.headers,
      ratio: _ratio,
    );
    if (png == null || !mounted) return;
    await VideoProbe.writeCache(item, png);
    widget.onFrameCaptured?.call(png);
  }

  Future<void> _showFrame(VideoPlayerController controller) async {
    final ms = controller.value.duration.inMilliseconds;
    if (ms > 1000) {
      try {
        await controller.seekTo(Duration(milliseconds: (ms * _ratio).round()));
      } catch (_) {}
    }
    try {
      // 短暂播放让解码器真正输出一帧，再暂停把画面留在屏幕上。
      await controller.play();
      await Future<void>.delayed(const Duration(milliseconds: 350));
      await controller.pause();
    } catch (_) {}
  }

  Future<void> _seekNext() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    _ratio = (_ratio + 0.13) % 0.8;
    await _showFrame(controller);
    if (mounted) setState(() {});
    await _captureAndCache();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    if (_failed) {
      if (widget.fallbackUrl.isNotEmpty) {
        return Image.network(
          widget.fallbackUrl,
          fit: BoxFit.cover,
          // 作为背景区回退图，按背景区尺寸解码。
          cacheWidth: 720,
          errorBuilder: (_, __, ___) => _placeholder(),
        );
      }
      return _placeholder();
    }
    if (controller == null || !controller.value.isInitialized) {
      return Container(
        color: Colors.black,
        child: const Center(
          child: SizedBox(width: 26, height: 26, child: CircularProgressIndicator(strokeWidth: 2.2, color: Colors.white54)),
        ),
      );
    }
    return Container(
      color: Colors.black,
      child: Center(
        child: AspectRatio(
          aspectRatio: controller.value.aspectRatio,
          // 包一层 RepaintBoundary，才能把这一帧截成图片存缓存。
          child: RepaintBoundary(
            key: _boundaryKey,
            child: VideoPlayer(controller),
          ),
        ),
      ),
    );
  }

  Widget _placeholder() {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(colors: [Color(0xFF2B3350), Color(0xFF151A2B)]),
      ),
      child: const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.movie_rounded, size: 44, color: Colors.white38),
            SizedBox(height: 8),
            Text('暂无封面，点击下方按钮播放视频', style: TextStyle(color: Colors.white54, fontSize: 12)),
          ],
        ),
      ),
    );
  }
}
