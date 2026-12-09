import 'dart:io';

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';import 'package:file_picker/file_picker.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:provider/provider.dart';

import '../dsm/dsm_client.dart';
import '../dsm/models.dart';
import '../audio/mini_bar_layout.dart';
import '../photos/immich_client.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/app_icon_tile.dart';
import '../widgets/feedback.dart';
import '../widgets/server_link_dialog.dart';
import '../widgets/share_sheet.dart';
import '../widgets/shared_link_store.dart';
import '../widgets/surfaces.dart';
import '../widgets/ui_kit.dart';
import 'folder_picker_page.dart';

/// 切换来源时是否需要弹窗确认（当前已有来源且与新来源类型不同）。
bool needsSourceSwitchConfirm(PhotoSource current, PhotoSource next) =>
    current.configured && next.configured && current.type != next.type;

class PhotosPage extends StatefulWidget {
  const PhotosPage({super.key});

  @override
  State<PhotosPage> createState() => _PhotosPageState();
}

class _PhotosPageState extends State<PhotosPage> {
  final ScrollController _scroll = ScrollController();
  final List<PhotoItem> _items = [];
  bool _loading = true;
  bool _loadingMore = false;
  bool _hasMore = true;
  String? _error;
  int _page = 1;
  static const int _pageSize = 80;
  ImmichClient? _immich;
  StreamSubscription<PhotoItem>? _folderSub;
  int _folderGen = 0;
  final Set<String> _seen = {};
  final List<PhotoItem> _pending = [];
  Timer? _flushTimer;
  bool _refreshing = false;
  bool _sortDesc = true;
  static final Map<String, _PhotoCache> _cache = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _restoreCache();
      if (!mounted) return;
      if (_items.isEmpty) {
        await _load(reset: true);
        return;
      }
      // 缓存命中：先展示缓存实现秒开。
      setState(() => _loading = false);
      // 但 Synology Photos / Immich 依赖外部服务或 DSM 套件：套件被停用、
      // 会话变更等都会让缓存里的缩略图 URL 失效（表现为一堆占位图）。
      // 后台做一次轻量探活，失败则清掉该来源缓存并转为错误态，
      // 保证「不可访问」时不会继续展示失效缓存。
      final source = context.read<AppState>().photoSource;
      if (source.type == PhotoSourceType.synologyPhotos || source.type == PhotoSourceType.immich) {
        await _revalidateCachedSource(source);
      }
    });
    _scroll.addListener(_onScroll);
  }

  Future<void> _restoreCache() async {
    final source = context.read<AppState>().photoSource;
    if (!source.configured) return;
    // 在 await 之前取出 service，避免 async gap 后读 context。
    final service = context.read<AppState>().service;
    final key = _cacheKey(source);
    final memory = _cache[key];
    if (memory != null && memory.items.isNotEmpty) {
      // 内存缓存里的 URL 可能带着上一次会话的 sid，必须用当前会话重建，
      // 否则切换到别的 DSM 账号 / 重新登录后这些 URL 会全部失效。
      final refreshed = service == null ? memory.items : memory.items.map(service.refreshPhotoItem).toList();
      _items.addAll(refreshed);
      _seen.addAll(refreshed.map((e) => e.id));
      _hasMore = memory.hasMore;
      _loading = false;
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('photo_index_v2_$key');
      if (raw == null || raw.isEmpty) return;
      final list = jsonDecode(raw) as List;
      final items = list.whereType<Map>().map((e) {
        final item = PhotoItem.fromJson(e.cast<String, dynamic>());
        if (service == null) return item;
        return service.refreshPhotoItem(item);
      }).toList();
      if (items.isEmpty || !mounted) return;
      setState(() {
        _items.addAll(items);
        _seen.addAll(items.map((e) => e.id));
        _loading = false;
        _hasMore = false;
      });
      _cache[key] = _PhotoCache(List.unmodifiable(items), false, DateTime.now());
    } catch (_) {}
  }

  Future<void> _saveCache(PhotoSource source) async {
    final key = _cacheKey(source);
    _cache[key] = _PhotoCache(List.unmodifiable(_items.take(5000).toList()), false, DateTime.now());
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('photo_index_v2_$key', jsonEncode(_items.take(5000).map((e) => e.toJson()).toList()));
    } catch (_) {}
  }

  /// 缓存命中后的后台探活：用 1 条数据的轻量请求确认来源仍可访问。
  /// 失败说明来源已被关闭/失效（如 Synology Photos 套件停用、Immich 不可达），
  /// 此时清除该来源的缓存并清空列表、展示错误，避免继续显示带失效 URL 的占位图。
  Future<void> _revalidateCachedSource(PhotoSource source) async {
    final state = context.read<AppState>();
    try {
      await _fetch(state, source, 0, 1, limit: 1);
    } catch (e) {
      if (!mounted) return;
      // 来源不可访问：清掉内存 + 持久化缓存，防止下次进入又命中失效数据。
      final key = _cacheKey(source);
      _cache.remove(key);
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('photo_index_v2_$key');
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _items.clear();
        _seen.clear();
        _error = e is DsmException ? e.message : '相册来源无法访问';
        _loading = false;
        _loadingMore = false;
        _hasMore = false;
      });
    }
  }

  String _cacheKey(PhotoSource source) => switch (source.type) {
        PhotoSourceType.folder => 'folder:',
        PhotoSourceType.synologyPhotos => 'photos',
        PhotoSourceType.immich => 'immich:',
        PhotoSourceType.none => '',
      };

  @override
  void dispose() {
    _flushTimer?.cancel();
    _folderSub?.cancel();
    _scroll.dispose();
    _immich?.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 480) {
      _loadMore();
    }
  }

  Future<void> _load({bool reset = false, bool background = false}) async {
    if (!reset && (_loadingMore || !_hasMore)) return;
    final previous = List<PhotoItem>.from(_items);
    final state = context.read<AppState>();
    final source = state.photoSource;
    if (source.type == PhotoSourceType.folder) {
      if (background) {
        final cached = _cache[_cacheKey(source)];
        final stale = cached == null || cached.items.length < 20 || DateTime.now().difference(cached.savedAt) > const Duration(minutes: 5);
        if (stale) await _startFolderStream(state, source, keepExisting: true);
        return;
      }
      await _startFolderStream(state, source);
      return;
    }
    if (!source.configured) {
      setState(() {
        _loading = false;
        _items.clear();
        _error = null;
        _hasMore = false;
      });
      return;
    }
    if (!background) {
      setState(() {
        if (reset) {
          _loading = true;
          _page = 1;
          _hasMore = true;
          _items.clear();
        } else {
          _loadingMore = true;
        }
        _error = null;
      });
    }

    try {
      final fetched = await _fetch(state, source, reset ? 0 : _items.length, _page);
      if (!mounted) return;
      setState(() {
        if (background) _items.clear();
        _items.addAll(fetched.where((e) => _items.every((old) => old.id != e.id)));
        _items.sort((a, b) => _sortDesc ? (b.takenAt ?? DateTime(0)).compareTo(a.takenAt ?? DateTime(0)) : (a.takenAt ?? DateTime(0)).compareTo(b.takenAt ?? DateTime(0)));
        _hasMore = fetched.length >= _pageSize;
        _loading = false;
        _loadingMore = false;
        _error = null;
      });
      if (fetched.isNotEmpty) _page++;
      _saveCache(source);
    } on DsmException catch (e) {
      if (!mounted) return;
      if (background) {
        if (mounted) setState(() => _items..clear()..addAll(previous));
        return;
      }
      setState(() {
        _error = e.message;
        _loading = false;
        _loadingMore = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
        _loadingMore = false;
      });
    }
  }

  void _flushPending() {
    if (!mounted || _pending.isEmpty) return;
    final batch = List<PhotoItem>.from(_pending);
    _pending.clear();
    setState(() => _items.addAll(batch));
  }

  Future<void> _startFolderStream(AppState state, PhotoSource source, {bool keepExisting = false}) async {
    final generation = ++_folderGen;
    final service = state.service;
    if (service == null) {
      setState(() {
        _error = '未连接群晖设备';
        _loading = false;
      });
      return;
    }
    if (source.folderPath.isEmpty) {
      setState(() {
        _error = '还没有选择相册目录';
        _loading = false;
      });
      return;
    }
    await _folderSub?.cancel();
    if (!keepExisting) _seen.clear();
    setState(() {
      _loading = !keepExisting;
      _refreshing = keepExisting;
      if (!keepExisting) _items.clear();
      _hasMore = false;
      _loadingMore = false;
      _error = null;
    });
    if (keepExisting) _seen.addAll(_items.map((e) => e.id));
    _folderSub = service.folderPhotoStream(source.folderPath).listen(
      (item) {
        if (!mounted || generation != _folderGen) return;
        if (!_seen.add(item.id)) return;
        _pending.add(item);
        _loading = false;
        _refreshing = false;
        _flushTimer ??= Timer(const Duration(milliseconds: 400), () {
          _flushTimer = null;
          _flushPending();
        });
      },
      onError: (Object e) {
        if (!mounted || generation != _folderGen) return;
        setState(() {
          _error = '';
          _loading = false;
        });
      },
      onDone: () {
        if (!mounted || generation != _folderGen) return;
        _flushPending();
        setState(() {
          _loading = false;
          _refreshing = false;
          _hasMore = false;
          _items.sort((a, b) => _sortDesc ? (b.takenAt ?? DateTime(0)).compareTo(a.takenAt ?? DateTime(0)) : (a.takenAt ?? DateTime(0)).compareTo(b.takenAt ?? DateTime(0)));
        });
        _saveCache(source);
      },
    );
  }

  Future<List<PhotoItem>> _fetch(AppState state, PhotoSource source, int offset, int page, {int? limit}) async {
    final size = limit ?? _pageSize;
    final service = state.service;
    switch (source.type) {
      case PhotoSourceType.none:
        return const [];
      case PhotoSourceType.folder:
        if (service == null) throw const DsmException(-1, '未连接群晖设备');
        if (source.folderPath.isEmpty) throw const DsmException(-1, '还没有选择相册目录');
        return service.folderPhotoPage(source.folderPath, offset: offset, limit: size);
      case PhotoSourceType.synologyPhotos:
        if (service == null) throw const DsmException(-1, '未连接群晖设备');
        return service.synologyPhotoItems(offset: offset, limit: size);
      case PhotoSourceType.immich:
        if (source.immichUrl.isEmpty) throw const DsmException(-1, '请先填写 Immich 地址');
        final client = _immich ??= ImmichClient(url: source.immichUrl, apiKey: source.immichKey, trustSelfSigned: source.trustSelfSigned);
        return client.search(page: page, size: size);
    }
  }

  void _toggleSort() {
    setState(() {
      _sortDesc = !_sortDesc;
      _items.sort((a, b) => _sortDesc ? (b.takenAt ?? DateTime(0)).compareTo(a.takenAt ?? DateTime(0)) : (a.takenAt ?? DateTime(0)).compareTo(b.takenAt ?? DateTime(0)));
    });
    showToast(context, _sortDesc ? '日期：新 → 旧' : '日期：旧 → 新');
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    final state = context.read<AppState>();
    final source = state.photoSource;
    setState(() => _refreshing = true);
    if (source.type == PhotoSourceType.folder) {
      await _startFolderStream(state, source, keepExisting: true);
      return;
    }
    try {
      final fetched = await _fetch(state, source, 0, 1);
      if (!mounted) return;
      setState(() {
        for (final item in fetched) {
          if (_seen.add(item.id)) _items.add(item);
        }
        _items.sort((a, b) => (b.takenAt ?? DateTime(0)).compareTo(a.takenAt ?? DateTime(0)));
      });
      _saveCache(source);
    } catch (_) {} finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _loadMore() async {
    if (_refreshing) return;
    if (_loadingMore || !_hasMore || _loading) return;
    await _load();
  }

  /// 切换相册来源。若当前已有其它来源，弹窗提示无法同时使用两个来源，
  /// 用户确认后自动清除旧来源并设置新来源（无需用户再手动清除一次）。
  Future<bool> _switchSource(PhotoSource next) async {
    final state = context.read<AppState>();
    final current = state.photoSource;
    if (needsSourceSwitchConfirm(current, next) && mounted) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (_) => AlertDialog(
          title: const Text('切换相册来源'),
          content: SizedBox(
            width: double.minPositive,
            child: Text('无法同时使用两个相册来源。确认后将清除当前来源「${current.label}」并切换到新来源。'),
          ),
          actionsAlignment: MainAxisAlignment.center,
          actions: [
            SizedBox(
              width: 110,
              child: OutlinedButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
            ),
            const SizedBox(width: 12),
            SizedBox(
              width: 110,
              child: FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(40), padding: EdgeInsets.zero),
                onPressed: () => Navigator.pop(context, true),
                child: const Text('确认切换'),
              ),
            ),
          ],
        ),
      );
      if (confirmed != true) return false;
    }
    // 切来源前必须彻底停掉旧来源的异步数据：
    // folder 源的扫描是 Stream，若只 dispose Immich 而不取消订阅，
    // 旧流的 data 回调仍会命中 generation == _folderGen，继续往 _items
    // 灌照片，表现为「已显示读取失败但顶部照片数仍持续增长」。
    _folderGen++;
    await _folderSub?.cancel();
    _folderSub = null;
    _flushTimer?.cancel();
    _flushTimer = null;
    _pending.clear();
    _seen.clear();
    _immich?.dispose();
    _immich = null;
    await state.setPhotoSource(next);
    if (mounted) await _load(reset: true);
    return true;
  }

  Future<void> _changeSource() async {
    final state = context.read<AppState>();
    await showAppSheet(
      context,
      title: '相册来源',
      subtitle: '选择照片从哪里读取',
      children: [
        _sourceOption(
          icon: Icons.photo_library_rounded,
          colors: const [Color(0xFFB59BFF), Color(0xFF8A6BFF)],
          title: 'DSM 文件夹',
          subtitle: state.photoSource.type == PhotoSourceType.folder ? '当前：${state.photoSource.folderPath}' : '从共享文件夹读取图片',
          onTap: () async {
            Navigator.pop(context);
            final startPath = state.photoSource.type == PhotoSourceType.folder && state.photoSource.folderPath.isNotEmpty ? state.photoSource.folderPath : '/';
            final path = await Navigator.of(context).push<String>(appRoute(FolderPickerPage(initialPath: startPath, title: '选择相册目录')));
            if (path == null || !mounted) return;
            await _switchSource(PhotoSource(type: PhotoSourceType.folder, folderPath: path));
          },
        ),
        _sourceOption(
          iconAsset: 'assets/icons/synology_photos.png',
          colors: const [Color(0xFFB79BFF), Color(0xFF8A6BFF)],
          title: 'Synology Photos',
          subtitle: state.photoSource.type == PhotoSourceType.synologyPhotos ? '当前使用中' : '读取群晖 Photos 时间线',
          onTap: () async {
            Navigator.pop(context);
            await _switchSource(const PhotoSource(type: PhotoSourceType.synologyPhotos));
          },
        ),
        _sourceOption(
          iconAsset: 'assets/icons/immich.png',
          colors: const [Color(0xFF5BD8A5), Color(0xFF1FB980)],
          title: 'Immich',
          subtitle: state.photoSource.type == PhotoSourceType.immich ? '当前：${state.photoSource.immichUrl}' : '填写地址与 API Key',
          onTap: () async {
            Navigator.pop(context);
            final source = await openImmichLinkDialog(context, state.photoSource);
            if (source == null || !mounted) return;
            await _switchSource(source);
          },
        ),
        if (state.photoSource.configured)
          SheetAction(
            icon: Icons.link_off_rounded,
            label: '清除相册来源',
            danger: true,
            onTap: () async {
              Navigator.pop(context);
              await state.setPhotoSource(const PhotoSource());
              await _load(reset: true);
            },
          ),
      ],
    );
  }

  Widget _sourceOption({
    IconData? icon,
    String? iconAsset,
    required List<Color> colors,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    // 注意：本方法也会在弹窗回调里被调用（非 build 阶段），
    // 因此只能用 read，不能用 watch，否则会抛 "Tried to listen to a value ... outside of the widget tree"。
    final appState = context.read<AppState>();
    final effectiveColors = appState.unifyAccent ? [appState.accentColor, appState.accentColor.withValues(alpha: 0.78)] : colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: SoftCard(
        padding: const EdgeInsets.all(14),
        radius: 18,
        onTap: onTap,
        child: Row(
          children: [
            // 有官方图标用的来源：放大图标 + 透明背景；其余用渐变图标块。
            iconAsset != null
                ? SizedBox(
                    width: 44,
                    height: 44,
                    child: Center(child: Image.asset(iconAsset, width: 38, height: 38, fit: BoxFit.contain)),
                  )
                : Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(colors: effectiveColors),
                      borderRadius: BorderRadius.circular(14),
                      boxShadow: [BoxShadow(color: effectiveColors.last.withValues(alpha: 0.25), blurRadius: 12, offset: const Offset(0, 5))],
                    ),
                    child: Icon(icon ?? Icons.image_rounded, size: 22, color: Colors.white),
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
    final state = context.watch<AppState>();
    final source = state.photoSource;
    final c = context.colors;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: PageScaffold(
        child: Column(
          children: [
            DetailHeader(
              title: '相册',
              subtitle: !source.configured
                  ? '选择照片来源'
                  : _items.isEmpty
                      ? source.label
                      : '${source.label} · ${_items.length} 张照片',
              actions: [
                _refreshing
                      ? const SizedBox(width: 38, height: 38, child: Padding(padding: EdgeInsets.all(9), child: CircularProgressIndicator(strokeWidth: 2.2)))
                      : CircleIconButton(icon: Icons.refresh_rounded, onTap: _refresh, size: 20),
                const SizedBox(width: 6),
                CircleIconButton(icon: Icons.swap_vert_rounded, onTap: _toggleSort, size: 18),
                  const SizedBox(width: 4),
                  CircleIconButton(icon: Icons.tune_rounded, onTap: _changeSource, size: 20),
              ],
            ),
            Expanded(child: !source.configured ? _buildSetup() : _buildGallery(c)),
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
                  gradient: const LinearGradient(colors: [Color(0xFFB79BFF), Color(0xFF8A6BFF)]),
                  borderRadius: BorderRadius.circular(24),
                  boxShadow: [BoxShadow(color: const Color(0xFF8A6BFF).withValues(alpha: 0.3), blurRadius: 22, offset: const Offset(0, 10))],
                ),
                child: const Icon(Icons.photo_library_rounded, size: 36, color: Colors.white),
              ),
              const SizedBox(height: 16),
              Text('设置你的相册', style: context.texts.headlineSmall),
              const SizedBox(height: 6),
              Text(
                '可以读取 DSM 文件夹里的图片，也可以接入 Synology Photos 或 Immich。',
                textAlign: TextAlign.center,
                style: context.texts.bodySmall?.copyWith(color: c.textTertiary, height: 1.6),
              ),
            ],
          ),
        ),
        const SizedBox(height: 24),
        _sourceOption(
          icon: Icons.photo_library_rounded,
          colors: const [Color(0xFFB59BFF), Color(0xFF8A6BFF)],
          title: '选择 DSM 文件夹',
          subtitle: '从共享文件夹读取图片，没有 photo 文件夹也可以选别的',
          onTap: () async {
            final current = context.read<AppState>().photoSource;
            final startPath = current.type == PhotoSourceType.folder && current.folderPath.isNotEmpty ? current.folderPath : '/';
            final path = await Navigator.of(context).push<String>(appRoute(FolderPickerPage(initialPath: startPath, title: '选择相册目录')));
            if (path == null || !mounted) return;
            await _switchSource(PhotoSource(type: PhotoSourceType.folder, folderPath: path));
          },
        ),
        _sourceOption(
          iconAsset: 'assets/icons/synology_photos.png',
          colors: const [Color(0xFFB79BFF), Color(0xFF8A6BFF)],
          title: 'Synology Photos',
          subtitle: '群晖 Photos 的时间线、相册与缩略图',
          onTap: () async {
            await _switchSource(const PhotoSource(type: PhotoSourceType.synologyPhotos));
          },
        ),
        _sourceOption(
          iconAsset: 'assets/icons/immich.png',
          colors: const [Color(0xFF5BD8A5), Color(0xFF1FB980)],
          title: '接入 Immich',
          subtitle: '填写 Immich 地址与 API Key',
          onTap: () async {
            final source = await openImmichLinkDialog(context, context.read<AppState>().photoSource);
            if (source == null || !mounted) return;
            await _switchSource(source);
          },
        ),
        const SizedBox(height: 8),
        Text(
          '提示：如果 DSM 中没有 photo 文件夹，可以在选择目录时点击右上角新建文件夹。',
          style: context.texts.labelSmall?.copyWith(color: c.textTertiary, height: 1.6),
        ),
      ],
    );
  }

  Widget _buildGallery(AppColors c) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2.4));
    }
    if (_error != null) {
      return Center(
        child: EmptyHint(
          icon: Icons.broken_image_rounded,
          title: '相册读取失败',
          subtitle: _error,
          action: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              FilledButton(onPressed: () => _load(reset: true), child: const Text('重试')),
              const SizedBox(width: 10),
              OutlinedButton(onPressed: _changeSource, child: const Text('更换来源')),
            ],
          ),
        ),
      );
    }
    if (_items.isEmpty) {
      return Center(
        child: EmptyHint(
          icon: Icons.photo_library_outlined,
          title: '这里还没有照片',
          subtitle: '换一个目录，或试试 Synology Photos / Immich',
          action: OutlinedButton(onPressed: _changeSource, child: const Text('更换来源')),
        ),
      );
    }

    final sections = <String, List<PhotoItem>>{};
    for (final item in _items) {
      final time = item.takenAt;
      final key = time == null ? '未知时间' : '${time.year}年${time.month}月';
      sections.putIfAbsent(key, () => []).add(item);
    }

    return CustomScrollView(
      controller: _scroll,
      physics: const BouncingScrollPhysics(),
      slivers: [
        for (final entry in sections.entries) ...[
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 10),
              child: Row(
                children: [
                  Text(entry.key, style: context.texts.titleMedium?.copyWith(fontSize: 16)),
                  const SizedBox(width: 8),
                  Text('${entry.value.length} 张', style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5)),
                ],
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            sliver: SliverGrid(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                mainAxisSpacing: 6,
                crossAxisSpacing: 6,
                childAspectRatio: 1,
              ),
              delegate: SliverChildBuilderDelegate(
                (context, index) => _PhotoTile(item: entry.value[index], items: _items),
                childCount: entry.value.length,
              ),
            ),
          ),
        ],
        if (_loadingMore)
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Center(child: CircularProgressIndicator(strokeWidth: 2.2)),
            ),
          ),
        const SliverToBoxAdapter(child: SizedBox(height: 40)),
      ],
    );
  }
}

