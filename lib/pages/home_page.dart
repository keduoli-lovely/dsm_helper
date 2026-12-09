import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../downloads/download_tools.dart';
import '../dsm/dsm_client.dart';
import '../dsm/dsm_service.dart';
import '../dsm/models.dart';
import '../photos/immich_client.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/app_icon_tile.dart';
import '../widgets/feedback.dart';
import '../widgets/file_visual.dart';
import '../widgets/nas_device.dart';
import '../widgets/nav_bar.dart';
import '../widgets/surfaces.dart';
import '../widgets/ui_kit.dart';
import '../widgets/user_avatar.dart';
import '../video/video_page.dart';
import 'docker_page.dart';
import 'files_browser_page.dart';
import 'logs_page.dart';
import 'monitor_page.dart';
import 'music_page.dart';
import 'photos_page.dart';
import 'shared_links_page.dart';
import 'storage_page.dart';
import 'users_page.dart';

class HomePage extends StatefulWidget {
  final void Function(int tab) onOpenTab;
  const HomePage({super.key, required this.onOpenTab});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  Timer? _timer;
  List<DownloadTask> _downloads = [];
  List<DsmPackage> _packages = [];
  List<LogEntry> _logs = [];
  List<FileEntry> _recentFiles = [];
  List<PhotoItem> _photos = [];
  List<DockerContainer> _dockerContainers = [];
  Map<String, dynamic>? _network;
  bool _busy = false;
  bool _editing = false;
  int _tick = 0;
  final ScrollController _scroll = ScrollController();
  bool _topCollapsed = false;

