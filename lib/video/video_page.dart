import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../dsm/dsm_client.dart';
import '../dsm/models.dart';
import '../pages/folder_picker_page.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/app_icon_tile.dart';
import '../widgets/feedback.dart';
import '../widgets/server_link_dialog.dart';
import '../widgets/surfaces.dart';
import '../widgets/source_colors.dart';
import '../widgets/ui_kit.dart';
import 'media_server_client.dart';
import 'video_collection_page.dart';
import 'video_frame_icon.dart';
import 'video_library.dart';

/// 视频入口页：DSM 指定文件夹 / Emby / Jellyfin，布局与相册页一致。
///
/// DSM 文件夹来源会向下递归查找视频，并按「视频上一级文件夹」聚合成影片条目，
/// 而不是把所有视频文件平铺混在一起。
class VideoPage extends StatefulWidget {
  const VideoPage({super.key});

  @override
  State<VideoPage> createState() => _VideoPageState();
}

class _VideoPageState extends State<VideoPage> {
  List<VideoCollection> _collections = [];
  bool _loading = true;
  bool _refreshing = false;
  bool _scanning = false;
  int _scannedDirs = 0;
  String? _error;
  int _loadToken = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  int _videoCount() => _collections.fold(0, (sum, c) => sum + c.videoCount);