class _PhotoTile extends StatelessWidget {
  final PhotoItem item;
  final List<PhotoItem> items;
  const _PhotoTile({required this.item, required this.items});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    Widget placeholder() => Center(child: Icon(Icons.image_rounded, size: 28, color: c.textTertiary));
    Widget broken() => Center(child: Icon(Icons.broken_image_rounded, size: 24, color: c.textTertiary));
    Widget original() => Image.network(
          item.originalUrl,
          headers: item.headers,
          fit: BoxFit.cover,
          cacheWidth: 480,
          errorBuilder: (_, __, ___) => broken(),
        );
    Widget image;
    if (item.thumbUrl.isEmpty) {
      image = item.originalUrl.isEmpty ? placeholder() : original();
    } else {
      image = Image.network(
        item.thumbUrl,
        headers: item.headers,
        fit: BoxFit.cover,
        // 网格里每格约 120 逻辑像素；按 3x 屏取 360，避免按原图分辨率解码占用内存。
        cacheWidth: 360,
        loadingBuilder: (context, child, progress) {
          if (progress == null) return child;
          return Center(
            child: SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2, value: progress.expectedTotalBytes != null ? progress.cumulativeBytesLoaded / progress.expectedTotalBytes! : null),
            ),
          );
        },
        errorBuilder: (_, __, ___) => item.originalUrl.isEmpty ? broken() : original(),
      );
    }
    return GestureDetector(
      onTap: () => Navigator.of(context).push(appRoute(PhotoViewerPage(items: items, initialIndex: items.indexOf(item), sourceType: context.read<AppState>().photoSource.type))),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Stack(
          fit: StackFit.expand,
          children: [ColoredBox(color: c.surfaceAlt, child: image)],
        ),
      ),
    );
  }
}
/// 通用图片查看页。相册与文件管理共用，支持左右滑动、分享/生成链接/保存图片。
class PhotoViewerPage extends StatefulWidget {
  final List<PhotoItem> items;
  final int initialIndex;
  /// 来源类型：文件夹来源时「生成链接」走 DSM 共享链接；其它来源走各自 API。
  final PhotoSourceType sourceType;