  /// 顶部是否已经盖住内容：只用来决定顶栏要不要铺底色/投影。
  /// 与 [_topCollapsed]（搜索框收起）分开——搜索框到 80 才收，
  /// 但底色必须一开始滑动就出现，否则内容会从透明的顶栏下穿过去。
  bool _topScrolled = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
    _startPolling();
  }

  /// 启动状态轮询（每 5 秒刷新利用率，每 15 秒测一次延迟）。
  void _startPolling() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 5), (_) {
      _tick++;
      _refreshUtilization();
      if (_tick % 3 == 0) context.read<AppState>().measureLatency();
    });
  }

  void _stopPolling() {
    _timer?.cancel();
    _timer = null;
  }

  void _onScroll() {
    final collapsed = _scroll.offset > 80;
    final scrolled = _scroll.offset > 4;
    if (collapsed != _topCollapsed && mounted) setState(() => _topCollapsed = collapsed);
    if (scrolled != _topScrolled && mounted) setState(() => _topScrolled = scrolled);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopPolling();
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startPolling();
      _load();
    } else if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden || state == AppLifecycleState.detached) {
      // 退到后台时停止轮询，避免无意义的网络请求与耗电。
      _stopPolling();
    }
  }

  Future<void> _refreshUtilization() async {
    final state = context.read<AppState>();
    if (state.service == null) return;
    try {
      await state.refreshUtilization();
    } catch (_) {}
  }

  Future<void> _load() async {
    final state = context.read<AppState>();
    if (state.service == null) return;
    setState(() => _busy = true);
    try {
      await state.refreshHome();
      await _loadExtras(state);
    } on DsmException catch (e) {
      if (mounted) showErrorToast(context, e.message);
    } catch (_) {
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loadExtras(AppState state) async {
    final widgets = state.homeWidgets;
    final service = state.service!;
    if (widgets.contains(HomeWidgetType.transfers)) {
      try {
        _downloads = await _loadDownloads(state);
      } catch (_) {
        _downloads = [];
      }
    }
    if (widgets.contains(HomeWidgetType.packages)) {
      try {
        _packages = await service.packages();
      } catch (_) {
        _packages = [];
      }
    }
    if (widgets.contains(HomeWidgetType.logs)) {
      try {
        _logs = (await service.logs()).take(3).toList();
      } catch (_) {
        _logs = [];
      }
    }
    if (widgets.contains(HomeWidgetType.network)) {
      try {
        _network = await service.networkInfo();
      } catch (_) {
        _network = null;
      }
    }
    if (widgets.contains(HomeWidgetType.recentFiles)) {
      try {
        _recentFiles = await _loadRecent(service);
      } catch (_) {
        _recentFiles = [];
      }
    }
    if (widgets.contains(HomeWidgetType.photos)) {
      _photos = await _loadPhotos(state);
    }
    if (widgets.contains(HomeWidgetType.docker)) {
      try {
        _dockerContainers = await service.dockerContainers();
      } catch (_) {
        _dockerContainers = [];
      }
    }
    if (mounted) setState(() {});
  }

  Future<List<DownloadTask>> _loadDownloads(AppState state) async {
    final tool = state.activeTool;
    if (tool == null) return const [];
    final adapter = adapterFor(tool, state.service);
    try {
      return await adapter.list();
    } finally {
      adapter.dispose();
    }
  }

  Future<List<FileEntry>> _loadRecent(DsmService service) async {
    final shares = await service.shares();
    final files = <FileEntry>[];
    for (final share in shares.take(3)) {
      try {
        final entries = await service.files(share.path);
        files.addAll(entries.where((e) => !e.isDir));
      } catch (_) {}
    }
    files.sort((a, b) => (b.mtime ?? DateTime(0)).compareTo(a.mtime ?? DateTime(0)));
    return files.take(4).toList();
  }

  Future<List<PhotoItem>> _loadPhotos(AppState state) async {
    final source = state.photoSource;
    if (!source.configured) return const [];
    try {
      if (source.type == PhotoSourceType.folder) {
        return (await state.service!.folderPhotoPage(source.folderPath, limit: 12)).take(6).toList();
      }
      if (source.type == PhotoSourceType.synologyPhotos) {
        return (await state.service!.synologyPhotoItems(limit: 6));
      }
      if (source.type == PhotoSourceType.immich) {
        final client = ImmichClient(url: source.immichUrl, apiKey: source.immichKey);
        try {
          return (await client.search(page: 1, size: 6)).take(6).toList();
        } finally {
          client.dispose();
        }
      }
    } catch (_) {}
    return const [];
  }

  Future<void> _removeWidget(HomeWidgetType type) async {
    await context.read<AppState>().toggleHomeWidget(type, false);
    if (mounted) setState(() {});
  }

  void _openAddWidgets() => showAddWidgetSheet(context);

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final c = context.colors;
    final storage = state.storage;
    final util = state.utilization;

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: PageScaffold(
        child: Stack(
          children: [
            RefreshIndicator(
              onRefresh: _load,
              edgeOffset: 8,
              color: c.primary,
              child: ListView(
                controller: _scroll,
                physics: const AlwaysScrollableScrollPhysics(parent: BouncingScrollPhysics()),
                padding: EdgeInsets.fromLTRB(20, 68, 20, _editing ? 104 : 132),
                children: [
                  Entrance(index: 1, child: _DeviceHeader(state: state)),
                  const SizedBox(height: 24),
                  Entrance(index: 2, child: _QuickGrid(onOpenTab: widget.onOpenTab, editing: _editing)),
                  const SizedBox(height: 20),
                  for (var i = 0; i < state.homeWidgets.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 16),
                      child: Entrance(
                        index: 3 + i,
                        child: _buildWidget(state, state.homeWidgets[i], storage, util),
                      ),
                    ),
                  if (state.homeWidgets.isEmpty)
                    EmptyHint(
                      icon: Icons.dashboard_customize_rounded,
                      title: '首页还没有组件',
                      subtitle: '点击右上角编辑按钮，或添加一个组件',
                      action: FilledButton(onPressed: _openAddWidgets, child: const Text('添加组件')),
                    ),
                  const SizedBox(height: 10),
                  Center(
                    child: Text(
                      _busy ? '正在同步设备状态…' : '刚刚更新 · ${_clock(util?.sampledAt)}',
                      style: context.texts.labelSmall?.copyWith(color: c.textTertiary),
                    ),
                  ),
                ],
              ),
            ),
            // 顶部头像/搜索/通知常驻；下滑时搜索框收起为搜索图标。
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                padding: const EdgeInsets.fromLTRB(20, 6, 20, 12),
                decoration: BoxDecoration(
                  // 未滚动时完全透明：让整页渐变背景一直铺到屏幕最顶端，
                  // 否则顶栏会在状态栏位置压出一条浅色空带，看着像「没铺满」。
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: _topScrolled
                        ? [
                            c.surface.withValues(alpha: 0.98),
                            c.surface.withValues(alpha: _topCollapsed ? 0.94 : 0.0),
                          ]
                        : [Colors.transparent, Colors.transparent],
                  ),
                  boxShadow: _topCollapsed ? [BoxShadow(color: Colors.black.withValues(alpha: 0.10), blurRadius: 12, offset: const Offset(0, 4))] : null,
                ),
                child: SafeArea(
                  bottom: false,
                  child: _TopBar(
                    editing: _editing,
                    collapsed: _topCollapsed,
                    onAvatar: () => widget.onOpenTab(4),
                    onSearch: () => _showSearchHint(context),
                    onTransfers: () => widget.onOpenTab(2),
                    onBell: () => _showNotice(context),
                    onEdit: () {
                      final next = !_editing;
                      setState(() => _editing = next);
                      context.read<AppState>().setHomeEditing(next);
                    },
                  ),
                ),
              ),
            ),
            // 编辑模式底部固定操作条（底部导航此时已隐藏，不会重叠）。
          ],
        ),
      ),
    );
  }

  Widget _buildWidget(AppState state, HomeWidgetType type, StorageSnapshot? storage, Utilization? util) {
    final child = switch (type) {
      HomeWidgetType.resource => _ResourceCard(
          utilization: util,
          storage: storage,
          systemInfo: state.systemInfo,
          error: state.utilizationError,
          onOpen: () => Navigator.of(context).push(appRoute(const MonitorPage())),
          onRetry: () => state.refreshUtilization(),
        ),
      HomeWidgetType.storage => _StorageCard(
          storage: storage,
          onOpen: () => Navigator.of(context).push(appRoute(const StoragePage())),
        ),
      HomeWidgetType.transfers => _TransferCard(
          tasks: _downloads.where((t) => !t.isFinished).toList(),
          onOpen: () => widget.onOpenTab(2),
        ),
      HomeWidgetType.overview => _OverviewCard(
          info: state.systemInfo,
          onOpen: () => widget.onOpenTab(4),
        ),
      HomeWidgetType.network => _NetworkCard(
          network: _network,
          utilization: util,
          onOpen: () => widget.onOpenTab(4),
        ),
      HomeWidgetType.disks => _DisksCard(
          storage: storage,
          onOpen: () => Navigator.of(context).push(appRoute(const StoragePage())),
        ),
      HomeWidgetType.recentFiles => _RecentFilesCard(
          files: _recentFiles,
          onOpen: () {
            if (_recentFiles.isEmpty) return;
            final parent = _recentFiles.first.path.substring(0, _recentFiles.first.path.lastIndexOf('/'));
            Navigator.of(context).push(appRoute(FilesBrowserPage(initialPath: parent)));
          },
        ),
      HomeWidgetType.quickActions => _QuickActionsCard(
          onShutdown: () => _powerAction('shutdown'),
          onReboot: () => _powerAction('reboot'),
          onOpenWeb: () => _openWeb(),
        ),
      HomeWidgetType.photos => _PhotosCard(
          photos: _photos,
          configured: state.photoSource.configured,
          onOpen: () => Navigator.of(context).push(appRoute(const PhotosPage())),
        ),
      HomeWidgetType.packages => _PackagesCard(
          packages: _packages,
          onOpen: () => widget.onOpenTab(3),
        ),
      HomeWidgetType.logs => _LogsCard(
          logs: _logs,
          onOpen: () => Navigator.of(context).push(appRoute(const LogsPage())),
        ),
      HomeWidgetType.docker => _DockerCard(
          containers: _dockerContainers,
          onOpen: () => Navigator.of(context).push(appRoute(const DockerPage())),
        ),
    };

    if (!_editing) return child;
    return Padding(
      padding: const EdgeInsets.only(top: 8, right: 8),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          child,
          Positioned(
            top: -8,
            right: -8,
            child: GestureDetector(
              onTap: () => _removeWidget(type),
              child: Container(
                width: 26,
                height: 26,
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.error,
                  shape: BoxShape.circle,
                  boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 8, offset: Offset(0, 3))],
                ),
                child: const Icon(Icons.remove_rounded, size: 18, color: Colors.white),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _powerAction(String action) async {
    final isShutdown = action == 'shutdown';
    final ok = await showConfirm(
      context,
      title: isShutdown ? '确认关闭群晖？' : '确认重启群晖？',
      message: isShutdown ? '设备将安全关机，之后需要手动开机。' : '设备将在约 2 分钟后重新上线。',
      confirmText: isShutdown ? '关机' : '重启',
      danger: true,
    );
    if (!ok) return;
    if (!mounted) return;
    try {
      await context.read<AppState>().service!.power(action);
      if (mounted) showToast(context, isShutdown ? '已发送关机指令' : '已发送重启指令');
    } on DsmException catch (e) {
      if (mounted) showErrorToast(context, e.message);
    }
  }

  Future<void> _openWeb() async {
    final server = context.read<AppState>().server;
    if (server == null) return;
    await launchUrl(Uri.parse(server.baseUrl), mode: LaunchMode.externalApplication);
  }

  String _clock(DateTime? time) {
    if (time == null) return '—';
    return '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}:${time.second.toString().padLeft(2, '0')}';
  }

  void _showSearchHint(BuildContext context) {
    showAppSheet(
      context,
      title: '全局搜索',
      subtitle: '选择要搜索的位置',
      children: [
        SheetAction(
          icon: Icons.folder_open_rounded,
          label: '在文件中搜索',
          subtitle: '进入文件页按文件名搜索',
          onTap: () {
            Navigator.pop(context);
            widget.onOpenTab(1);
          },
        ),
        SheetAction(
          icon: Icons.apps_rounded,
          label: '在应用中心搜索',
          subtitle: '查找已安装的套件',
          onTap: () {
            Navigator.pop(context);
            widget.onOpenTab(3);
          },
        ),
        SheetAction(
          icon: Icons.photo_library_rounded,
          label: '打开相册',
          subtitle: '浏览 DSM / Synology Photos / Immich',
          onTap: () {
            Navigator.pop(context);
            Navigator.of(context).push(appRoute(const PhotosPage()));
          },
        ),
      ],
    );
  }

  void _showNotice(BuildContext context) {
    final storage = context.read<AppState>().storage;
    final volumes = storage?.volumes ?? const <VolumeInfo>[];
    final abnormal = volumes.where((v) => v.status.isNotEmpty && v.status != 'normal').toList();
    final healthy = abnormal.isEmpty;
    showAppSheet(
      context,
      title: '设备消息',
      subtitle: '来自群晖的系统通知',
      children: [
        SoftCard(
          shadow: false,
          padding: const EdgeInsets.all(14),
          color: context.colors.surfaceAlt,
          child: Row(
            children: [
              Icon(healthy ? Icons.verified_rounded : Icons.warning_amber_rounded, size: 20, color: healthy ? context.colors.success : context.colors.warning),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  healthy
                      ? (volumes.isEmpty ? '设备已连接，等待读取存储状态。' : '${volumes.length} 个存储空间状态正常，SMART 检测通过。')
                      : '${abnormal.first.name} 状态异常：${abnormal.first.status}',
                  style: context.texts.bodySmall,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _TopBar extends StatelessWidget {
  final bool editing;
  final bool collapsed;
  final VoidCallback onAvatar;
  final VoidCallback onSearch;
  final VoidCallback onTransfers;
  final VoidCallback onBell;
  final VoidCallback onEdit;
  const _TopBar({
    required this.editing,
    this.collapsed = false,
    required this.onAvatar,
    required this.onSearch,
    required this.onTransfers,
    required this.onBell,
    required this.onEdit,
  });

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final c = context.colors;
    return Row(
      children: [
        GestureDetector(
          onTap: onAvatar,
          child: UserAvatar(
            account: state.server?.account ?? '?',
            imagePath: state.customAvatarPath,
            size: 42,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 240),
            transitionBuilder: (child, anim) => ScaleTransition(scale: anim, child: child),
            child: collapsed
                ? Row(
                    key: const ValueKey('icon'),
                    mainAxisSize: MainAxisSize.max,
                    children: [
                      GestureDetector(
                        onTap: onSearch,
                        child: Container(
                          width: 38,
                          height: 38,
                          decoration: BoxDecoration(color: c.surfaceAlt, borderRadius: BorderRadius.circular(13)),
                          child: Icon(Icons.search_rounded, size: 20, color: c.textSecondary),
                        ),
                      ),
                      const SizedBox(width: 12),
                      // 胶囊放在 Flexible 里并裁剪：宽度不足时内部文字省略，
                      // 不会溢出压到右侧的传输 / 通知 / 编辑按钮。
                      Flexible(
                        child: ClipRect(
                          child: ConnectionStatus(online: state.online, latencyMs: state.latencyMs, lan: isLanAddress(state.server?.host ?? '')),
                        ),
                      ),
                    ],
                  )
                : SearchPill(key: const ValueKey('pill'), onTap: onSearch, hint: '搜索文件、套件'),
          ),
        ),
        const SizedBox(width: 4),
        if (editing)
          TextButton(
            onPressed: onEdit,
            child: Text('完成', style: context.texts.labelLarge?.copyWith(color: c.primary)),
          )
        else ...[
          CircleIconButton(icon: Icons.swap_vert_rounded, onTap: onTransfers),
          const SizedBox(width: 2),
          CircleIconButton(icon: Icons.notifications_none_rounded, onTap: onBell),
          const SizedBox(width: 2),
          CircleIconButton(icon: Icons.edit_rounded, onTap: onEdit, size: 20),
        ],
      ],
    );
  }
}

class _DeviceHeader extends StatelessWidget {
  final AppState state;
  const _DeviceHeader({required this.state});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final info = state.systemInfo;
    final name = state.deviceTitle;
    final lan = isLanAddress(state.server?.host ?? '');
    final version = info == null ? '正在读取设备信息' : '${info.model} · DSM ${info.dsmLabel}';

    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ConnectionStatus(online: state.online, latencyMs: state.latencyMs, lan: lan),
              const SizedBox(height: 8),
              GestureDetector(
                onTap: () => _showDeviceSheet(context),
                behavior: HitTestBehavior.opaque,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(name, style: context.texts.displayMedium, maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                    const SizedBox(width: 2),
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Icon(Icons.chevron_right_rounded, size: 26, color: c.textSecondary),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 4),
              Text(version, style: context.texts.bodySmall?.copyWith(color: c.textTertiary, fontSize: 12.5)),
            ],
          ),
        ),
        const SizedBox(width: 8),
        const NasDevice(width: 86),
      ],
    );
  }

  void _showDeviceSheet(BuildContext context) {
    final info = state.systemInfo;
    showAppSheet(
      context,
      title: state.server?.displayName ?? name,
      subtitle: state.server == null ? null : '${state.server!.account}@${state.server!.host}:${state.server!.port}',
      children: [
        SoftCard(
          shadow: false,
          color: context.colors.surfaceAlt,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          child: Column(
            children: [
              InfoRow(label: '设备名称', value: name),
              InfoRow(label: '型号', value: info?.model ?? '—'),
              InfoRow(label: 'DSM 版本', value: info?.dsmLabel ?? '—'),
              InfoRow(label: '运行时间', value: info == null ? '—' : formatUptime(info.uptime)),
              InfoRow(label: 'CPU 温度', value: info == null || info.temperature <= 0 ? 'null' : '${info.temperature.toStringAsFixed(0)} °C'),
              InfoRow(label: '序列号', value: (info?.serial.isNotEmpty ?? false) ? info!.serial : '—'),
            ],
          ),
        ),
      ],
    );
  }

  String get name => state.deviceTitle;
}

class _QuickGrid extends StatelessWidget {
  final void Function(int) onOpenTab;
  final bool editing;
  const _QuickGrid({required this.onOpenTab, this.editing = false});

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppState>();
    final items = <_QuickItem>[
      _QuickItem(label: '文件管理', icon: Icons.folder_rounded, colors: const [Color(0xFF63B3FF), Color(0xFF2E7BFF)], onTap: () => onOpenTab(1)),
      _QuickItem(label: '下载', icon: Icons.download_rounded, colors: const [Color(0xFF4BE0A8), Color(0xFF16C08E)], onTap: () => onOpenTab(2)),
      _QuickItem(
        label: '相册',
        icon: Icons.photo_library_rounded,
        colors: const [Color(0xFFB59BFF), Color(0xFF8A6BFF)],
        onTap: () => Navigator.of(context).push(appRoute(const PhotosPage())),
      ),
      _QuickItem(
        label: '视频',
        icon: Icons.play_circle_outline_rounded,
        colors: const [Color(0xFF6EC6FF), Color(0xFF3F8CFF)],
        onTap: () => Navigator.of(context).push(appRoute(const VideoPage())),
      ),
      _QuickItem(
        label: '音乐',
        icon: Icons.music_note_rounded,
        colors: const [Color(0xFFFF9FB6), Color(0xFFFF6E93)],
        onTap: () => Navigator.of(context).push(appRoute(const MusicPage())),
      ),
      _QuickItem(label: '套件中心', icon: Icons.storefront_rounded, colors: const [Color(0xFF5B9BFF), Color(0xFF3A6FF5)], onTap: () => onOpenTab(3)),
      _QuickItem(
        label: '资源监控',
        icon: Icons.monitor_heart_rounded,
        colors: const [Color(0xFF3F4A63), Color(0xFF222A3C)],
        onTap: () => Navigator.of(context).push(appRoute(const MonitorPage())),
      ),
      _QuickItem(
        label: '存储空间',
        icon: Icons.storage_rounded,
        colors: const [Color(0xFF55DFC4), Color(0xFF20BFA2)],
        onTap: () => Navigator.of(context).push(appRoute(const StoragePage())),
      ),
      _QuickItem(
        label: '日志',
        icon: Icons.receipt_long_rounded,
        colors: const [Color(0xFFFFD36E), Color(0xFFFFB020)],
        onTap: () => Navigator.of(context).push(appRoute(const LogsPage())),
      ),
      _QuickItem(
        label: '用户',
        icon: Icons.group_rounded,
        colors: const [Color(0xFFFFA1B8), Color(0xFFFF6E93)],
        onTap: () => Navigator.of(context).push(appRoute(const UsersPage())),
      ),
      _QuickItem(
        label: '共享链接',
        icon: Icons.link_rounded,
        colors: const [Color(0xFF6FC8FF), Color(0xFF2E9BF0)],
        onTap: () => Navigator.of(context).push(appRoute(const SharedLinksPage())),
      ),
      _QuickItem(
        label: 'Docker',
        icon: Icons.widgets_rounded,
        iconAsset: 'assets/icons/docker.png',
        colors: const [Color(0xFF3DA9FC), Color(0xFF2496ED)],
        onTap: () => Navigator.of(context).push(appRoute(const DockerPage())),
      ),
    ];

    // 编辑模式显示所有入口（含已隐藏的，供重新勾选），平时过滤掉隐藏项。
    final shown = editing ? items : items.where((e) => !appState.hiddenQuickEntries.contains(e.label)).toList();
    return GridView.count(
      crossAxisCount: 5,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      mainAxisSpacing: 16,
      crossAxisSpacing: 4,
      childAspectRatio: 0.78,
      children: [
        for (final item in shown) _quickTile(context, item, appState),
      ],
    );
  }

  Widget _quickTile(BuildContext context, _QuickItem item, AppState appState) {
    final c = context.colors;
    final hidden = appState.hiddenQuickEntries.contains(item.label);
    return GestureDetector(
      onTap: editing ? () => appState.toggleQuickEntry(item.label) : item.onTap,
      behavior: HitTestBehavior.opaque,
      child: Stack(
        children: [
          Column(
            children: [
              Opacity(
                opacity: editing && hidden ? 0.4 : 1,
                child: item.iconAsset != null
                    // 品牌 logo 也塞进同一套渐变图标块，并染成白色，保持与其它入口一致。
                    ? AppIconTile(
                        colors: item.colors,
                        size: 54,
                        child: Padding(
                          padding: const EdgeInsets.all(11),
                          child: Image.asset(
                            item.iconAsset!,
                            fit: BoxFit.contain,
                            color: Colors.white,
                            colorBlendMode: BlendMode.srcIn,
                          ),
                        ),
                      )
                    : AppIconTile(icon: item.icon, colors: item.colors, size: 54),
              ),
              const SizedBox(height: 7),
              Text(
                item.label,
                style: context.texts.labelMedium?.copyWith(fontSize: 11.5, color: editing && hidden ? c.textTertiary : c.textSecondary),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
          if (editing)
            Positioned(
              top: 0,
              right: 8,
              child: Icon(
                hidden ? Icons.check_circle_outline_rounded : Icons.check_circle_rounded,
                size: 18,
                color: hidden ? c.textTertiary : c.primary,
              ),
            ),
        ],
      ),
    );
  }
}

class _QuickItem {
  final String label;
  final IconData icon;
  final List<Color> colors;
  final VoidCallback onTap;
  final String? iconAsset;
  const _QuickItem({required this.label, required this.icon, required this.colors, required this.onTap, this.iconAsset});
}

class _WidgetMeta {
  final String label;
  final String description;
  final IconData icon;
  final Color color;
  const _WidgetMeta(this.label, this.description, this.icon, this.color);
}

_WidgetMeta _meta(HomeWidgetType type) => switch (type) {
      HomeWidgetType.resource => const _WidgetMeta('资源监控', 'CPU / 内存 / 存储 / 网络 / 硬盘', Icons.monitor_heart_rounded, Color(0xFF3D7BFF)),
      HomeWidgetType.storage => const _WidgetMeta('存储空间', '各存储空间的容量与使用率', Icons.storage_rounded, Color(0xFF28BFA2)),
      HomeWidgetType.transfers => const _WidgetMeta('传输任务', '下载中的任务与实时速度', Icons.swap_vert_rounded, Color(0xFF16C08E)),
      HomeWidgetType.overview => const _WidgetMeta('系统概览', '型号、DSM 版本、运行时间与温度', Icons.dns_rounded, Color(0xFF5B84F7)),
      HomeWidgetType.network => const _WidgetMeta('网络状态', '网口 IP、上下行速度与连接信息', Icons.lan_rounded, Color(0xFF4FA8FF)),
      HomeWidgetType.disks => const _WidgetMeta('硬盘健康', '硬盘温度与 SMART 状态', Icons.storage_rounded, Color(0xFFFFB020)),
      HomeWidgetType.recentFiles => const _WidgetMeta('最近文件', '最近修改的文件，快速打开', Icons.history_rounded, Color(0xFF8A6BFF)),
      HomeWidgetType.quickActions => const _WidgetMeta('快捷操作', '关机、重启与打开 DSM', Icons.bolt_rounded, Color(0xFFFF8F2E)),
      HomeWidgetType.photos => const _WidgetMeta('相册预览', '显示相册里最近的几张照片', Icons.photo_library_rounded, Color(0xFFFF6E93)),
      HomeWidgetType.packages => const _WidgetMeta('套件状态', '运行中的套件与数量', Icons.apps_rounded, Color(0xFF6C8BFF)),
      HomeWidgetType.logs => const _WidgetMeta('最新日志', '最近几条系统日志', Icons.receipt_long_rounded, Color(0xFF8A96AE)),
      HomeWidgetType.docker => const _WidgetMeta('Docker 容器', '容器运行状态与快捷操作', Icons.widgets_rounded, Color(0xFF2496ED)),
    };

class _WidgetCardHeader extends StatelessWidget {
  final String title;
  final IconData icon;
  final Color color;
  final String? action;
  final VoidCallback? onAction;
  const _WidgetCardHeader({required this.title, required this.icon, required this.color, this.action, this.onAction});

  @override
  Widget build(BuildContext context) {
    final effective = unifiedAccent(context, color);
    return SectionHeader(title: title, icon: icon, iconColor: effective, iconBg: effective.withValues(alpha: 0.12), action: action, onAction: onAction);
  }
}

// ---------- 组件卡片 ----------

class _ResourceCard extends StatelessWidget {
  final Utilization? utilization;
  final StorageSnapshot? storage;
  final SystemInfo? systemInfo;
  final String? error;
  final VoidCallback onOpen;
  final VoidCallback onRetry;
  const _ResourceCard({
    required this.utilization,
    required this.storage,
    required this.systemInfo,
    required this.error,
    required this.onOpen,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final util = utilization;
    final memGb = util == null || util.memUsedBytes <= 0 ? '—' : (util.memUsedBytes / 1024 / 1024 / 1024).toStringAsFixed(1);
    final diskTemps = storage?.disks.where((d) => d.temperature > 0).toList() ?? const <DiskInfo>[];
    final avgDiskTemp = diskTemps.isEmpty ? null : diskTemps.map((e) => e.temperature).reduce((a, b) => a + b) / diskTemps.length;
    final cpuTemp = systemInfo?.temperature ?? 0;
    final unavailable = util == null && error != null;

    return SoftCard(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _WidgetCardHeader(title: '资源监控', icon: Icons.monitor_heart_rounded, color: const Color(0xFF3D7BFF), action: '详情', onAction: onOpen),
          const SizedBox(height: 18),
          if (unavailable)
            Column(
              children: [
                Icon(Icons.signal_wifi_statusbar_null_rounded, size: 34, color: c.textTertiary),
                const SizedBox(height: 8),
                Text('无法获取资源监控数据', style: context.texts.titleSmall?.copyWith(color: c.textSecondary)),
                const SizedBox(height: 4),
                Text(error!, textAlign: TextAlign.center, style: context.texts.labelSmall?.copyWith(color: c.textTertiary)),
                const SizedBox(height: 10),
                OutlinedButton(onPressed: onRetry, child: const Text('重试')),
              ],
            )
          else ...[
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                RingGauge(value: (util?.cpuPercent ?? 0) / 100, label: 'CPU', size: 92, stroke: 7.5, valueText: util == null ? '—' : null),
                RingGauge(
                  value: (util?.memPercent ?? 0) / 100,
                  label: '内存',
                  size: 92,
                  stroke: 7.5,
                  valueText: memGb,
                  subText: memGb == '—' ? null : 'GB · ${util!.memPercent.toStringAsFixed(0)}%',
                  color: const Color(0xFF6C8BFF),
                  endColor: const Color(0xFF8FA5FF),
                ),
                RingGauge(
                  value: storage?.ratio ?? 0,
                  label: '存储',
                  size: 92,
                  stroke: 7.5,
                  color: const Color(0xFF32C8A2),
                  endColor: const Color(0xFF5BE3BE),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: _MiniStat(title: '网络', children: [
                    _MiniStatLine(icon: Icons.arrow_upward_rounded, value: util == null ? '—' : formatSpeed(util.netTx, compact: true)),
                    _MiniStatLine(icon: Icons.arrow_downward_rounded, value: util == null ? '—' : formatSpeed(util.netRx, compact: true)),
                  ]),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _MiniStat(title: '硬盘', children: [
                    _MiniStatLine(label: '读', value: util == null ? '—' : formatSpeed(util.diskRead, compact: true)),
                    _MiniStatLine(label: '写', value: util == null ? '—' : formatSpeed(util.diskWrite, compact: true)),
                  ]),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _MiniStat(title: '温度', children: [
                    _MiniStatLine(label: 'CPU', value: cpuTemp > 0 ? '${cpuTemp.toStringAsFixed(0)}°C' : 'null'),
                    _MiniStatLine(label: '硬盘', value: avgDiskTemp == null ? 'null' : '${avgDiskTemp.toStringAsFixed(0)}°C'),
                  ]),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _MiniStat extends StatelessWidget {
  final String title;
  final List<Widget> children;
  const _MiniStat({required this.title, required this.children});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 10),
      decoration: BoxDecoration(color: c.surfaceAlt, borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: context.texts.titleSmall?.copyWith(fontSize: 13.5)),
          const SizedBox(height: 7),
          ...children,
        ],
      ),
    );
  }
}

class _MiniStatLine extends StatelessWidget {
  final String? label;
  final IconData? icon;
  final String value;
  const _MiniStatLine({this.label, this.icon, required this.value});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          if (icon != null)
            Icon(icon, size: 11, color: c.textTertiary)
          else
            SizedBox(width: 22, child: Text(label ?? '', style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5))),
          const SizedBox(width: 2),
          Expanded(
            child: Text(
              value,
              style: tabular(context.texts.bodySmall?.copyWith(fontSize: 10.5, color: c.textSecondary)),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}

class _StorageCard extends StatelessWidget {
  final StorageSnapshot? storage;
  final VoidCallback onOpen;
  const _StorageCard({required this.storage, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final volumes = storage?.volumes ?? const <VolumeInfo>[];
    return SoftCard(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
      onTap: onOpen,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _WidgetCardHeader(title: '存储空间', icon: Icons.storage_rounded, color: const Color(0xFF28BFA2), action: '管理', onAction: onOpen),
          const SizedBox(height: 14),
          if (volumes.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text('无法获取存储空间信息', style: context.texts.bodySmall?.copyWith(color: c.textTertiary)),
            )
          else
            for (var i = 0; i < volumes.length; i++) ...[
              if (i > 0) const SizedBox(height: 14),
              _VolumeRow(volume: volumes[i]),
            ],
        ],
      ),
    );
  }
}

class _VolumeRow extends StatelessWidget {
  final VolumeInfo volume;
  const _VolumeRow({required this.volume});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final percent = (volume.ratio * 100).toStringAsFixed(0);
    final warn = volume.ratio > 0.85;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(color: c.primary.withValues(alpha: 0.10), borderRadius: BorderRadius.circular(10)),
              child: Icon(Icons.dns_rounded, size: 16, color: c.primary),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(volume.name, style: context.texts.titleSmall?.copyWith(fontSize: 14)),
                  const SizedBox(height: 2),
                  Text('${formatBytes(volume.used)} / ${formatBytes(volume.total)}', style: tabular(context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 11))),
                ],
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(color: (warn ? c.warning : c.success).withValues(alpha: 0.12), borderRadius: BorderRadius.circular(9)),
              child: Text('$percent%', style: tabular(context.texts.labelSmall?.copyWith(color: warn ? c.warning : c.success, fontSize: 11))),
            ),
          ],
        ),
        const SizedBox(height: 9),
        SoftProgressBar(
          value: volume.ratio,
          height: 6,
          colors: warn ? const [Color(0xFFFFB020), Color(0xFFFF8A3D)] : unifiedAccentColors(context, const [Color(0xFF2E6BFF), Color(0xFF63A0FF)]),
        ),
      ],
    );
  }
}

