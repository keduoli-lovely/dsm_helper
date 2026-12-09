import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../dsm/dsm_client.dart';
import '../dsm/models.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/feedback.dart';
import '../widgets/nav_bar.dart';
import '../widgets/surfaces.dart';
import '../widgets/ui_kit.dart';

class AppsPage extends StatefulWidget {
  final bool active;
  const AppsPage({super.key, this.active = true});

  @override
  State<AppsPage> createState() => _AppsPageState();
}

class _AppsPageState extends State<AppsPage> {
  List<DsmPackage> _packages = [];
  final Set<String> _busy = {};
  bool _loading = true;
  String? _error;
  int _filter = 0;
  String _query = '';
  final _search = TextEditingController();
  bool _requested = false;
  bool _library = false;
  List<CatalogPackage> _catalog = [];
  List<PackageVolume> _volumes = [];
  int _libraryFilter = 0;
  bool _refreshing = false;
  bool _catalogLoading = false;
  String? _catalogError;

  /// DSM 侧已配置的第三方套件来源（只读展示，不参与本地增删）。
  List<PackageSource> _remoteSources = [];
  bool _remoteSourcesLoading = false;

  /// DSM 侧来源正在删除中（避免重复点击）。
  bool _remoteSourcesBusy = false;

  /// 删除 DSM 侧已配置的第三方来源，删完重新读取列表。
  Future<void> _deleteRemoteSource(PackageSource source) async {
    // 在 await 之前取出 service，避免跨异步使用 BuildContext。
    final service = context.read<AppState>().service;
    if (service == null) return;
    final ok = await showConfirm(
      context,
      title: '删除套件来源「${source.name}」？',
      message: '将从 DSM 的套件中心移除该来源（${source.url}）。已安装的套件不受影响。',
      confirmText: '删除',
      danger: true,
    );
    if (ok != true || !mounted) return;
    setState(() => _remoteSourcesBusy = true);
    try {
      await service.deleteConfiguredPackageSource(source);
      if (!mounted) return;
      showToast(context, '已删除「${source.name}」');
      await _loadRemoteSources();
    } on DsmException catch (e) {
      if (!mounted) return;
      showErrorToast(context, e.message);
    } catch (e) {
      if (!mounted) return;
      showErrorToast(context, '删除失败：$e');
    } finally {
      if (mounted) setState(() => _remoteSourcesBusy = false);
    }
  }

  /// 读取 DSM 已配置的第三方来源；失败时保持为空，不影响本地来源。
  Future<void> _loadRemoteSources() async {
    final service = context.read<AppState>().service;
    if (service == null || _remoteSourcesLoading) return;
    setState(() => _remoteSourcesLoading = true);
    try {
      final list = await service.configuredPackageSources();
      if (!mounted) return;
      setState(() => _remoteSources = list);
    } catch (_) {
      // 接口不可用时静默忽略，仅展示本地来源。
    } finally {
      if (mounted) setState(() => _remoteSourcesLoading = false);
    }
  }