  Future<void> _load({bool keepExisting = false}) async {
    final token = ++_loadToken;
    final state = context.read<AppState>();
    final source = state.videoSource;
    setState(() {
      _loading = !keepExisting;
      _refreshing = keepExisting;
      _scanning = false;
      _scannedDirs = 0;
      _error = null;
      if (!keepExisting) _collections = [];
    });
    try {
      if (!source.configured) {
        if (token != _loadToken || !mounted) return;
        setState(() => _loading = false);
        return;
      }
      if (source.type == VideoSourceType.folder) {
        final service = state.service;
        if (service == null) throw const DsmException(-1, '未连接群晖设备');
        final list = await VideoLibraryScanner(service).scan(
          source.folderPath,
          isCancelled: () => token != _loadToken,
          onProgress: (partial, dirs) {
            if (token != _loadToken || !mounted) return;
            setState(() {
              _collections = partial;
              _loading = false;
              _scanning = true;
              _scannedDirs = dirs;
            });
          },
        );
        if (token != _loadToken || !mounted) return;
        setState(() {
          _collections = list;
          _loading = false;
          _refreshing = false;
          _scanning = false;
        });
        return;
      }
      final client = MediaServerClient(baseUrl: source.serverUrl, apiKey: source.apiKey, trustSelfSigned: source.trustSelfSigned);
      try {
        final items = await client.library();
        if (token != _loadToken || !mounted) return;
        setState(() {
          _collections = items.map(VideoCollection.fromSingle).toList();
          _loading = false;
          _refreshing = false;
        });
      } finally {
        client.dispose();
      }
    } catch (e) {
      if (token != _loadToken || !mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
        _refreshing = false;
        _scanning = false;
      });
    }
  }

  /// 切换视频来源；已有来源时提示并自动替换（与相册逻辑一致）。
  Future<bool> _switchSource(VideoSource next) async {
    final state = context.read<AppState>();
    final current = state.videoSource;
    if (current.configured && current.type != next.type && mounted) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (_) => AlertDialog(
          title: const Text('切换视频来源'),
          content: SizedBox(
            width: double.minPositive,
            child: Text('无法同时使用两个视频来源。确认后将清除当前来源「${current.label}」并切换到新来源。'),
          ),
          actionsAlignment: MainAxisAlignment.center,
          actions: [
            SizedBox(width: 110, child: OutlinedButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消'))),
            const SizedBox(width: 12),
            SizedBox(width: 110, child: FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('确认切换'))),
          ],
        ),
      );
      if (confirmed != true) return false;
    }
    await state.setVideoSource(next);
    if (mounted) await _load();
    return true;
  }

  Future<void> _pickFolder() async {
    final current = context.read<AppState>().videoSource;
    final startPath = current.type == VideoSourceType.folder && current.folderPath.isNotEmpty ? current.folderPath : '/';
    final path = await Navigator.of(context).push<String>(appRoute(FolderPickerPage(initialPath: startPath, title: '选择视频总目录')));
    if (path == null || path.isEmpty) return;
    await _switchSource(VideoSource(type: VideoSourceType.folder, folderPath: path.trim()));
  }

  Future<void> _connectServer(VideoSourceType type) async {
    final current = context.read<AppState>().videoSource;
    final source = await openMediaServerLinkDialog(context, current, type);
    if (source == null) return;
    await _switchSource(source);
  }

  Future<void> _changeSource() async {
    final current = context.read<AppState>().videoSource;
    await showAppSheet(
      context,
      title: '视频来源',
      subtitle: '选择视频从哪里读取',
      children: [
        _sourceOption(
          icon: Icons.video_library_rounded,
          colors: const [Color(0xFF6EC6FF), Color(0xFF3F8CFF)],
          title: 'DSM 文件夹',
          subtitle: current.type == VideoSourceType.folder ? '当前：${current.folderPath}' : '递归读取视频并按影片文件夹分组',
          onTap: () {
            Navigator.pop(context);
            _pickFolder();
          },
        ),
        _sourceOption(
          iconAsset: 'assets/icons/emby.png',
          colors: const [Color(0xFF52B54B), Color(0xFF2E8B57)],
          title: 'Emby',
          subtitle: current.type == VideoSourceType.emby ? '当前：${current.serverUrl}' : '填写地址与 API Key',
          onTap: () {
            Navigator.pop(context);
            _connectServer(VideoSourceType.emby);
          },
        ),
        _sourceOption(
          iconAsset: 'assets/icons/jellyfin.png',
          colors: const [Color(0xFFAA5CC3), Color(0xFF7B3FA0)],
          title: 'Jellyfin',
          subtitle: current.type == VideoSourceType.jellyfin ? '当前：${current.serverUrl}' : '填写地址与 API Key',
          onTap: () {
            Navigator.pop(context);
            _connectServer(VideoSourceType.jellyfin);
          },
        ),
        if (current.configured)
          SheetAction(
            icon: Icons.link_off_rounded,
            label: '清除视频来源',
            danger: true,
            onTap: () async {
              Navigator.pop(context);
              await context.read<AppState>().setVideoSource(const VideoSource());
              await _load();
            },
          ),
      ],
    );
  }

  Future<void> _openCollection(VideoCollection collection) async {
    final service = context.read<AppState>().service;
    await Navigator.of(context).push(appRoute(VideoCollectionPage(collection: collection, service: service)));
  }

  Widget _sourceOption({
    IconData? icon,
    String? iconAsset,
    required List<Color> colors,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    // 与相册页一致：统一配色开启时用全局主题色，且此处可能在弹窗回调里调用，只能用 read。
    final appState = context.read<AppState>();
    final effectiveColors = sourceOptionColors(appState.accentColor, colors, unifyAccent: appState.unifyAccent);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: SoftCard(
        padding: const EdgeInsets.all(14),
        radius: 18,
        onTap: onTap,
        child: Row(
          children: [
            iconAsset != null
                ? SizedBox(width: 44, height: 44, child: Center(child: Image.asset(iconAsset, width: 38, height: 38, fit: BoxFit.contain)))
                : Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(colors: effectiveColors),
                      borderRadius: BorderRadius.circular(14),
                      boxShadow: [BoxShadow(color: effectiveColors.last.withValues(alpha: 0.25), blurRadius: 12, offset: const Offset(0, 5))],
                    ),
                    child: Icon(icon ?? Icons.video_library_rounded, size: 22, color: Colors.white),
                  ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: context.texts.titleSmall),
                  const SizedBox(height: 2),
                  Text(subtitle, style: context.texts.labelSmall?.copyWith(color: context.colors.textTertiary), maxLines: 1, overflow: TextOverflow.ellipsis),
                ],
              ),
            ),
            Icon(Icons.chevron_right_rounded, size: 18, color: context.colors.textTertiary),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final source = context.watch<AppState>().videoSource;
    String subtitle;
    if (!source.configured) {
      subtitle = '选择视频来源';
    } else if (_scanning) {
      subtitle = '正在扫描… 已读取 $_scannedDirs 个目录';
    } else if (_error != null) {
      subtitle = source.label;
    } else {
      subtitle = '${source.label} · ${_collections.length} 个影片';
    }
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: PageScaffold(
        child: Column(
          children: [
            DetailHeader(
              title: '视频',
              subtitle: subtitle,
              actions: [
                _refreshing
                    ? const SizedBox(width: 38, height: 38, child: Padding(padding: EdgeInsets.all(9), child: CircularProgressIndicator(strokeWidth: 2.2)))
                    : CircleIconButton(icon: Icons.refresh_rounded, onTap: () => _load(keepExisting: true), size: 20),
                const SizedBox(width: 4),
                CircleIconButton(icon: Icons.tune_rounded, onTap: _changeSource, size: 20),
              ],
            ),
            Expanded(child: !source.configured ? _buildSetup() : _buildGallery()),
          ],
        ),
      ),
    );
  }

  Widget _buildSetup() {
    final c = context.colors;
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 40),
      children: [
        Center(
          child: Column(
            children: [
              Container(
                width: 76,
                height: 76,
                decoration: BoxDecoration(
                  gradient: const LinearGradient(colors: [Color(0xFF6EC6FF), Color(0xFF3F8CFF)]),
                  borderRadius: BorderRadius.circular(24),
                  boxShadow: [BoxShadow(color: const Color(0xFF3F8CFF).withValues(alpha: 0.3), blurRadius: 22, offset: const Offset(0, 10))],
                ),
                child: const Icon(Icons.play_circle_rounded, size: 38, color: Colors.white),
              ),
              const SizedBox(height: 16),
              Text('设置你的视频库', style: context.texts.headlineSmall),
              const SizedBox(height: 6),
              Text(
                '可以递归读取 DSM 文件夹里的视频，也可以接入 Emby 或 Jellyfin。',
                textAlign: TextAlign.center,
                style: context.texts.bodySmall?.copyWith(color: c.textTertiary, height: 1.6),
              ),
            ],
          ),
        ),
        const SizedBox(height: 24),
        _sourceOption(
          icon: Icons.video_library_rounded,
          colors: const [Color(0xFF6EC6FF), Color(0xFF3F8CFF)],
          title: '选择 DSM 文件夹',
          subtitle: '选总目录即可，自动向下查找视频',
          onTap: _pickFolder,
        ),
        _sourceOption(
          iconAsset: 'assets/icons/emby.png',
          colors: const [Color(0xFF52B54B), Color(0xFF2E8B57)],
          title: 'Emby',
          subtitle: '填写服务器地址与 API Key',
          onTap: () => _connectServer(VideoSourceType.emby),
        ),
        _sourceOption(
          iconAsset: 'assets/icons/jellyfin.png',
          colors: const [Color(0xFFAA5CC3), Color(0xFF7B3FA0)],
          title: 'Jellyfin',
          subtitle: '填写服务器地址与 API Key',
          onTap: () => _connectServer(VideoSourceType.jellyfin),
        ),
        const SizedBox(height: 8),
        Text(
          '提示：选择视频总目录后会自动递归扫描，并按「以影片名命名的子文件夹」分组展示；'
          '优先使用刮削下来的封面与名称，没有封面时会自动截取视频画面作为封面。',
          style: context.texts.labelSmall?.copyWith(color: c.textTertiary, height: 1.6),
        ),
      ],
    );
  }

  Widget _buildGallery() {
    final c = context.colors;
    if (_loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2.4));
    }
    if (_error != null) {
      return Center(
        child: EmptyHint(
          icon: Icons.cloud_off_rounded,
          title: '读取视频失败',
          subtitle: _error,
          action: FilledButton(onPressed: () => _load(), child: const Text('重试')),
        ),
      );
    }
    if (_collections.isEmpty && !_scanning) {
      return Center(
        child: EmptyHint(
          icon: Icons.movie_outlined,
          title: '没有找到视频',
          subtitle: '换一个目录，或接入 Emby / Jellyfin',
          action: OutlinedButton(onPressed: _changeSource, child: const Text('更换来源')),
        ),
      );
    }

    return Column(
      children: [
        if (_scanning)
          const SizedBox(height: 2, child: LinearProgressIndicator(minHeight: 2))
        else
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 2, 20, 4),
            child: Row(
              children: [
                Icon(Icons.folder_rounded, size: 15, color: c.primary),
                const SizedBox(width: 6),
                Text(
                  '${_collections.length} 个影片文件夹 · ${_videoCount()} 个视频',
                  style: context.texts.labelSmall?.copyWith(color: c.textTertiary),
                ),
              ],
            ),
          ),
        Expanded(
          child: GridView.builder(
            physics: const BouncingScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 40),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              mainAxisSpacing: 12,
              crossAxisSpacing: 10,
              childAspectRatio: 0.66,
            ),
            itemCount: _collections.length,
            itemBuilder: (context, index) => _CollectionTile(
              collection: _collections[index],
              onTap: () => _openCollection(_collections[index]),
            ),
          ),
        ),
      ],
    );
  }
}