class _TransferCard extends StatelessWidget {
  final List<DownloadTask> tasks;
  final VoidCallback onOpen;
  const _TransferCard({required this.tasks, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SoftCard(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
      onTap: onOpen,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _WidgetCardHeader(title: '传输任务', icon: Icons.swap_vert_rounded, color: const Color(0xFF16C08E), action: '全部', onAction: onOpen),
          const SizedBox(height: 14),
          if (tasks.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text('当前没有进行中的传输任务', style: context.texts.bodySmall?.copyWith(color: c.textTertiary)),
            )
          else
            for (var i = 0; i < tasks.length && i < 2; i++) ...[
              if (i > 0) const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(child: Text(tasks[i].title, style: context.texts.titleSmall?.copyWith(fontSize: 13.5), maxLines: 1, overflow: TextOverflow.ellipsis)),
                  const SizedBox(width: 8),
                  Text('${(tasks[i].progress * 100).toStringAsFixed(0)}%', style: tabular(context.texts.labelLarge?.copyWith(color: c.primary, fontSize: 12))),
                ],
              ),
              const SizedBox(height: 6),
              SoftProgressBar(value: tasks[i].progress, height: 5),
              const SizedBox(height: 5),
              Row(
                children: [
                  Text(tasks[i].statusLabel, style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5)),
                  const Spacer(),
                  Text(
                    '${formatSpeed(tasks[i].speedDownload)} · ${formatBytes(tasks[i].downloaded)} / ${formatBytes(tasks[i].size)}',
                    style: tabular(context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5)),
                  ),
                ],
              ),
            ],
        ],
      ),
    );
  }
}