  @override
  void initState() {
    super.initState();
    _catalog = context.read<AppState>().catalogCache;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _load();
      _loadCatalog();
    });
  }

  @override
  void didUpdateWidget(covariant AppsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) _load(silent: true);
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load({bool silent = false}) async {
    final service = context.read<AppState>().service;
    if (service == null) return;
    if (!silent || !_requested) setState(() => _loading = true);
    _requested = true;
    try {
      final packages = await service.packages();
      if (!mounted) return;
      setState(() {
        _packages = packages;
        _loading = false;
        _error = null;
      });
    } on DsmException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _loadCatalog() async {
    final state = context.read<AppState>();
    final service = state.service;
    if (service == null) return;
    if (_catalog.isEmpty) {
      setState(() => _catalogLoading = true);
    }
    setState(() => _catalogError = null);

    List<CatalogPackage>? loaded;
    String? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        loaded = await service.catalogPackages(includeCommunity: state.catalogIncludeCommunity);
        break;
      } on DsmException catch (e) {
        lastError = e.message;
      } catch (e) {
        lastError = '$e';
      }
      await Future.delayed(const Duration(milliseconds: 450));
    }
    if (!mounted) return;
    if (loaded != null && loaded.isNotEmpty) {
      await state.saveCatalogCache(loaded);
      if (!mounted) return;
      setState(() {
        _catalog = loaded!;
        _catalogLoading = false;
        _catalogError = null;
      });
    } else {
      final cached = state.catalogCache;
      setState(() {
        if (cached.isNotEmpty) _catalog = cached;
        _catalogLoading = false;
        _catalogError = cached.isEmpty ? _friendlyCatalogError(lastError) : null;
      });
    }
    // 存储空间单独加载，失败不影响套件库显示。
    try {
      final volumes = await service.packageVolumes();
      if (mounted) setState(() => _volumes = volumes);
    } catch (_) {}
  }

  String _friendlyCatalogError(String? message) {
    if (message == null || message.isEmpty) return '无法读取套件库，请稍后重试';
    if (message.toLowerCase().contains('network') || message.contains('无法连接')) {
      return '网络不可达，请检查 Wi-Fi / 穿透后重试';
    }
    return message;
  }
  /// 套件来源管理：展示、新增、编辑、删除自定义套件源。
  void _showSourceSettings() {
    // 打开时同步一次 DSM 侧已配置的第三方来源（如 imnks / synocommunity）。
    unawaited(_loadRemoteSources());
    // 注意：这里是点击回调（非 build 阶段），必须用 read / Consumer，
    // 直接用 context.watch 会抛 “Tried to listen ... outside of the widget tree”。
    showAppSheet(
      context,
      title: '套件来源',
      subtitle: '管理自定义套件源（DSM 内置源始终启用）',
      children: [
        Consumer<AppState>(
          builder: (ctx, state, _) {
            final c = ctx.colors;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text('加载社区套件源', style: ctx.texts.titleSmall),
                  subtitle: Text('合并第三方套件目录中的社区套件',
                      style: ctx.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5)),
                  value: state.catalogIncludeCommunity,
                  onChanged: (v) async {
                    await ctx.read<AppState>().setCatalogCommunity(v);
                    if (!mounted) return;
                    await _loadCatalog();
                  },
                ),
                const SizedBox(height: 12),
                // DSM 侧已配置的第三方来源（只读，来自 DSM 套件中心设置）。
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text('DSM 已配置的来源', style: ctx.texts.titleSmall),
                    if (_remoteSourcesLoading)
                      const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                  ],
                ),
                const SizedBox(height: 6),
                if (_remoteSources.isEmpty && !_remoteSourcesLoading)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(_remoteSourcesLoading ? '' : '未读取到 DSM 侧配置的第三方来源',
                        textAlign: TextAlign.center,
                        style: ctx.texts.labelSmall?.copyWith(color: c.textTertiary)),
                  )
                else
                  for (final source in _remoteSources)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: SoftCard(
                        shadow: false,
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        child: Row(
                          children: [
                            Icon(Icons.cloud_queue_rounded, size: 18, color: c.primary),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(source.name, style: ctx.texts.bodyMedium?.copyWith(fontSize: 13), maxLines: 1, overflow: TextOverflow.ellipsis),
                                  Text(source.url, style: ctx.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5), maxLines: 1, overflow: TextOverflow.ellipsis),
                                ],
                              ),
                            ),
                            Text(source.enabled ? '已启用' : '已停用',
                                style: ctx.texts.labelSmall?.copyWith(color: source.enabled ? c.primary : c.textTertiary, fontSize: 10.5)),
                            const SizedBox(width: 4),
                            IconButton(
                              icon: const Icon(Icons.delete_outline_rounded, size: 18),
                              color: c.danger,
                              tooltip: '从 DSM 删除该来源',
                              onPressed: _remoteSourcesBusy
                                  ? null
                                  : () => _deleteRemoteSource(source),
                            ),
                          ],
                        ),
                      ),
                    ),
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text('自定义套件源', style: ctx.texts.titleSmall),
                    TextButton.icon(
                      onPressed: () => _editSource(null),
                      icon: const Icon(Icons.add_rounded, size: 17),
                      label: const Text('新增'),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                if (state.packageSources.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Text('还没有自定义套件源',
                        textAlign: TextAlign.center,
                        style: ctx.texts.labelSmall?.copyWith(color: c.textTertiary)),
                  )
                else
                  for (final source in state.packageSources)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: SoftCard(
                        shadow: false,
                        onTap: () => _editSource(source),
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        child: Row(
                          children: [
                            Icon(Icons.link_rounded, size: 18, color: c.primary),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(source.name, style: ctx.texts.titleSmall),
                                  Text(source.url,
                                      style: ctx.texts.labelSmall?.copyWith(color: c.textTertiary),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis),
                                ],
                              ),
                            ),
                            Switch(
                              value: source.enabled,
                              onChanged: (v) => ctx.read<AppState>().updatePackageSource(
                                PackageSource(id: source.id, name: source.name, url: source.url, enabled: v),
                              ),
                            ),
                            IconButton(
                              icon: const Icon(Icons.delete_outline_rounded, size: 18),
                              onPressed: () => ctx.read<AppState>().removePackageSource(source.id),
                              color: c.danger,
                            ),
                          ],
                        ),
                      ),
                    ),
              ],
            );
          },
        ),
      ],
    );
  }

  Future<void> _editSource(PackageSource? source) async {
    final nameCtrl = TextEditingController(text: source?.name ?? '');
    final urlCtrl = TextEditingController(text: source?.url ?? '');
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(source == null ? '新增套件源' : '编辑套件源', style: ctx.texts.titleMedium),
        content: SizedBox(
          width: 280,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(controller: nameCtrl, decoration: const InputDecoration(hintText: '名称')),
              const SizedBox(height: 10),
              TextField(controller: urlCtrl, decoration: const InputDecoration(hintText: '源地址，如 https://…/packages')),
              const SizedBox(height: 16),
              // 按钮放进内容区并等宽，避免对话框 actions 因主题最小尺寸而大小不一。
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(44)),
                      onPressed: () => Navigator.pop(ctx, false),
                      child: const Text('取消'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(44)),
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('保存'),
                    ),
                  ),
                ],
              ),
              if (source != null) ...[
                const SizedBox(height: 6),
                TextButton(
                  onPressed: () {
                    ctx.read<AppState>().removePackageSource(source.id);
                    Navigator.pop(ctx, false);
                  },
                  style: TextButton.styleFrom(foregroundColor: ctx.colors.danger),
                  child: const Text('删除该来源'),
                ),
              ],
            ],
          ),
        ),
        contentPadding: const EdgeInsets.fromLTRB(22, 18, 22, 18),
      ),
    );
    if (result != true) return;
    if (!mounted) return;
    final name = nameCtrl.text.trim();
    final url = urlCtrl.text.trim();
    if (name.isEmpty || url.isEmpty) return;
    final state = context.read<AppState>();
    final item = PackageSource(
      id: source?.id ?? 'src-${DateTime.now().millisecondsSinceEpoch}',
      name: name,
      url: url,
      enabled: source?.enabled ?? true,
    );
    if (source == null) {
      await state.addPackageSource(item);
    } else {
      await state.updatePackageSource(item);
    }
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      await _load(silent: true);
      if (mounted) await _loadCatalog();
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  bool _matches(DsmPackage pkg) {
    if (_filter == 1 && !pkg.isRunning) return false;
    if (_filter == 2 && pkg.isRunning) return false;
    if (_query.isNotEmpty) {
      final q = _query.toLowerCase();
      if (!pkg.displayName.toLowerCase().contains(q) && !pkg.id.toLowerCase().contains(q)) return false;
    }
    return true;
  }

  List<DsmPackage> get _visible => _packages.where(_matches).toList();

  List<DsmPackage> get _apps => _visible.where((p) => !p.isSystemService).toList()
    ..sort((a, b) => (b.isRunning ? 1 : 0).compareTo(a.isRunning ? 1 : 0));

  List<DsmPackage> get _system => _visible.where((p) => p.isSystemService && !p.isDocker).toList();

  Future<void> _toggle(DsmPackage pkg, bool running) async {
    if (_busy.contains(pkg.id)) return;
    setState(() => _busy.add(pkg.id));
    try {
      await context.read<AppState>().service!.packageControl(pkg.id, running);
      if (!mounted) return;
      showToast(context, running ? '${pkg.displayName} 已启动' : '${pkg.displayName} 已停止');
      await _load(silent: true);
    } on DsmException catch (e) {
      if (mounted) showErrorToast(context, e.message);
    } finally {
      if (mounted) setState(() => _busy.remove(pkg.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final state = context.watch<AppState>();
    final running = _packages.where((p) => p.isRunning).length;
    final visible = _visible;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: PageScaffold(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
              child: Column(
                children: [
                  Entrance(
                    index: 0,
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            _packages.isEmpty ? '管理已安装的套件' : '$running 个运行中 · 共 ${_packages.length} 个',
                            style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 11.5),
                          ),
                        ),
                        IconButton(
                          onPressed: _showSourceSettings,
                          icon: Icon(Icons.tune_rounded, color: c.textSecondary, size: 21),
                          tooltip: '套件来源',
                        ),
                        _refreshing
                            ? const SizedBox(width: 42, height: 42, child: Padding(padding: EdgeInsets.all(11), child: CircularProgressIndicator(strokeWidth: 2.2)))
                            : IconButton(
                                onPressed: _refresh,
                                icon: Icon(Icons.refresh_rounded, color: c.textSecondary, size: 21),
                              ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  Entrance(
                    index: 1,
                    child: SearchPill(controller: _search, hint: '搜索套件', onChanged: (v) => setState(() => _query = v.trim())),
                  ),
                  const SizedBox(height: 12),
                  Entrance(
                    index: 2,
                    child: Row(
                      children: [
                        _FilterPill(label: '已安装', selected: !_library, onTap: () => setState(() => _library = false)),
                        const SizedBox(width: 8),
                        _FilterPill(
                          label: '套件库',
                          selected: _library,
                          onTap: () {
                            setState(() => _library = true);
                            if (_catalog.isEmpty || _catalogError != null) _loadCatalog();
                          },
                        ),
                        const Spacer(),
                        if (_library)
                          Flexible(
                            child: Text(
                              '${_catalog.length} 个${_updateCount > 0 ? ' · $_updateCount 可更新' : ''}',
                              style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (!_library)
                    Row(
                      children: [
                        _FilterPill(label: '全部', selected: _filter == 0, onTap: () => setState(() => _filter = 0)),
                        const SizedBox(width: 8),
                        _FilterPill(label: '运行中', selected: _filter == 1, onTap: () => setState(() => _filter = 1)),
                        const SizedBox(width: 8),
                        _FilterPill(label: '已停止', selected: _filter == 2, onTap: () => setState(() => _filter = 2)),
                      ],
                    )
                  else
                    Align(
                      alignment: Alignment.centerLeft,
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            _FilterPill(label: '全部', selected: _libraryFilter == 0, onTap: () => setState(() => _libraryFilter = 0)),
                            const SizedBox(width: 8),
                            _FilterPill(label: '官方', selected: _libraryFilter == 1, onTap: () => setState(() => _libraryFilter = 1)),
                            const SizedBox(width: 8),
                            _FilterPill(label: '社区', selected: _libraryFilter == 2, onTap: () => setState(() => _libraryFilter = 2)),
                            const SizedBox(width: 8),
                            _FilterPill(label: '可更新', selected: _libraryFilter == 3, onTap: () => setState(() => _libraryFilter = 3)),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Expanded(
              child: RefreshIndicator(
                onRefresh: _load,
                color: c.primary,
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(parent: BouncingScrollPhysics()),
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 132),
                  children: [
                    if (_library) ...[
                      if (_catalogLoading)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 60),
                          child: Center(child: CircularProgressIndicator(strokeWidth: 2.4)),
                        )
                      else if (_catalogError != null)
                        EmptyHint(
                          icon: Icons.cloud_off_rounded,
                          title: '无法读取套件库',
                          subtitle: _catalogError,
                          action: FilledButton(onPressed: _loadCatalog, style: FilledButton.styleFrom(minimumSize: const Size(120, 42)), child: const Text('重试')),
                        )
                      else if (_catalog.isEmpty)
                        const EmptyHint(icon: Icons.storefront_rounded, title: '套件库为空', subtitle: '当前账号可能没有套件中心权限')
                      else
                        ..._catalogWidgets(state),
                    ] else if (_loading)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 60),
                        child: Center(child: CircularProgressIndicator(strokeWidth: 2.4)),
                      )
                    else if (_error != null)
                      EmptyHint(
                        icon: Icons.cloud_off_rounded,
                        title: '无法读取套件列表',
                        subtitle: _error,
                        action: FilledButton(onPressed: _load, style: FilledButton.styleFrom(minimumSize: const Size(120, 42)), child: const Text('重试')),
                      )
                    else if (visible.isEmpty)
                      const EmptyHint(icon: Icons.apps_rounded, title: '没有匹配的套件')
                    else ...[
                      if (_apps.isNotEmpty) ..._section('套件', Icons.apps_rounded, _apps, state),
                      if (_system.isNotEmpty) ..._section('系统服务', Icons.shield_rounded, _system, state),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
  bool _versionGreater(String latest, String installed) {
    List<int> parse(String value) => RegExp(r'\d+').allMatches(value).map((m) => int.tryParse(m.group(0)!) ?? 0).toList();
    final a = parse(latest);
    final b = parse(installed);
    for (var i = 0; i < a.length || i < b.length; i++) {
      final left = i < a.length ? a[i] : 0;
      final right = i < b.length ? b[i] : 0;
      if (left != right) return left > right;
    }
    return false;
  }

  bool _canUpdateItem(CatalogPackage item) {
    DsmPackage? pkg;
    for (final candidate in _packages) {
      if (candidate.id.toLowerCase() == item.id.toLowerCase()) {
        pkg = candidate;
        break;
      }
    }
    return pkg != null && item.version.isNotEmpty && _versionGreater(item.version, pkg.version);
  }

  int get _updateCount => _catalog.where(_canUpdateItem).length;

  List<Widget> _catalogWidgets(AppState state) {
    final installed = {for (final p in _packages) p.id.toLowerCase(): p};
    final items = _catalog.where((item) {
      final query = _query.trim().toLowerCase();
      if (query.isNotEmpty && !item.name.toLowerCase().contains(query) && !item.id.toLowerCase().contains(query)) return false;
      final official = item.source == 'syno';
      if (_libraryFilter == 1 && !official) return false;
      if (_libraryFilter == 2 && official) return false;
      if (_libraryFilter == 3 && !_canUpdateItem(item)) return false;
      return true;
    }).toList();
    bool canUpdate(CatalogPackage item) => _canUpdateItem(item);

    items.sort((a, b) {
      final au = canUpdate(a) ? 0 : (installed.containsKey(a.id.toLowerCase()) ? 2 : 1);
      final bu = canUpdate(b) ? 0 : (installed.containsKey(b.id.toLowerCase()) ? 2 : 1);
      if (au != bu) return au.compareTo(bu);
      return a.name.compareTo(b.name);
    });

    return [
      for (final item in items)
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _catalogCard(item, installed[item.id.toLowerCase()], canUpdate(item), state),
        ),
      const SizedBox(height: 6),
    ];
  }

  Widget _catalogCard(CatalogPackage item, DsmPackage? installed, bool canUpdate, AppState state) {
    final c = context.colors;
    final style = _styleFor(DsmPackage(id: item.id, name: item.name, version: item.version, status: ''));
    final label = canUpdate ? '更新' : (installed != null ? '已安装' : '安装');
    return SoftCard(
      padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
      radius: 18,
      onTap: () => _showCatalogDetail(item, installed, canUpdate, state),
      child: Row(
        children: [
          _PackageIcon(
            urls: [if (item.iconUrl.isNotEmpty) item.iconUrl, ...(state.service?.packageIconUrls(item.id) ?? const [])],
            headers: state.imageHeaders,
            size: 46,
            radius: 14,
            fallbackIcon: style.icon,
            colors: style.colors,
            localPrefix: state.server?.baseUrl,
            label: item.name,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(item.name, style: context.texts.titleSmall?.copyWith(fontSize: 14), maxLines: 1, overflow: TextOverflow.ellipsis),
                const SizedBox(height: 2),
                Text(item.description.isEmpty ? item.id : item.description, style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5), maxLines: 1, overflow: TextOverflow.ellipsis),
                const SizedBox(height: 3),
                Row(
                  children: [
                    _SourceBadge(official: item.source == 'syno'),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        installed == null ? 'v${item.version}' : '已安装 ${installed.version}${canUpdate ? ' → ${item.version}' : ''}',
                        style: context.texts.labelSmall?.copyWith(color: canUpdate ? c.primary : c.textTertiary, fontSize: 10.5),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (label == '已安装')
            Text('已安装', style: context.texts.labelSmall?.copyWith(color: c.success, fontSize: 11))
          else
            FilledButton(
              onPressed: () => _install(item, canUpdate),
              style: FilledButton.styleFrom(minimumSize: const Size(64, 34), padding: const EdgeInsets.symmetric(horizontal: 14)),
              child: Text(label),
            ),
        ],
      ),
    );
  }

  void _showCatalogDetail(CatalogPackage item, DsmPackage? installed, bool canUpdate, AppState state) {
    final style = _styleFor(DsmPackage(id: item.id, name: item.name, version: item.version, status: ''));
    showAppSheet(
      context,
      title: item.name,
      subtitle: installed == null ? '版本 ${item.version}' : '已安装 ${installed.version}${canUpdate ? ' · 可更新到 ${item.version}' : ''}',
      children: [
        Row(
          children: [
            _PackageIcon(
              urls: [if (item.iconUrl.isNotEmpty) item.iconUrl, ...(state.service?.packageIconUrls(item.id) ?? const [])],
              headers: state.imageHeaders,
              size: 58,
              radius: 18,
              fallbackIcon: style.icon,
              colors: style.colors,
              localPrefix: state.server?.baseUrl,
              label: item.name,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Text(item.description.isEmpty ? '暂无描述' : item.description, style: context.texts.bodySmall?.copyWith(color: context.colors.textTertiary, height: 1.5)),
            ),
          ],
        ),
        const SizedBox(height: 14),
        if (canUpdate)
          FilledButton(
            onPressed: () {
              Navigator.pop(context);
              _install(item, true);
            },
            child: Text('更新到 ${item.version}'),
          )
        else if (installed == null)
          FilledButton(
            onPressed: () {
              Navigator.pop(context);
              _install(item, false);
            },
            child: const Text('安装套件'),
          )
        else
          FilledButton.icon(
            onPressed: () {
              Navigator.pop(context);
              _uninstall(installed);
            },
            style: FilledButton.styleFrom(backgroundColor: context.colors.danger),
            icon: const Icon(Icons.delete_outline_rounded, size: 18),
            label: const Text('卸载套件'),
          ),
      ],
    );
  }

  Future<PackageVolume?> _pickVolume() async {
    if (_volumes.isEmpty) return null;
    if (_volumes.length == 1) return _volumes.first;
    return showDialog<PackageVolume>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('安装到哪个存储空间'),
        children: [
          for (final volume in _volumes)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, volume),
              child: Text('${volume.name}${volume.freeBytes > 0 ? ' · 可用 ${formatBytes(volume.freeBytes)}' : ''}'),
            ),
        ],
      ),
    );
  }

  Future<void> _install(CatalogPackage item, bool update) async {
    final service = context.read<AppState>().service;
    if (service == null) return;
    if (_volumes.isEmpty) {
      try {
        _volumes = await service.packageVolumes();
      } on DsmException catch (e) {
        if (mounted) showErrorToast(context, e.message);
        return;
      }
    }
    final volume = await _pickVolume();
    if (volume == null) {
      if (mounted) showToast(context, '没有可用的存储空间', icon: Icons.info_outline_rounded);
      return;
    }
    if (!mounted) return;
    final ok = await showConfirm(
      context,
      title: update ? '更新 ${item.name}？' : '安装 ${item.name}？',
      message: '安装位置：${volume.name}。安装期间请保持设备在线。',
      confirmText: update ? '更新' : '安装',
    );
    if (!ok || !mounted) return;

    var progress = 0.0;
    var status = '准备安装…';
    StateSetter? setDialog;
    var dialogOpen = true;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          setDialog = setDialogState;
          return AlertDialog(
            title: Text(update ? '正在更新' : '正在安装'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LinearProgressIndicator(value: progress > 0 ? (progress / 100).clamp(0, 1) : null),
                const SizedBox(height: 12),
                Text(status, style: context.texts.bodySmall?.copyWith(color: context.colors.textTertiary)),
              ],
            ),
          );
        },
      ),
    );
    try {
      final taskId = await service.installPackage(item.id, volume.path, beta: item.beta);
      while (true) {
        await Future.delayed(const Duration(seconds: 2));
        final data = await service.packageInstallStatus(taskId);
        final value = data['progress'];
        progress = value is num ? value.toDouble() : double.tryParse('${value ?? ''}') ?? progress;
        status = '${data['status'] ?? ''}'.isEmpty ? '安装中…' : '${data['status']}';
        if (!mounted) return;
        setDialog?.call(() {});
        if (data['finished'] == true) break;
      }
      if (!mounted) return;
      if (dialogOpen) {
        Navigator.of(context, rootNavigator: true).pop();
        dialogOpen = false;
      }
      showToast(context, update ? '${item.name} 已更新' : '${item.name} 已安装');
      await _load(silent: true);
      await _loadCatalog();
    } on DsmException catch (e) {
      if (!mounted) return;
      if (dialogOpen) {
        Navigator.of(context, rootNavigator: true).pop();
        dialogOpen = false;
      }
      showToast(context, e.message, icon: Icons.error_outline_rounded);
    }
  }
  Future<void> _uninstall(DsmPackage pkg) async {
    final service = context.read<AppState>().service;
    if (service == null) return;
    final ok = await showConfirm(
      context,
      title: '卸载 ${pkg.displayName}？',
      message: '套件数据可能一并删除，请确认已在 DSM 中备份。',
      confirmText: '卸载',
      danger: true,
    );
    if (!ok || !mounted) return;
    try {
      await service.uninstallPackage(pkg.id);
      if (!mounted) return;
      showToast(context, '${pkg.displayName} 已卸载');
      await _load(silent: true);
      if (_library) await _loadCatalog();
    } on DsmException catch (e) {
      if (mounted) showErrorToast(context, e.message);
    }
  }
  Map<String, String> get _catalogIconById => {for (final item in _catalog) if (item.iconUrl.isNotEmpty) item.id.toLowerCase(): item.iconUrl};

  List<Widget> _section(String title, IconData icon, List<DsmPackage> packages, AppState state) {
    final c = context.colors;
    final catalogIcons = _catalogIconById;
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(2, 6, 2, 10),
        child: Row(
          children: [
            Icon(icon, size: 16, color: c.textSecondary),
            const SizedBox(width: 6),
            Text(title, style: context.texts.titleSmall?.copyWith(fontSize: 14, color: c.textSecondary)),
            const Spacer(),
            Text('${packages.length}', style: context.texts.labelSmall?.copyWith(color: c.textTertiary)),
          ],
        ),
      ),
      for (final pkg in packages)
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _PackageCard(
            package: pkg,
            iconUrls: [if (catalogIcons[pkg.id.toLowerCase()] != null) catalogIcons[pkg.id.toLowerCase()]!, ...(state.service?.packageIconUrls(pkg.id) ?? const [])],
            headers: state.imageHeaders,
            localPrefix: state.server?.baseUrl,
            busy: _busy.contains(pkg.id),
            onToggle: (v) => _toggle(pkg, v),
            onTap: () => _showDetail(pkg, state),
          ),
        ),
      const SizedBox(height: 6),
    ];
  }

  void _showDetail(DsmPackage pkg, AppState state) {
    final style = _styleFor(pkg);
    showAppSheet(
      context,
      title: pkg.displayName,
      subtitle: pkg.version.isEmpty ? null : '版本 ${pkg.version}',
      children: [
        Row(
          children: [
            _PackageIcon(
              urls: [if (_catalogIconById[pkg.id.toLowerCase()] != null) _catalogIconById[pkg.id.toLowerCase()]!, ...(state.service?.packageIconUrls(pkg.id) ?? const [])],
              headers: state.imageHeaders,
              size: 58,
              radius: 18,
              fallbackIcon: style.icon,
              colors: style.colors,
              localPrefix: state.server?.baseUrl,
              label: pkg.displayName,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    pkg.isSystemService ? '系统服务' : (pkg.isRunning ? '正在运行' : '已停止'),
                    style: context.texts.titleSmall?.copyWith(
                      color: pkg.isSystemService ? context.colors.textSecondary : (pkg.isRunning ? context.colors.success : context.colors.textSecondary),
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(pkg.id, style: context.texts.labelSmall?.copyWith(color: context.colors.textTertiary)),
                  if (pkg.description.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(pkg.description, style: context.texts.bodySmall?.copyWith(color: context.colors.textTertiary), maxLines: 3, overflow: TextOverflow.ellipsis),
                  ],
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        if (pkg.canStart)
          FilledButton.icon(
            onPressed: _busy.contains(pkg.id)
                ? null
                : () {
                    Navigator.pop(context);
                    _toggle(pkg, !pkg.isRunning);
                  },
            icon: Icon(pkg.isRunning ? Icons.stop_rounded : Icons.play_arrow_rounded, size: 20),
            label: Text(pkg.isRunning ? '停止套件' : '启动套件'),
          )
        else
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(color: context.colors.surfaceAlt, borderRadius: BorderRadius.circular(14)),
            child: Row(
              children: [
                Icon(Icons.lock_outline_rounded, size: 18, color: context.colors.textTertiary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '系统服务由 DSM 管理，不能在这里停止',
                    style: context.texts.bodySmall?.copyWith(color: context.colors.textSecondary),
                  ),
                ),
              ],
            ),
          ),
        if (!pkg.isSystemService) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: () {
              Navigator.pop(context);
              _uninstall(pkg);
            },
            style: OutlinedButton.styleFrom(foregroundColor: context.colors.danger),
            icon: const Icon(Icons.delete_outline_rounded, size: 18),
            label: const Text('卸载套件'),
          ),
        ],      ],
    );
  }
}

