import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../audio/audio_player_page.dart';
import '../audio/cover_cache_store.dart';
import '../audio/music_controller.dart';
import '../audio/navidrome_client.dart';
import '../audio/track_extras.dart';
import '../dsm/dsm_client.dart';
import '../dsm/dsm_service.dart';
import '../dsm/models.dart';
import '../docker/docker_icons.dart';
import '../pages/folder_picker_page.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../video/video_library.dart' show naturalCompare;
import '../widgets/app_icon_tile.dart';
import '../widgets/feedback.dart';
import '../widgets/nav_bar.dart';
import '../widgets/server_link_dialog.dart';
import '../widgets/surfaces.dart';
import '../widgets/source_colors.dart';
import '../widgets/ui_kit.dart';

/// 音乐入口页：DSM 文件夹 / Navidrome，布局与视频、相册页一致。
///
/// DSM 文件夹来源递归查找音频文件并平铺展示；Navidrome 走 Subsonic 协议。
/// 只有 DSM 来源能拿到 DSM 文件路径，因此只有它支持创建共享链接。
class MusicPage extends StatefulWidget {
  final bool active;
  const MusicPage({super.key, this.active = true});

  @override
  State<MusicPage> createState() => _MusicPageState();
}

class _MusicPageState extends State<MusicPage> {
  List<FileEntry> _tracks = [];
  bool _loading = true;
  bool _refreshing = false;
  String? _error;
  String _query = '';
  final _search = TextEditingController();
  int _loadToken = 0;

  /// 列表滚动控制器（定位当前播放曲目用）。
  final ScrollController _scroll = ScrollController();

  /// 按曲目路径缓存列表缩略图：空值表示"没有封面"，避免滚动时反复读文件头。
  final Map<String, TrackExtras?> _coverCache = {};

  /// 封面加载串行队列：一次只读一首，避免滚动时并发读文件头造成卡顿。
  Future<void> _coverQueue = Future.value();