class _OverviewCard extends StatelessWidget {
  final SystemInfo? info;
  final VoidCallback onOpen;
  const _OverviewCard({required this.info, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SoftCard(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _WidgetCardHeader(title: '系统概览', icon: Icons.dns_rounded, color: const Color(0xFF5B84F7), action: '设置', onAction: onOpen),
          const SizedBox(height: 8),
          InfoRow(label: '型号', value: info?.model.isNotEmpty == true ? info!.model : '—'),
          Divider(height: 1, color: c.border.withValues(alpha: 0.6)),
          InfoRow(label: 'DSM 版本', value: info?.dsmLabel.isNotEmpty == true ? info!.dsmLabel : '—'),
          Divider(height: 1, color: c.border.withValues(alpha: 0.6)),
          InfoRow(label: '运行时间', value: info == null ? '—' : formatUptime(info!.uptime)),
          Divider(height: 1, color: c.border.withValues(alpha: 0.6)),
          InfoRow(label: 'CPU 温度', value: info == null || info!.temperature <= 0 ? 'null' : '${info!.temperature.toStringAsFixed(0)} °C'),
          Divider(height: 1, color: c.border.withValues(alpha: 0.6)),
          InfoRow(label: '内存', value: info == null || info!.ramMb == 0 ? '—' : formatBytes(info!.ramMb * 1024 * 1024)),
        ],
      ),
    );
  }
}