class _FilterPill extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _FilterPill({required this.label, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? c.primary : c.surface,
          borderRadius: BorderRadius.circular(12),
          boxShadow: selected ? [BoxShadow(color: c.primary.withValues(alpha: 0.25), blurRadius: 12, offset: const Offset(0, 5))] : c.cardShadow,
        ),
        child: Text(
          label,
          style: context.texts.labelMedium?.copyWith(fontSize: 12, color: selected ? Colors.white : c.textSecondary),
        ),
      ),
    );
  }
}

class _PackageCard extends StatelessWidget {
  final DsmPackage package;
  final List<String> iconUrls;
  final Map<String, String> headers;
  final String? localPrefix;
  final bool busy;
  final ValueChanged<bool> onToggle;
  final VoidCallback onTap;
  const _PackageCard({
    required this.package,
    required this.iconUrls,
    required this.headers,
    required this.busy,
    required this.onToggle,
    required this.onTap,
    this.localPrefix,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final style = _styleFor(package);
    final statusColor = package.statusKnown ? (package.isRunning ? c.success : c.textTertiary) : c.textTertiary;
    return SoftCard(
      padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
      radius: 22,
      onTap: onTap,
      child: Row(
        children: [
          _PackageIcon(
            urls: iconUrls,
            headers: headers,
            size: 48,
            radius: 15,
            fallbackIcon: style.icon,
            colors: style.colors,
            localPrefix: localPrefix,
            label: package.displayName,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(package.displayName, style: context.texts.titleSmall?.copyWith(fontSize: 14.5), maxLines: 1, overflow: TextOverflow.ellipsis),
                const SizedBox(height: 3),
                Row(
                  children: [
                    Container(width: 6, height: 6, decoration: BoxDecoration(shape: BoxShape.circle, color: statusColor)),
                    const SizedBox(width: 5),
                    Text(
                      package.isSystemService ? '系统服务 · ${package.isRunning ? '运行中' : '已停止'}' : (package.isRunning ? '运行中' : '已停止'),
                      style: context.texts.labelSmall?.copyWith(color: package.isSystemService ? c.textTertiary : statusColor, fontSize: 11),
                    ),
                    if (package.version.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Text('v${package.version.split('-').first}', style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5)),
                    ],
                  ],
                ),
              ],
            ),
          ),
          if (busy)
            const SizedBox(width: 28, height: 28, child: Padding(padding: EdgeInsets.all(5), child: CircularProgressIndicator(strokeWidth: 2))),
          if (!busy && package.canStart)
            Switch(value: package.isRunning, onChanged: onToggle),
          if (!busy && !package.canStart)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Icon(Icons.lock_outline_rounded, size: 18, color: c.textTertiary),
            ),
        ],
      ),
    );
  }
}