  @override
  void initState() {
    super.initState();
    // 页面每次新建都要读取曲库：此前只在切换来源时调用 _load()，
    // 退出再进入时 _loading 一直是 true，表现为「一直在加载、歌曲全没了」。
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// 当前来源对应的流地址生成器。
  String Function(FileEntry) _urlBuilder(AppState state) {
    final source = state.musicSource;
    if (source.type == MusicSourceType.navidrome) {
      return (entry) => NavidromeClient.streamUrlFor(
        baseUrl: source.serverUrl,
        username: source.username,
        password: source.password,
        songId: entry.path,
      );
    }
    final service = state.service;
    return (entry) => service == null ? '' : service.downloadUri(entry.path, open: true).toString();
  }

  Future<void> _load({bool keepExisting = false}) async {
    final token = ++_loadToken;
    final state = context.read<AppState>();
    final source = state.musicSource;
    // 切换/重新加载来源后，旧曲目的封面缓存不再适用。
    if (!keepExisting) _coverCache.clear();
    setState(() {
      _loading = !keepExisting;
      _refreshing = keepExisting;
      _error = null;
      if (!keepExisting) _tracks = [];
    });
    try {
      if (!source.configured) {
        if (token != _loadToken || !mounted) return;
        setState(() => _loading = false);
        return;
      }
      if (source.type == MusicSourceType.folder) {
        final service = state.service;
        if (service == null) throw const DsmException(-1, '未连接群晖设备');
        final list = await _scanFolder(service, source.folderPath);
        if (token != _loadToken || !mounted) return;
        setState(() {
          _tracks = list;
          _loading = false;
          _refreshing = false;
        });
        return;
      }
      // Navidrome
      final client = NavidromeClient(
        baseUrl: source.serverUrl,
        username: source.username,
        password: source.password,
        trustSelfSigned: source.trustSelfSigned,
      );
      try {
        final songs = await client.songs();
        if (token != _loadToken || !mounted) return;
        setState(() {
          _tracks = songs;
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
      });
    }
  }

  /// 递归扫描目录下的音频文件（跳过系统目录，限制深度与数量避免卡死）。
  Future<List<FileEntry>> _scanFolder(DsmService service, String root) async {
    final result = <FileEntry>[];
    final queue = <String>[root.replaceAll(RegExp(r'/+$'), '')];
    final visited = <String>{};
    const maxDirs = 300;
    const maxEntries = 20000;
    var scanned = 0;
    while (queue.isNotEmpty && scanned < maxDirs && result.length < maxEntries) {
      final dir = queue.removeAt(0);
      if (!visited.add(dir)) continue;
      List<FileEntry> entries;
      try {
        entries = await service.files(dir);
      } catch (_) {
        continue;
      }
      scanned++;
      for (final e in entries) {
        if (e.isDir) {
          final n = e.name.toLowerCase();
          // 跳过系统缩略图与回收站目录。
          if (n.startsWith('@') || n.startsWith('#') || n.startsWith('.')) continue;
          queue.add(e.path);
          continue;
        }
        if (e.kind == FileKind.audio) {
          // DSM 的 owner 是文件所有者（系统账号），不是歌手；列表与通知栏都不该显示它。
          result.add(FileEntry(
            name: e.name,
            path: e.path,
            isDir: false,
            size: e.size,
            mtime: e.mtime,
          ));
        }
      }
    }
    result.sort((a, b) => naturalCompare(a.name, b.name));
    return result;
  }

  Future<void> _pickFolder() async {
    final current = context.read<AppState>().musicSource;
    final startPath = current.type == MusicSourceType.folder && current.folderPath.isNotEmpty ? current.folderPath : '/';
    final path = await Navigator.of(context).push<String>(appRoute(FolderPickerPage(initialPath: startPath, title: '选择音乐目录')));
    if (path == null || path.isEmpty || !mounted) return;
    await context.read<AppState>().setMusicSource(MusicSource(type: MusicSourceType.folder, folderPath: path.trim()));
    if (mounted) await _load();
  }

  Future<void> _connectNavidrome() async {
    final current = context.read<AppState>().musicSource;
    final result = await showDialog<ServerLinkResult>(
      context: context,
      builder: (_) => ServerLinkDialog(
        title: '接入 Navidrome',
        urlHint: 'http://192.168.1.10:4533',
        keyHint: '密码',
        keyLabel: '密码',
        helpText: '填写 Navidrome 的账号与密码（Subsonic 协议）。',
        emptyUrlMessage: '请填写服务器地址',
        successMessage: '连接成功',
        initialUrl: current.serverUrl,
        initialKey: current.password,
        initialTrust: current.trustSelfSigned,
        extraFieldLabel: '用户名',
        extraFieldHint: 'Navidrome 用户名',
        initialExtra: current.username,
        onTest: (url, key, trust, {String extra = ''}) async {
          if (extra.trim().isEmpty) return '请填写用户名';
          final client = NavidromeClient(baseUrl: url, username: extra.trim(), password: key, trustSelfSigned: trust);
          try {
            await client.ping();
            return null;
          } catch (e) {
            return '$e';
          } finally {
            client.dispose();
          }
        },
      ),
    );
    if (result == null || !mounted) return;
    await context.read<AppState>().setMusicSource(MusicSource(
      type: MusicSourceType.navidrome,
      serverUrl: result.url,
      username: result.extra,
      password: result.key,
      trustSelfSigned: result.trustSelfSigned,
    ));
    if (mounted) await _load();
  }

  Future<void> _changeSource() async {
    final current = context.read<AppState>().musicSource;
    await showAppSheet(
      context,
      title: '音乐来源',
      subtitle: '选择音乐从哪里读取',
      children: [
        _sourceOption(
          icon: Icons.music_note_rounded,
          colors: const [Color(0xFFFF9FB6), Color(0xFFFF6E93)],
          title: 'DSM 文件夹',
          subtitle: current.type == MusicSourceType.folder ? '当前：${current.folderPath}' : '递归读取指定目录下的音频',
          onTap: () {
            Navigator.pop(context);
            _pickFolder();
          },
        ),
        _sourceOption(
          icon: Icons.cloud_rounded,
          colors: const [Color(0xFF6FB6FF), Color(0xFF2F7CFF)],
          title: 'Navidrome',
          subtitle: current.type == MusicSourceType.navidrome ? '当前：${current.serverUrl}' : '填写地址、用户名与密码',
          brand: 'navidrome',
          onTap: () {
            Navigator.pop(context);
            _connectNavidrome();
          },
        ),
        if (current.configured)
          SheetAction(
            icon: Icons.link_off_rounded,
            label: '清除音乐来源',
            danger: true,
            onTap: () async {
              Navigator.pop(context);
              await context.read<AppState>().setMusicSource(const MusicSource());
              await _load();
            },
          ),
      ],
    );
  }

  Widget _sourceOption({
    IconData? icon,
    required List<Color> colors,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    String? brand,
  }) {
    // 与相册/视频页一致：统一配色开启时用全局主题色；只能用 read（可能在弹窗回调里调用）。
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
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                gradient: LinearGradient(colors: effectiveColors),
                borderRadius: BorderRadius.circular(14),
                boxShadow: [BoxShadow(color: effectiveColors.last.withValues(alpha: 0.25), blurRadius: 12, offset: const Offset(0, 5))],
              ),
              // 能取到品牌图标（如 Navidrome 官方图标）就用真实的，取不到再回落到通用图标。
              child: brand != null
                  ? _BrandIcon(name: brand, fallback: icon ?? Icons.cloud_rounded)
                  : Icon(icon ?? Icons.music_note_rounded, size: 22, color: Colors.white),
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

  void _play(int index) {
    final state = context.read<AppState>();
    final source = state.musicSource;
    Navigator.of(context).push(appRoute(AudioPlayerPage(
      tracks: _visible,
      initialIndex: index,
      urlBuilder: _urlBuilder(state),
      // 只有 DSM 来源能拿到 DSM 路径，才能创建共享链接。
      canShare: source.canShare,
    )));
  }

  List<FileEntry> get _visible {
    if (_query.isEmpty) return _tracks;
    final q = _query.toLowerCase();
    return _tracks.where((e) => e.name.toLowerCase().contains(q) || e.owner.toLowerCase().contains(q)).toList();
  }

  @override
  Widget build(BuildContext context) {
    final source = context.watch<AppState>().musicSource;
    final c = context.colors;
    String subtitle;
    if (!source.configured) {
      subtitle = '选择音乐来源';
    } else if (_error != null) {
      subtitle = source.label;
    } else {
      subtitle = '${source.label} · ${_tracks.length} 首';
    }
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: PageScaffold(
        child: Column(
          children: [
            DetailHeader(
              title: '音乐',
              subtitle: subtitle,
              actions: [
                _refreshing
                    ? const SizedBox(width: 38, height: 38, child: Padding(padding: EdgeInsets.all(9), child: CircularProgressIndicator(strokeWidth: 2.2)))
                    : CircleIconButton(icon: Icons.refresh_rounded, onTap: source.configured ? () => _load(keepExisting: true) : null, size: 20),
                const SizedBox(width: 4),
                CircleIconButton(icon: Icons.tune_rounded, onTap: _changeSource, size: 20),
              ],
            ),
            if (source.configured && !_loading && _error == null)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 2, 20, 8),
                child: SearchPill(
                  hint: '搜索歌曲或歌手',
                  controller: _search,
                  onChanged: (v) => setState(() => _query = v.trim()),
                ),
              ),
            Expanded(child: !source.configured ? _buildSetup() : _buildList(c)),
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
                  gradient: const LinearGradient(colors: [Color(0xFFFF9FB6), Color(0xFFFF6E93)]),
                  borderRadius: BorderRadius.circular(24),
                  boxShadow: [BoxShadow(color: const Color(0xFFFF6E93).withValues(alpha: 0.3), blurRadius: 22, offset: const Offset(0, 10))],
                ),
                child: const Icon(Icons.music_note_rounded, size: 38, color: Colors.white),
              ),
              const SizedBox(height: 16),
              Text('设置你的音乐库', style: context.texts.headlineSmall),
              const SizedBox(height: 6),
              Text(
                '可以递归读取 DSM 文件夹里的音频，也可以接入 Navidrome。',
                textAlign: TextAlign.center,
                style: context.texts.bodySmall?.copyWith(color: c.textTertiary, height: 1.6),
              ),
            ],
          ),
        ),
        const SizedBox(height: 24),
        _sourceOption(
          icon: Icons.music_note_rounded,
          colors: const [Color(0xFFFF9FB6), Color(0xFFFF6E93)],
          title: '选择 DSM 文件夹',
          subtitle: '选总目录即可，自动向下查找音频',
          onTap: _pickFolder,
        ),
        _sourceOption(
          icon: Icons.cloud_rounded,
          colors: const [Color(0xFF6FB6FF), Color(0xFF2F7CFF)],
          title: 'Navidrome',
          subtitle: '填写服务器地址、用户名与密码',
          brand: 'navidrome',
          onTap: _connectNavidrome,
        ),
        const SizedBox(height: 8),
        Text(
          '提示：DSM 文件夹来源支持创建共享链接；Navidrome 走 Subsonic 协议，'
          '路径不归 DSM 管理，因此不提供分享功能。',
          style: context.texts.labelSmall?.copyWith(color: c.textTertiary, height: 1.6),
        ),
      ],
    );
  }

  Widget _buildList(AppColors c) {
    if (_loading) return const Center(child: CircularProgressIndicator(strokeWidth: 2.4));
    if (_error != null) {
      return Center(
        child: EmptyHint(
          icon: Icons.cloud_off_rounded,
          title: '读取音乐失败',
          subtitle: _error,
          action: FilledButton(onPressed: _load, child: const Text('重试')),
        ),
      );
    }
    final list = _visible;
    if (list.isEmpty) {
      return Center(
        child: EmptyHint(
          icon: Icons.music_off_outlined,
          title: _query.isEmpty ? '没有找到音频' : '没有匹配的结果',
          subtitle: _query.isEmpty ? '换一个目录，或接入 Navidrome' : '换个关键词试试',
          action: _query.isEmpty ? OutlinedButton(onPressed: _changeSource, child: const Text('更换来源')) : null,
        ),
      );
    }
    final state = context.watch<AppState>();
    final accent = state.unifyAccent ? state.accentColor : c.primary;
    return ListenableBuilder(
      listenable: MusicController.instance,
      builder: (context, _) {
        final currentPath = MusicController.instance.track?.path;
        final currentIndex = currentPath == null ? -1 : list.indexWhere((e) => e.path == currentPath);
        return Stack(
          children: [
            ListView.separated(
              controller: _scroll,
              physics: const BouncingScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 100),
              itemCount: list.length,
              separatorBuilder: (_, __) => const SizedBox(height: 8),
              itemBuilder: (context, index) {
                final e = list[index];
                final isCurrent = e.path == currentPath;
                // DSM 文件的封面嵌在文件头里：滚到可见时才按需加载，避免列表卡顿。
                if (e.coverUrl.isEmpty && e.path.startsWith('/') && !_coverCache.containsKey(e.path)) {
                  _requestCover(e);
                }
                return SoftCard(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  radius: 14,
                  onTap: () => _play(index),
                  child: Row(
                    children: [
                      _coverThumb(e, c),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              e.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: context.texts.bodyMedium?.copyWith(
                                    color: isCurrent ? accent : null,
                                    fontWeight: isCurrent ? FontWeight.w600 : null,
                                  ),
                            ),
                            // subtitle 为「歌手 · 专辑」，DSM 来源为空。
                            if (e.subtitle.isNotEmpty) ...[
                              const SizedBox(height: 2),
                              Text(e.subtitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.texts.labelSmall?.copyWith(color: c.textTertiary)),
                            ],
                          ],
                        ),
                      ),
                      Icon(Icons.play_circle_outline_rounded, size: 20, color: isCurrent ? accent : c.textTertiary),
                    ],
                  ),
                );
              },
            ),
            // 定位按钮上移，避开贴底的全局悬浮播放条；未播放（或当前曲目不在列表）时禁用。
            Positioned(
              right: 20,
              bottom: 88,
              child: FloatingActionButton.small(
                heroTag: 'music_locate_track',
                onPressed: currentIndex >= 0 ? () => _scrollToTrack(currentIndex) : null,
                backgroundColor: currentIndex >= 0 ? accent : c.surface.withValues(alpha: 0.9),
                foregroundColor: currentIndex >= 0 ? Colors.white : c.textTertiary,
                child: const Icon(Icons.my_location_rounded, size: 20),
              ),
            ),
          ],
        );
      },
    );
  }

  /// 列表缩略图：内嵌封面 / 专辑封面优先，读不到才用默认音符。
  Widget _coverThumb(FileEntry e, AppColors c) {
    Widget child;
    final extras = _coverCache[e.path];
    if (e.coverUrl.isNotEmpty) {
      child = Image.network(
        e.coverUrl,
        fit: BoxFit.cover,
        cacheWidth: 108,
        errorBuilder: (_, __, ___) => Icon(Icons.music_note_rounded, size: 19, color: c.primary),
      );
    } else if (extras?.coverBytes != null && extras!.coverBytes!.isNotEmpty) {
      child = Image.memory(extras.coverBytes!, fit: BoxFit.cover, gaplessPlayback: true);
    } else if (extras?.coverUrl != null && extras!.coverUrl!.isNotEmpty) {
      child = Image.network(
        extras.coverUrl!,
        fit: BoxFit.cover,
        cacheWidth: 108,
        headers: context.read<AppState>().imageHeaders,
        errorBuilder: (_, __, ___) => Icon(Icons.music_note_rounded, size: 19, color: c.primary),
      );
    } else {
      child = Icon(Icons.music_note_rounded, size: 19, color: c.primary);
    }
    return Container(
      width: 36,
      height: 36,
      decoration: BoxDecoration(color: c.primary.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(11)),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }

  /// 请求加载单首曲目封面：加入串行队列，一次只读一首，降低滚动时的卡顿。
  ///
  /// 命中磁盘缓存时直接读取本地字节，不再发 Range 请求读文件头，
  /// 应用重启后缩略图也能立刻显示。
  void _requestCover(FileEntry e) {
    // 先占位，避免同一帧内多个可见条目重复入队。
    _coverCache[e.path] = null;
    _coverQueue = _coverQueue.then((_) => _loadOneCover(e)).catchError((_) {});
  }

  Future<void> _loadOneCover(FileEntry e) async {
    if (!mounted) return;
    // 切歌/换来源后该曲目已不在当前列表，跳过过期任务。
    if (!_tracks.any((t) => t.path == e.path)) return;

    // 1. 磁盘缓存：重启后仍可直接显示，零网络开销。
    final cached = await CoverCacheStore.instance.read(e.path);
    if (!mounted) return;
    if (cached != null && cached.isNotEmpty) {
      setState(() => _coverCache[e.path] = TrackExtras(coverBytes: cached));
      return;
    }

    // 2. 未命中：读文件头 / 扫同目录封面（此时队列保证只有一首在加载）。
    final state = context.read<AppState>();
    final resolver = TrackExtrasResolver(service: state.service, headers: state.imageHeaders);
    final extras = await resolver.resolveCover(e);
    if (!mounted) return;
    if (extras.coverBytes != null && extras.coverBytes!.isNotEmpty) {
      unawaited(CoverCacheStore.instance.write(e.path, extras.coverBytes!));
    }
    setState(() => _coverCache[e.path] = extras);
  }

  /// 把当前播放曲目滚动到列表中间。
  void _scrollToTrack(int index) {
    if (!_scroll.hasClients) return;
    // 每行 56 高 + 8 间距。
    const row = 64.0;
    final viewport = _scroll.position.viewportDimension;
    final target = (index * row + 28 - viewport / 2).clamp(0.0, _scroll.position.maxScrollExtent);
    _scroll.animateTo(target, duration: const Duration(milliseconds: 320), curve: Curves.easeOut);
  }
}