class _NetworkCard extends StatelessWidget {
  final Map<String, dynamic>? network;
  final Utilization? utilization;
  final VoidCallback onOpen;
  const _NetworkCard({required this.network, required this.utilization, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final interfaces = <Map<String, dynamic>>[];
    final raw = network?['interfaces'] ?? network?['ifaces'] ?? network?['adapters'];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) interfaces.add(item.cast<String, dynamic>());
      }
    }
    return SoftCard(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _WidgetCardHeader(title: '网络状态', icon: Icons.lan_rounded, color: const Color(0xFF4FA8FF), action: '设置', onAction: onOpen),
          const SizedBox(height: 12),
          if (interfaces.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text('无法获取网络接口信息', style: context.texts.bodySmall?.copyWith(color: c.textTertiary)),
            )
          else
            for (final item in interfaces.take(2))
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(color: c.surfaceAlt, borderRadius: BorderRadius.circular(11)),
                      child: Icon(Icons.settings_ethernet_rounded, size: 17, color: c.primary),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${item['name'] ?? item['ifname'] ?? '接口'} · ${item['ip'] ?? item['ipv4'] ?? '—'}',
                            style: context.texts.titleSmall?.copyWith(fontSize: 13),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${item['speed'] ?? item['max_speed'] ?? ''}${item['mac'] != null ? ' · ${item['mac']}' : ''}',
                            style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
          const SizedBox(height: 4),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(color: c.surfaceAlt, borderRadius: BorderRadius.circular(13)),
            child: Row(
              children: [
                Icon(Icons.arrow_downward_rounded, size: 13, color: c.textTertiary),
                const SizedBox(width: 3),
                Text(utilization == null ? '—' : formatSpeed(utilization!.netRx), style: tabular(context.texts.labelSmall?.copyWith(color: c.textSecondary, fontSize: 11))),
                const SizedBox(width: 14),
                Icon(Icons.arrow_upward_rounded, size: 13, color: c.textTertiary),
                const SizedBox(width: 3),
                Text(utilization == null ? '—' : formatSpeed(utilization!.netTx), style: tabular(context.texts.labelSmall?.copyWith(color: c.textSecondary, fontSize: 11))),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _DisksCard extends StatelessWidget {
  final StorageSnapshot? storage;
  final VoidCallback onOpen;
  const _DisksCard({required this.storage, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final disks = storage?.disks ?? const <DiskInfo>[];
    return SoftCard(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
      onTap: onOpen,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _WidgetCardHeader(title: '硬盘健康', icon: Icons.storage_rounded, color: const Color(0xFFFFB020), action: '详情', onAction: onOpen),
          const SizedBox(height: 8),
          if (disks.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text('无法获取硬盘信息', style: context.texts.bodySmall?.copyWith(color: c.textTertiary)),
            )
          else
            for (var i = 0; i < disks.length; i++) ...[
              if (i > 0) Divider(height: 1, color: c.border.withValues(alpha: 0.55)),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 7),
                child: Row(
                  children: [
                    Icon(Icons.storage_rounded, size: 16, color: c.textTertiary),
                    const SizedBox(width: 8),
                    Expanded(child: Text(disks[i].id.toUpperCase(), style: context.texts.titleSmall?.copyWith(fontSize: 12.5))),
                    Text(disks[i].temperature > 0 ? '${disks[i].temperature.toStringAsFixed(0)}°C' : 'null',
                        style: context.texts.labelSmall?.copyWith(color: disks[i].temperature > 0 ? c.textSecondary : c.textTertiary, fontSize: 10.5)),
                    const SizedBox(width: 8),
                    Container(width: 6, height: 6, decoration: BoxDecoration(color: disks[i].status == 'normal' ? c.success : c.warning, shape: BoxShape.circle)),
                  ],
                ),
              ),
            ],
        ],
      ),
    );
  }
}