class _PackageIcon extends StatefulWidget {
  final List<String> urls;
  final Map<String, String> headers;
  final double size;
  final double radius;
  final IconData fallbackIcon;
  final List<Color> colors;
  final String? localPrefix;
  final String? label;
  const _PackageIcon({
    required this.urls,
    required this.headers,
    required this.size,
    required this.radius,
    required this.fallbackIcon,
    required this.colors,
    this.localPrefix,
    this.label,
  });

  @override
  State<_PackageIcon> createState() => _PackageIconState();
}

class _PackageIconState extends State<_PackageIcon> {
  int _index = 0;
  /// 全部候选地址都失败后的重试次数。
  /// 首屏进入时会话 Cookie 可能尚未就绪，首轮请求会全部 401；
  /// 不重试的话图标会一直停在占位图，直到滚动产生新组件才正常。
  int _retries = 0;
  static const _maxRetries = 3;
  Timer? _retryTimer;

  /// 重试计数：拼进 URL 查询参数，用于绕开 Image.network 对失败结果的缓存。
  int _retrySeed = 0;

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _PackageIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 候选地址变化（如会话就绪后补上地址）时从头再试。
    if (oldWidget.urls.join('|') != widget.urls.join('|')) {
      _retryTimer?.cancel();
      _index = 0;
      _retries = 0;
      _retrySeed = 0;
    }
  }

  void _scheduleRetry() {
    if (_retries >= _maxRetries) return;
    _retries++;
    _retryTimer?.cancel();
    _retryTimer = Timer(Duration(milliseconds: 400 * _retries), () {
      if (mounted) {
        // 重试必须换掉 URL：Image.network 对同一地址会复用缓存里的失败结果，
        // 不加扰动参数的话重试形同虚设（表现为「图标要等很久或一直出不来」）。
        setState(() {
          _index = 0;
          _retrySeed++;
        });
      }
    });
  }

  Widget _fallback() {
    final label = (widget.label ?? '').trim();
    return Container(
      width: widget.size,
      height: widget.size,
      decoration: BoxDecoration(
        gradient: LinearGradient(colors: widget.colors),
        borderRadius: BorderRadius.circular(widget.radius),
        boxShadow: [BoxShadow(color: widget.colors.last.withValues(alpha: 0.28), blurRadius: 13, offset: const Offset(0, 6))],
      ),
      child: label.isEmpty
          ? Icon(widget.fallbackIcon, color: Colors.white, size: widget.size * 0.48)
          : Center(
              child: Text(
                label.substring(0, 1).toUpperCase(),
                style: TextStyle(color: Colors.white, fontSize: widget.size * 0.4, fontWeight: FontWeight.w600, height: 1),
              ),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.urls.isEmpty) return _fallback();
    final index = _index.clamp(0, widget.urls.length - 1);
    final rawUrl = widget.urls[index];
    final isLocal = widget.localPrefix != null && widget.localPrefix!.isNotEmpty && rawUrl.startsWith(widget.localPrefix!);
    // 重试时附加扰动参数，避免命中 Image.network 对失败结果的缓存。
    final url = _retrySeed == 0 ? rawUrl : _withRetrySeed(rawUrl);
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.radius),
      child: Image.network(
        url,
        width: widget.size,
        height: widget.size,
        fit: BoxFit.cover,
        // 按显示尺寸（逻辑像素）解码，避免图标原图远大于显示尺寸时浪费内存。
        cacheWidth: (widget.size * MediaQuery.devicePixelRatioOf(context)).round().clamp(1, 1024),
        headers: isLocal ? widget.headers : const {},
        errorBuilder: (_, __, ___) {
          if (index < widget.urls.length - 1) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) setState(() => _index = index + 1);
            });
          } else {
            // 最后一个候选也失败：延迟后从头重试，覆盖首屏会话未就绪的情况。
            _scheduleRetry();
          }
          return _fallback();
        },
        loadingBuilder: (context, child, progress) {
          if (progress == null) return child;
          return _fallback();
        },
      ),
    );
  }

  /// 给地址附加重试扰动参数（保持原有查询串）。
  String _withRetrySeed(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri == null) return raw;
    return uri.replace(queryParameters: {
      ...uri.queryParameters,
      '_r': '$_retrySeed',
    }).toString();
  }
}