class _CollectionTile extends StatelessWidget {
  final VideoCollection collection;
  final VoidCallback onTap;
  const _CollectionTile({required this.collection, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return GestureDetector(
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  collection.posterUrl.isNotEmpty
                      ? Image.network(
                          collection.posterUrl,
                          fit: BoxFit.cover,
                          cacheWidth: 360,
                          // 没有可用封面时，用第一集 20% 处的画面当封面。
                          errorBuilder: (_, __, ___) => _frameIcon(context),
                        )
                      : _frameIcon(context),
                  Positioned.fill(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Colors.transparent, Colors.black.withValues(alpha: 0.45)],
                        ),
                      ),
                    ),
                  ),
                  const Center(child: Icon(Icons.play_circle_fill_rounded, size: 30, color: Colors.white70)),
                  if (collection.videoCount > 1)
                    Positioned(
                      right: 6,
                      top: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.6),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text('${collection.videoCount}', style: const TextStyle(color: Colors.white, fontSize: 10)),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 5),
          Text(
            collection.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: context.texts.labelMedium?.copyWith(fontSize: 11.5),
          ),
          const SizedBox(height: 1),
          Text(
            collection.subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10),
          ),
        ],
      ),
    );
  }

  /// 无封面时用第一集 20% 处的画面当封面，实在截不到才用默认占位。
  Widget _frameIcon(BuildContext context) => VideoFrameIcon(
        item: collection.primary,
        remoteUrl: '', // 远端封面已经试过且失败了
        fallback: _placeholder(context),
        captureWidth: 360,
      );

  Widget _placeholder(BuildContext context) {
    final gradient = unifiedAccentColors(context, const [Color(0xFF6C7BFF), Color(0xFF3D4DB0)]);
    final initial = collection.name.trim().isEmpty ? '' : collection.name.trim().substring(0, 1).toUpperCase();
    return Container(
      decoration: BoxDecoration(gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: gradient)),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Center(child: Text(initial, style: const TextStyle(color: Colors.white38, fontSize: 40, fontWeight: FontWeight.w700))),
          const Positioned(
            right: 8,
            bottom: 8,
            child: Icon(Icons.movie_rounded, size: 18, color: Colors.white54),
          ),
        ],
      ),
    );
  }
}