class _RecentFilesCard extends StatelessWidget {
  final List<FileEntry> files;
  final VoidCallback onOpen;
  const _RecentFilesCard({required this.files, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SoftCard(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      onTap: onOpen,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _WidgetCardHeader(title: '最近文件', icon: Icons.history_rounded, color: const Color(0xFF8A6BFF), action: '文件', onAction: onOpen),
          const SizedBox(height: 8),
          if (files.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text('最近没有修改过的文件', style: context.texts.bodySmall?.copyWith(color: c.textTertiary)),
            )
          else
            for (final file in files)
              FileEntryTile(
                entry: file,
                showMore: false,
                onTap: onOpen,
                trailing: Icon(Icons.chevron_right_rounded, size: 16, color: c.textTertiary.withValues(alpha: 0.7)),
              ),
        ],
      ),
    );
  }
}

class _QuickActionsCard extends StatelessWidget {
  final VoidCallback onShutdown;
  final VoidCallback onReboot;
  final VoidCallback onOpenWeb;
  const _QuickActionsCard({required this.onShutdown, required this.onReboot, required this.onOpenWeb});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SoftCard(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _WidgetCardHeader(title: '快捷操作', icon: Icons.bolt_rounded, color: const Color(0xFFFF8F2E)),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: _ActionTile(icon: Icons.open_in_new_rounded, label: '打开 DSM', color: c.primary, onTap: onOpenWeb),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _ActionTile(icon: Icons.restart_alt_rounded, label: '重启', color: const Color(0xFF5B84F7), onTap: onReboot),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _ActionTile(icon: Icons.power_settings_new_rounded, label: '关机', color: c.danger, onTap: onShutdown),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ActionTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;
  const _ActionTile({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // 统一配色开启时图标色跟随主题色。
    final effective = context.read<AppState>().unifyAccent ? c.primary : color;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 13),
        decoration: BoxDecoration(color: effective.withValues(alpha: 0.09), borderRadius: BorderRadius.circular(14)),
        child: Column(
          children: [
            Icon(icon, size: 20, color: effective),
            const SizedBox(height: 6),
            Text(label, style: context.texts.labelSmall?.copyWith(color: effective, fontSize: 11)),
          ],
        ),
      ),
    );
  }
}