class _PackageStyle {
  final IconData icon;
  final List<Color> colors;
  const _PackageStyle(this.icon, this.colors);
}

_PackageStyle _styleFor(DsmPackage pkg) {
  final id = pkg.id.toLowerCase();
  if (id.contains('photo')) return const _PackageStyle(Icons.photo_library_rounded, [Color(0xFFB79BFF), Color(0xFF8A6BFF)]);
  if (id.contains('download')) return const _PackageStyle(Icons.download_rounded, [Color(0xFF4BE0A8), Color(0xFF16C08E)]);
  if (id.contains('docker') || id.contains('container')) return const _PackageStyle(Icons.widgets_rounded, [Color(0xFF4FA8FF), Color(0xFF2E7BFF)]);
  if (id.contains('drive')) return const _PackageStyle(Icons.cloud_rounded, [Color(0xFF66C4FF), Color(0xFF3090FF)]);
  if (id.contains('plex')) return const _PackageStyle(Icons.play_circle_fill_rounded, [Color(0xFFE5A100), Color(0xFFC98A00)]);
  if (id.contains('virtual') || id.contains('vmm')) return const _PackageStyle(Icons.desktop_windows_rounded, [Color(0xFF9AA6BD), Color(0xFF6E7A91)]);
  if (id.contains('maria') || id.contains('mysql')) return const _PackageStyle(Icons.storage_rounded, [Color(0xFF5BD8A5), Color(0xFF1FB980)]);
  if (id.contains('web')) return const _PackageStyle(Icons.public_rounded, [Color(0xFF6FA9FF), Color(0xFF3D78F0)]);
  if (id.contains('log')) return const _PackageStyle(Icons.receipt_long_rounded, [Color(0xFFFFD36E), Color(0xFFFFB020)]);
  if (id.contains('note')) return const _PackageStyle(Icons.sticky_note_2_rounded, [Color(0xFFFFB86B), Color(0xFFFF8F2E)]);
  if (id.contains('backup')) return const _PackageStyle(Icons.backup_rounded, [Color(0xFF8FD3FF), Color(0xFF4AA8F0)]);
  if (id.contains('security') || id.contains('antivirus')) return const _PackageStyle(Icons.security_rounded, [Color(0xFF6FE0C8), Color(0xFF23B99C)]);
  if (id.contains('chat') || id.contains('message')) return const _PackageStyle(Icons.forum_rounded, [Color(0xFFFF9FB6), Color(0xFFFF6E93)]);
  if (pkg.isSystemService) return const _PackageStyle(Icons.shield_rounded, [Color(0xFFA7B4CC), Color(0xFF7B88A1)]);
  return const _PackageStyle(Icons.extension_rounded, [Color(0xFFA7B4CC), Color(0xFF7B88A1)]);
}

class _SourceBadge extends StatelessWidget {
  final bool official;
  const _SourceBadge({required this.official});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final color = official ? c.primary : const Color(0xFF9A6BFF);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(color: color.withValues(alpha: 0.10), borderRadius: BorderRadius.circular(6)),
      child: Text(
        official ? '官方' : '社区',
        style: context.texts.labelSmall?.copyWith(color: color, fontSize: 9, fontWeight: FontWeight.w600, height: 1.2),
      ),
    );
  }
}