/// 打开统一的「接入服务器」弹窗，返回 Emby / Jellyfin 视频来源。
/// UI 复用 [ServerLinkDialog]，这里只负责对应服务端的连接校验与数据组装。
Future<VideoSource?> openMediaServerLinkDialog(
  BuildContext context,
  VideoSource current,
  VideoSourceType type,
) async {
  final name = type == VideoSourceType.emby ? 'Emby' : 'Jellyfin';
  final result = await showDialog<ServerLinkResult>(
    context: context,
    builder: (_) => ServerLinkDialog(
      title: '接入 $name',
      urlHint: 'http://192.168.1.10:8096',
      keyHint: '$name API Key',
      helpText: 'API Key 可在 $name 的用户设置中生成。',
      emptyUrlMessage: '请填写服务器地址',
      successMessage: '连接成功',
      initialUrl: current.serverUrl,
      initialKey: current.apiKey,
      initialTrust: current.trustSelfSigned,
      onTest: (url, key, trust, {String extra = ''}) async {
        final client = MediaServerClient(baseUrl: url, apiKey: key, trustSelfSigned: trust);
        try {
          // 能取到媒体列表即视为连接正常（库为空也算连通）。
          await client.library(limit: 1);
          return null;
        } catch (e) {
          return '$e';
        } finally {
          client.dispose();
        }
      },
    ),
  );
  if (result == null) return null;
  return VideoSource(
    type: type,
    serverUrl: result.url,
    apiKey: result.key,
    trustSelfSigned: result.trustSelfSigned,
  );
}