/// 来源品牌图标：复用 dashboard-icons 的解析与缓存（与 Docker 页共用），
/// 取不到时回落到通用图标。
class _BrandIcon extends StatefulWidget {
  final String name;
  final IconData fallback;
  const _BrandIcon({required this.name, required this.fallback});

  @override
  State<_BrandIcon> createState() => _BrandIconState();
}

class _BrandIconState extends State<_BrandIcon> {
  String? _url;

  @override
  void initState() {
    super.initState();
    unawaited(_resolve());
  }

  Future<void> _resolve() async {
    final cachedUrl = DockerIconStore.cached(widget.name);
    if (cachedUrl != null && cachedUrl != noneMarker) {
      if (mounted) setState(() => _url = cachedUrl);
      return;
    }
    final url = await DockerIconStore.resolve(name: widget.name);
    if (url != null && mounted) setState(() => _url = url);
  }

  @override
  Widget build(BuildContext context) {
    final url = _url;
    if (url == null || url.isEmpty) {
      return Icon(widget.fallback, size: 22, color: Colors.white);
    }
    return Image.network(
      url,
      width: 26,
      height: 26,
      fit: BoxFit.contain,
      errorBuilder: (_, __, ___) => Icon(widget.fallback, size: 22, color: Colors.white),
    );
  }
}