class _PhotosCard extends StatelessWidget {
  final List<PhotoItem> photos;
  final bool configured;
  final VoidCallback onOpen;
  const _PhotosCard({required this.photos, required this.configured, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SoftCard(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
      onTap: onOpen,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _WidgetCardHeader(title: '相册', icon: Icons.photo_library_rounded, color: const Color(0xFFFF6E93), action: configured ? '查看全部' : '设置', onAction: onOpen),
          const SizedBox(height: 12),
          if (photos.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                configured ? '相册里还没有照片' : '还没有设置相册来源，点击这里选择目录或接入 Immich',
                style: context.texts.bodySmall?.copyWith(color: c.textTertiary),
              ),
            )
          else
            SizedBox(
              height: 86,
              child: Row(
                children: [
                  for (var i = 0; i < photos.length && i < 4; i++) ...[
                    if (i > 0) const SizedBox(width: 8),
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: photos[i].thumbUrl.isEmpty
                            ? Container(color: c.surfaceAlt, child: Icon(Icons.image_rounded, size: 22, color: c.textTertiary))
                            : Image.network(
                                photos[i].thumbUrl,
                                headers: photos[i].headers,
                                fit: BoxFit.cover,
                                // 预览格高 86 逻辑像素，按 3x 屏取 258，避免按原图解码。
                                cacheWidth: 258,
                                errorBuilder: (_, __, ___) => Container(color: c.surfaceAlt, child: Icon(Icons.broken_image_rounded, size: 20, color: c.textTertiary)),
                              ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _PackagesCard extends StatelessWidget {
  final List<DsmPackage> packages;
  final VoidCallback onOpen;
  const _PackagesCard({required this.packages, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final running = packages.where((p) => p.isRunning).toList();
    return SoftCard(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
      onTap: onOpen,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _WidgetCardHeader(title: '套件状态', icon: Icons.apps_rounded, color: const Color(0xFF6C8BFF), action: '管理', onAction: onOpen),
          const SizedBox(height: 10),
          Row(
            children: [
              Text('${running.length}', style: tabular(context.texts.displayLarge?.copyWith(fontSize: 30))),
              const SizedBox(width: 6),
              Text('/ ${packages.length} 个运行中', style: context.texts.bodySmall?.copyWith(color: c.textTertiary)),
            ],
          ),
          if (running.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final pkg in running.take(5))
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                    decoration: BoxDecoration(color: c.surfaceAlt, borderRadius: BorderRadius.circular(9)),
                    child: Text(pkg.displayName, style: context.texts.labelSmall?.copyWith(fontSize: 10.5, color: c.textSecondary)),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _LogsCard extends StatelessWidget {
  final List<LogEntry> logs;
  final VoidCallback onOpen;
  const _LogsCard({required this.logs, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SoftCard(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
      onTap: onOpen,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _WidgetCardHeader(title: '最新日志', icon: Icons.receipt_long_rounded, color: const Color(0xFF8A96AE), action: '全部', onAction: onOpen),
          const SizedBox(height: 8),
          if (logs.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text('还没有日志记录', style: context.texts.bodySmall?.copyWith(color: c.textTertiary)),
            )
          else
            for (var i = 0; i < logs.length; i++) ...[
              if (i > 0) Divider(height: 1, color: c.border.withValues(alpha: 0.5)),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.circle, size: 6, color: c.textTertiary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(logs[i].what.isEmpty ? '系统事件' : logs[i].what, style: context.texts.bodySmall?.copyWith(color: c.textSecondary, fontSize: 12), maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                    const SizedBox(width: 8),
                    Text(logs[i].time, style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 9.5)),
                  ],
                ),
              ),
            ],
        ],
      ),
    );
  }
}

class _DockerCard extends StatelessWidget {
  final List<DockerContainer> containers;
  final VoidCallback onOpen;
  const _DockerCard({required this.containers, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final running = containers.where((item) => item.isRunning).toList();
    return SoftCard(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
      onTap: onOpen,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _WidgetCardHeader(title: 'Docker 容器', icon: Icons.widgets_rounded, color: const Color(0xFF2496ED), action: '管理', onAction: onOpen),
          const SizedBox(height: 10),
          if (containers.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text('没有读取到容器，或未安装 Container Manager', style: context.texts.bodySmall?.copyWith(color: c.textTertiary)),
            )
          else ...[
            Row(
              children: [
                Text('${running.length}', style: tabular(context.texts.displayLarge?.copyWith(fontSize: 28))),
                const SizedBox(width: 6),
                Text('/ ${containers.length} 个运行中', style: context.texts.bodySmall?.copyWith(color: c.textTertiary)),
              ],
            ),
            if (containers.isNotEmpty) ...[
              const SizedBox(height: 8),
              for (final container in containers.take(3))
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Row(
                    children: [
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: container.isRunning ? c.success : (container.isError ? c.danger : c.textTertiary),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 7),
                      Expanded(child: Text(container.name, style: context.texts.bodySmall?.copyWith(fontSize: 12), maxLines: 1, overflow: TextOverflow.ellipsis)),
                      Text(container.statusLabel, style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10)),
                    ],
                  ),
                ),
            ],
          ],
        ],
      ),
    );
  }
}
/// 添加组件面板：首页自身和编辑态操作条（由 Shell 承载）都会调用。
void showAddWidgetSheet(BuildContext context) {
  final state = context.read<AppState>();
  final available = HomeWidgetType.values.where((t) => !state.homeWidgets.contains(t)).toList();
  showAppSheet(
    context,
    title: '添加首页组件',
    subtitle: available.isEmpty ? '所有组件都已经在首页了' : '点击可先预览，再决定是否添加',
    children: [
      for (final type in available)
        SheetAction(
          icon: _meta(type).icon,
          iconColor: unifiedAccent(context, _meta(type).color),
          label: _meta(type).label,
          subtitle: _meta(type).description,
          onTap: () {
            Navigator.pop(context);
            showWidgetPreviewSheet(context, type);
          },
        ),
      if (available.isEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Text('你已经添加了全部组件。', style: context.texts.bodySmall?.copyWith(color: context.colors.textTertiary)),
        ),
    ],
  );
}

/// 添加前先预览组件外观，确认后才加入首页。
void showWidgetPreviewSheet(BuildContext context, HomeWidgetType type) {
  final meta = _meta(type);
  final c = context.colors;
  showAppSheet(
    context,
    title: '预览 · ${meta.label}',
    subtitle: meta.description,
    children: [
      SoftCard(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SectionHeader(
              title: meta.label,
              icon: meta.icon,
              iconColor: unifiedAccent(context, meta.color),
              iconBg: unifiedAccent(context, meta.color).withValues(alpha: 0.12),
              action: '预览',
            ),
            const SizedBox(height: 16),
            // 结构示意：图标 + 两条骨架条，代表组件内容区。
            Row(
              children: [
                Container(
                  width: 46,
                  height: 46,
                  decoration: BoxDecoration(color: unifiedAccent(context, meta.color).withValues(alpha: 0.12), borderRadius: BorderRadius.circular(14)),
                  child: Icon(meta.icon, size: 22, color: unifiedAccent(context, meta.color)),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(height: 10, width: 120, decoration: BoxDecoration(color: c.textTertiary.withValues(alpha: 0.18), borderRadius: BorderRadius.circular(6))),
                      const SizedBox(height: 8),
                      Container(height: 10, width: 180, decoration: BoxDecoration(color: c.textTertiary.withValues(alpha: 0.10), borderRadius: BorderRadius.circular(6))),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(child: Container(height: 10, decoration: BoxDecoration(color: c.textTertiary.withValues(alpha: 0.10), borderRadius: BorderRadius.circular(6)))),
                const SizedBox(width: 10),
                Expanded(child: Container(height: 10, decoration: BoxDecoration(color: c.textTertiary.withValues(alpha: 0.10), borderRadius: BorderRadius.circular(6)))),
              ],
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      SizedBox(
        height: 48,
        child: FilledButton.icon(
          onPressed: () {
            Navigator.pop(context);
            context.read<AppState>().toggleHomeWidget(type, true);
          },
          icon: const Icon(Icons.add_rounded, size: 19),
          label: const Text('添加到首页'),
        ),
      ),
    ],
  );
}