  const PhotoViewerPage({
    super.key,
    required this.items,
    required this.initialIndex,
    this.sourceType = PhotoSourceType.folder,
  });

  @override
  State<PhotoViewerPage> createState() => _PhotoViewerPageState();
}

class _PhotoViewerPageState extends State<PhotoViewerPage> {
  Map<String, dynamic>? _fileInfo;
  bool _chrome = true;
  String? _busyAction;
  late int _index = widget.initialIndex;
  late final PageController _pageController = PageController(initialPage: widget.initialIndex);
  bool _edgeGuard = false;

  PhotoItem get item => widget.items[_index];

  String get _url => item.originalUrl.isNotEmpty ? item.originalUrl : item.thumbUrl;

  @override
  void initState() {
    super.initState();
    // 全屏查看图片时隐藏音乐悬浮窗。
    MiniBarLayout.instance.pushFullscreen();
    if (item.path.isNotEmpty) _loadInfo();
  }

  @override
  void dispose() {
    MiniBarLayout.instance.popFullscreen();
    _pageController.dispose();
    super.dispose();
  }

  Future<void> _loadInfo() async {
    final service = context.read<AppState>().service;
    if (service == null) return;
    try {
      final info = await service.fileInfo(item.path);
      if (mounted) setState(() => _fileInfo = info);
    } catch (_) {}
  }

