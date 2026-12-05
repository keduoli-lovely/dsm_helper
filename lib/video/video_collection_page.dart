import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:video_player/video_player.dart';

import '../dsm/dsm_service.dart';
import '../dsm/models.dart' show formatBytes;
import '../theme/app_theme.dart';
import '../widgets/surfaces.dart';
import '../widgets/ui_kit.dart';
import 'media_server_client.dart';
import 'video_library.dart';
import 'video_player_page.dart';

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

  @override
  void initState() {
    super.initState();
    _loadNfo();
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

  void _play(VideoItem item) {
    Navigator.of(context).push(appRoute(VideoPlayerPage(item: item)));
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
                      onPressed: () => _play(_info.primary),
                      icon: const Icon(Icons.play_arrow_rounded),
                      label: Text(_info.videoCount > 1 ? '播放第一个视频' : '立即播放'),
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
    // 只有找到刮削海报才用图片；否则直接用视频画面（客户端截帧）当封面。
    final hasScraped = _info.hasScrapedPoster;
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
        // 客户端截帧失败（例如设备不支持该封装格式）时，再试 DSM 的视频缩略图。
        fallbackUrl: _info.hasScrapedPoster ? '' : _info.posterUrl,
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
    return SoftCard(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      radius: 14,
      onTap: () => _play(item),
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(color: c.primary.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(10)),
            child: Icon(Icons.play_arrow_rounded, size: 20, color: c.primary),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.texts.bodyMedium),
                const SizedBox(height: 2),
                Text('文件 ${index + 1} · ${formatBytes(item.size)}', style: context.texts.labelSmall?.copyWith(color: c.textTertiary)),
              ],
            ),
          ),
          Icon(Icons.chevron_right_rounded, size: 18, color: c.textTertiary),
        ],
      ),
    );
  }

  Widget _buildMeta() {
    final total = _info.videos.fold<int>(0, (sum, v) => sum + v.size);
    return SoftCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      radius: 16,
      child: Column(
        children: [
          if (_info.folderPath.isNotEmpty) InfoRow(label: '所在目录', value: _info.folderPath),
          InfoRow(label: '视频数量', value: '${_info.videoCount} 个'),
          InfoRow(label: '总大小', value: formatBytes(total)),
          InfoRow(label: '封面来源', value: _info.hasScrapedPoster ? '刮削海报' : '视频画面'),
          if (_info.nfoPath != null) const InfoRow(label: '刮削信息', value: 'nfo'),
        ],
      ),
    );
  }
}

/// 没有刮削海报时的动态封面：初始化视频、跳到某一帧后暂停，把那一帧当作封面。
/// 不引入额外的原生依赖，只在用户进入详情页时才会初始化一个播放器。
class VideoFramePreview extends StatefulWidget {
  final String streamUrl;
  final Map<String, String> headers;
  final int seekToken;
  final String fallbackUrl;
  const VideoFramePreview({
    super.key,
    required this.streamUrl,
    this.headers = const {},
    this.seekToken = 0,
    this.fallbackUrl = '',
  });

  @override
  State<VideoFramePreview> createState() => _VideoFramePreviewState();
}

class _VideoFramePreviewState extends State<VideoFramePreview> {
  VideoPlayerController? _controller;
  bool _failed = false;
  double _ratio = 0.1;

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
      if (mounted) setState(() => _failed = true);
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
    } catch (_) {
      controller.dispose();
      if (mounted) setState(() => _failed = true);
    }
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
          child: VideoPlayer(controller),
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