  String _fmt(DateTime? value) => value == null ? '未知' : '${value.year}-${value.month.toString().padLeft(2, '0')}-${value.day.toString().padLeft(2, '0')} ${value.hour.toString().padLeft(2, '0')}:${value.minute.toString().padLeft(2, '0')}';

  Future<void> _showDetails() async {
    final c = context.colors;
    final info = _fileInfo;
    final additional = (info?['additional'] as Map?)?.cast<String, dynamic>() ?? const {};
    final time = (additional['time'] as Map?)?.cast<String, dynamic>() ?? const {};
    final mtime = (time['mtime'] as num?)?.toInt();
    final size = (additional['size'] as num?)?.toInt() ?? item.size;
    final date = mtime != null ? DateTime.fromMillisecondsSinceEpoch(mtime * 1000) : (item.takenAt ?? item.createdAt);
    await showAppSheet(
      context,
      title: '图片详情',
      subtitle: item.name,
      children: [
        SoftCard(
          shadow: false,
          color: c.surfaceAlt,
          child: Column(
            children: [
              _detailRow('文件名', item.name),
              _detailRow('大小', size > 0 ? formatBytes(size) : '未知'),
              _detailRow('时间', _fmt(date)),
              _detailRow('路径', item.path.isEmpty ? '相册索引（无本地路径）' : item.path),
            ],
          ),
        ),
      ],
    );
  }

  Widget _detailRow(String label, String value) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: 52, child: Text(label, style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 11))),
          Expanded(child: SelectableText(value, style: context.texts.bodySmall?.copyWith(color: c.textPrimary, fontSize: 12, height: 1.4))),
        ],
      ),
    );
  }

  Future<void> _showLink(String url) async {
    await showAppSheet(
      context,
      title: '分享链接已创建',
      subtitle: item.name,
      children: [
        SoftCard(
          shadow: false,
          color: context.colors.surfaceAlt,
          child: SelectableText(url, style: context.texts.bodySmall?.copyWith(color: context.colors.textPrimary, height: 1.5)),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: url));
                  if (mounted) showToast(context, '链接已复制');
                },
                icon: const Icon(Icons.copy_rounded, size: 18),
                label: const Text('复制链接'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: FilledButton.icon(
                onPressed: () => launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication),
                icon: const Icon(Icons.open_in_new_rounded, size: 18),
                label: const Text('打开链接'),
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// 生成链接：DSM 文件夹走共享链接，Immich 走其分享 API；
  /// Synology Photos 先还原成文件路径再走 DSM 共享链接。
  /// 生成的链接统一记入本地台账，方便在「共享链接」页按来源查看与管理。
  Future<void> _createLink() async {
    if (_busyAction != null) return;
    final state = context.read<AppState>();
    final source = state.photoSource;
    final type = widget.sourceType;
    if (type == PhotoSourceType.folder && item.path.isNotEmpty) {
      final service = state.service;
      if (service == null) return;
      final options = await showShareOptions(context, fileName: item.name);
      if (options == null || !mounted) return;
      final expireDate = options.days <= 0 ? null : DateTime.now().add(Duration(days: options.days));
      setState(() => _busyAction = 'link');
      try {
        final link = await service.createSharingLink(
          item.path,
          password: options.password,
          expireDate: expireDate,
          expireTimes: options.times,
        );
        await SharedLinkStore.upsert(SharedLink(
          id: link.id.isNotEmpty ? link.id : link.url,
          url: link.url,
          expireDate: link.expireDate,
          owner: item.name,
          source: ShareSource.dsmFile,
          title: item.name,
          fileExt: SharedLink.extFrom(item.name),
          createdAt: DateTime.now().millisecondsSinceEpoch,
          filePath: item.path,
        ));
        if (mounted) _showLink(link.url);
      } on DsmException catch (e) {
        if (mounted) showErrorToast(context, e.message);
      } finally {
        if (mounted) setState(() => _busyAction = null);
      }
      return;
    }
    if (type == PhotoSourceType.immich) {
      final options = await showShareOptions(context, fileName: item.name);
      if (options == null || !mounted) return;
      final client = ImmichClient(url: source.immichUrl, apiKey: source.immichKey, trustSelfSigned: source.trustSelfSigned);
      setState(() => _busyAction = 'link');
      try {
        // Immich 支持密码、有效期与自定义 slug：自动生成易读短链接。
        final expiresAt = options.days <= 0
            ? null
            : DateTime.now().add(Duration(days: options.days)).toUtc().toIso8601String();
        final slug = ImmichClient.buildSlug(item.name, item.takenAt ?? item.createdAt);
        final link = await client.createShareLink(
          item.id,
          slug: slug,
          password: options.password,
          expiresAt: expiresAt,
          description: item.name,
        );
        await SharedLinkStore.upsert(SharedLink(
          id: link.id.isNotEmpty ? link.id : link.url,
          url: link.url,
          expireDate: link.expiresAt,
          owner: item.name,
          source: ShareSource.immich,
          title: item.name,
          immichUrl: source.immichUrl,
          immichKey: source.immichKey,
          trustSelfSigned: source.trustSelfSigned,
          fileExt: SharedLink.extFrom(item.name),
          createdAt: DateTime.now().millisecondsSinceEpoch,
          immichAssetId: item.id,
        ));
        if (mounted) _showLink(link.url);
      } catch (e) {
        if (mounted) showToast(context, '生成链接失败：$e', icon: Icons.error_outline_rounded);
      } finally {
        client.dispose();
        if (mounted) setState(() => _busyAction = null);
      }
      return;
    }
    // Synology Photos 没有单张图片的公开分享接口：
    // 先把它还原成真实的文件路径，再走文件管理里那套共享链接逻辑。
    // 查找需要在 NAS 目录树里按文件名遍历，可能耗时 1 分钟以上，
    // 因此先弹出说明并让用户确认，取消则不启动任何操作。
    if (type == PhotoSourceType.synologyPhotos) {
      final service = state.service;
      if (service == null) return;
      final confirmed = await showConfirm(
        context,
        title: '生成分享链接',
        message: 'Synology Photos 需先在 NAS 文件目录中查找这张照片，再生成分享链接。首次查找可能需要 1 分钟以上，请耐心等待；查找期间请勿关闭此页面。',
        confirmText: '开始生成',
      );
      if (!confirmed || !mounted) return;
      setState(() => _busyAction = 'link');
      String? path;
      try {
        path = await service.resolvePhotoPath(item.name);
      } on DsmException catch (e) {
        if (mounted) showErrorToast(context, e.message);
      } finally {
        if (mounted && path == null) setState(() => _busyAction = null);
      }
      if (!mounted) return;
      if (path == null) {
        showToast(context, '未能在 /home/Photos 或 /photo 中找到这张照片，无法生成链接', icon: Icons.info_outline_rounded);
        return;
      }
      final options = await showShareOptions(context, fileName: item.name);
      if (options == null || !mounted) {
        if (mounted) setState(() => _busyAction = null);
        return;
      }
      final expireDate = options.days <= 0 ? null : DateTime.now().add(Duration(days: options.days));
      try {
        final link = await service.createSharingLink(
          path,
          password: options.password,
          expireDate: expireDate,
          expireTimes: options.times,
        );
        await SharedLinkStore.upsert(SharedLink(
          id: link.id.isNotEmpty ? link.id : link.url,
          url: link.url,
          expireDate: link.expireDate,
          owner: item.name,
          source: ShareSource.synologyPhotos,
          title: item.name,
          fileExt: SharedLink.extFrom(item.name),
          createdAt: DateTime.now().millisecondsSinceEpoch,
          filePath: path,
        ));
        if (mounted) _showLink(link.url);
      } on DsmException catch (e) {
        if (mounted) showErrorToast(context, e.message);
      } finally {
        if (mounted) setState(() => _busyAction = null);
      }
      return;
    }
  }

  /// 系统分享：下载图片后交给安卓分享面板（微信/QQ 等）。
  Future<void> _share() async {
    if (_url.isEmpty) {
      showToast(context, '没有可分享的图片地址', icon: Icons.info_outline_rounded);
      return;
    }
    setState(() => _busyAction = 'share');
    try {
      final response = await http.get(Uri.parse(_url), headers: item.headers).timeout(const Duration(seconds: 40));
      if (response.statusCode != 200) {
        throw DsmException(-1, '下载图片失败（HTTP ${response.statusCode}）');
      }
      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/${item.name.isEmpty ? 'photo.jpg' : item.name}');
      await file.writeAsBytes(response.bodyBytes);
      if (!mounted) return;
      await SharePlus.instance.share(ShareParams(files: [XFile(file.path)], text: item.name));
    } catch (e) {
      if (mounted) showToast(context, '分享失败：$e', icon: Icons.error_outline_rounded);
    } finally {
      if (mounted) setState(() => _busyAction = null);
    }
  }

  Future<void> _saveImage() async {
    if (_url.isEmpty) return;
    setState(() => _busyAction = 'save');
    try {
      final response = await http.get(Uri.parse(_url), headers: item.headers).timeout(const Duration(seconds: 40));
      if (response.statusCode != 200) throw DsmException(-1, '下载图片失败（HTTP ${response.statusCode}）');
      final bytes = response.bodyBytes;
      final uri = await FilePicker.saveFile(
        dialogTitle: '保存图片',
        fileName: item.name.isEmpty ? 'photo.jpg' : item.name,
        bytes: bytes,
      );
      if (uri == null) return;
      if (mounted) showToast(context, '图片已保存');
    } catch (e) {
      if (mounted) showToast(context, '保存失败：', icon: Icons.error_outline_rounded);
    } finally {
      if (mounted) setState(() => _busyAction = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final date = item.takenAt ?? item.createdAt;
    final c = context.colors;
    return Scaffold(
      backgroundColor: c.surfaceAlt,
      body: Column(
        children: [
          if (_chrome)
            Container(
              color: c.surface,
              child: SafeArea(
                bottom: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
                  child: Row(
                    children: [
                      _circleAction(Icons.arrow_back_ios_new_rounded, () => Navigator.of(context).maybePop()),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Text(
                              date == null ? '图片' : '${date.month}月${date.day}日',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: c.textPrimary, fontSize: 17, fontWeight: FontWeight.w600),
                            ),
                            if (date != null)
                              Text(
                                '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}',
                                textAlign: TextAlign.center,
                                style: TextStyle(color: c.textTertiary, fontSize: 12),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      _circleAction(Icons.more_vert_rounded, _showDetails),
                    ],
                  ),
                ),
              ),
            ),
          Expanded(
            child: Listener(
              onPointerDown: (event) {
                final width = MediaQuery.sizeOf(context).width;
                setState(() => _edgeGuard = event.position.dx < 28 || event.position.dx > width - 28);
              },
              child: PageView.builder(
              controller: _pageController,
              physics: _edgeGuard ? const NeverScrollableScrollPhysics() : const PageScrollPhysics(),
              itemCount: widget.items.length,
              onPageChanged: (index) {
                setState(() {
                  _index = index;
                  _fileInfo = null;
                });
                if (widget.items[index].path.isNotEmpty) _loadInfo();
              },
              itemBuilder: (context, index) {
                final photo = widget.items[index];
                final service = context.read<AppState>().service;
                var url = photo.originalUrl.isNotEmpty ? photo.originalUrl : photo.thumbUrl;
                if (photo.path.isNotEmpty && service != null) {
                  final large = service.thumbnailUri(photo.path, size: 'large');
                  if (large != null) url = large.toString();
                }
                final cacheWidth = 1400;
                return GestureDetector(
                  onTap: () => setState(() => _chrome = !_chrome),
                  child: url.isEmpty
                      ? Center(child: Icon(Icons.image_not_supported_rounded, size: 48, color: c.textTertiary))
                      : Center(
                          child: Image.network(
                            url,
                            headers: photo.headers,
                            fit: BoxFit.contain,
                            cacheWidth: cacheWidth,
                            loadingBuilder: (context, child, progress) {
                              if (progress == null) return child;
                              return Center(child: CircularProgressIndicator(strokeWidth: 2.2, color: c.textTertiary));
                            },
                            errorBuilder: (_, __, ___) => photo.thumbUrl.isNotEmpty && photo.thumbUrl != url
                                ? Image.network(photo.thumbUrl, headers: photo.headers, fit: BoxFit.contain)
                                : Icon(Icons.broken_image_rounded, size: 48, color: c.textTertiary),
                          ),
                        ),
                );
              },
              ),
            ),
          ),
          if (_chrome)
            Container(
              color: c.surface,
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 10, 20, 10),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      _bottomAction(Icons.share_rounded, '分享', _share, busy: _busyAction == 'share'),
                      _bottomAction(Icons.link_rounded, '生成链接', _createLink, busy: _busyAction == 'link'),
                      _bottomAction(Icons.download_rounded, '保存图片', _saveImage, busy: _busyAction == 'save'),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
  Widget _circleAction(IconData icon, VoidCallback onTap) {
    final c = context.colors;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(color: c.surfaceAlt, borderRadius: BorderRadius.circular(13)),
        child: Icon(icon, size: 18, color: c.textPrimary),
      ),
    );
  }

  Widget _bottomAction(IconData icon, String label, VoidCallback onTap, {bool busy = false}) {
    final c = context.colors;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          busy
              ? SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: c.primary))
              : Icon(icon, color: c.textPrimary, size: 23),
          const SizedBox(height: 5),
          Text(label, style: TextStyle(color: c.textPrimary, fontSize: 11)),
        ],
      ),
    );
  }
}
class _PhotoCache {
  final List<PhotoItem> items;
  final bool hasMore;
  final DateTime savedAt;
  const _PhotoCache(this.items, this.hasMore, this.savedAt);
}
/// 打开统一的「接入服务器」弹窗，返回可直接使用的 Immich 相册来源。
/// UI 复用 [ServerLinkDialog]：这里只负责 Immich 的连接校验与数据组装。
Future<PhotoSource?> openImmichLinkDialog(BuildContext context, PhotoSource current) async {
  final result = await showDialog<ServerLinkResult>(
    context: context,
    builder: (_) => ServerLinkDialog(
      title: '连接 Immich',
      urlHint: 'http://192.168.1.10:2283',
      keyHint: 'Immich API Key',
      helpText: 'API Key 需要资产读取权限（asset.read / asset.view）。',
      emptyUrlMessage: '请填写 Immich 地址',
      successMessage: 'Immich 连接成功',
      initialUrl: current.immichUrl,
      initialKey: current.immichKey,
      initialTrust: current.trustSelfSigned,
      onTest: (url, key, trust, {String extra = ''}) async {
        final client = ImmichClient(url: url, apiKey: key, trustSelfSigned: trust);
        try {
          await client.testConnection();
          return null;
        } on DsmException catch (e) {
          return e.message;
        } catch (e) {
          return '$e';
        } finally {
          client.dispose();
        }
      },
    ),
  );
  if (result == null) return null;
  return current.copyWith(
    type: PhotoSourceType.immich,
    immichUrl: result.url,
    immichKey: result.key,
    trustSelfSigned: result.trustSelfSigned,
  );
}
