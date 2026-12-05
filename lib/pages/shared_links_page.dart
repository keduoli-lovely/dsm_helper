import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../dsm/dsm_client.dart';
import '../dsm/models.dart';
import '../photos/immich_client.dart';
import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/app_icon_tile.dart';
import '../widgets/feedback.dart';
import '../widgets/share_sheet.dart';
import '../widgets/shared_link_store.dart';
import '../widgets/surfaces.dart';
import '../widgets/ui_kit.dart';

class SharedLinksPage extends StatefulWidget {
  const SharedLinksPage({super.key});

  @override
  State<SharedLinksPage> createState() => _SharedLinksPageState();
}

/// 创建时间筛选。
enum _TimeFilter { all, today, week, month }

class _SharedLinksPageState extends State<SharedLinksPage> {
  List<SharedLink> _links = [];
  bool _loading = true;
  String? _error;

  /// 链接可达性检测：url -> 是否可达。未检测的不在 map 中（按可达处理）。
  final Map<String, bool> _reachable = {};
  /// 已检测过 assetId 的 url 集合，避免重复请求。
  final Set<String> _assetChecked = {};

  // 筛选条件：null 表示不筛选。
  ShareSource? _sourceFilter;
  String? _extFilter;
  _TimeFilter _timeFilter = _TimeFilter.all;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final service = context.read<AppState>().service;
    if (service == null) return;
    setState(() => _loading = true);
    List<SharedLink> localLinks;
    List<SharedLink> dsmLinks = const [];
    String? loadError;
    try {
      dsmLinks = await service.sharingLinks();
    } on DsmException catch (e) {
      // DSM 链接读取失败时仍展示本地台账，不让 Immich 链接一起消失。
      loadError = e.message;
    }
    localLinks = await SharedLinkStore.load();

    final merged = <SharedLink>[];
    final seenUrls = <String>{};
    // 本地台账优先（带来源标签），先加入。
    for (final link in localLinks) {
      if (seenUrls.add(link.url)) merged.add(link);
    }
    for (final link in dsmLinks) {
      if (seenUrls.add(link.url)) merged.add(link);
    }
    if (!mounted) return;
    setState(() {
      _links = merged;
      _loading = false;
      _error = loadError;
    });
    // 后台慢慢检测：不阻塞列表展示。
    _startBackgroundCheck(merged);
  }

  /// 后台串行检测每条链接是否可达；Immich 链接同时用公开分享 key 补全 assetId（缩略图所需）。
  /// 不依赖当前登录的 API key / 相册源，因此源切换后旧链接仍能被正确判断。
  void _startBackgroundCheck(List<SharedLink> links) {
    for (final link in links) {
      unawaited(_checkOne(link));
    }
  }

  Future<void> _checkOne(SharedLink link) async {
    // 可达性：统一探测分享 URL（HEAD 请求）。Immich 的 /share/{key} 即使有密码也返回 200。
    final reachable = await _probeUrl(link.url, link);

    // Immich 链接额外用公开分享 key 补全 assetId（缩略图所需），失败不影响可达性判断。
    String? assetId;
    if (link.source == ShareSource.immich && link.immichAssetId.isEmpty && !_assetChecked.contains(link.url)) {
      final info = await ImmichClient.fetchPublicShare(
        link.url,
        trustSelfSigned: link.trustSelfSigned,
      );
      assetId = info?.assetId;
    }

    if (!mounted) return;
    setState(() {
      _reachable[link.url] = reachable;
    });

    // 补全 assetId 并回写台账（只补一次）。
    if (assetId != null && assetId.isNotEmpty && link.immichAssetId.isEmpty && !_assetChecked.contains(link.url)) {
      _assetChecked.add(link.url);
      final idx = _links.indexWhere((l) => l.url == link.url);
      if (idx >= 0) {
        final enriched = _links[idx].copyWith(immichAssetId: assetId);
        _links[idx] = enriched;
        await SharedLinkStore.upsert(enriched);
        if (mounted) setState(() {});
      }
    }
  }

  /// 用 HEAD 探测链接是否可达。200/3xx/401/403 视为可达（密码保护仍有 401/403）。
  Future<bool> _probeUrl(String url, SharedLink link) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    final http.Client client = (uri.scheme == 'https' && link.trustSelfSigned)
        ? IOClient(DsmClient.trustAllHttpClient())
        : http.Client();
    try {
      final response = await client.head(uri).timeout(const Duration(seconds: 8));
      final code = response.statusCode;
      return (code >= 200 && code < 400) || code == 401 || code == 403;
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
  }

  /// 当前数据里出现过的后缀（用于筛选下拉），按出现次数降序。
  List<String> get _availableExts {
    final counts = <String, int>{};
    for (final link in _links) {
      final ext = link.fileExt;
      if (ext.isNotEmpty) counts[ext] = (counts[ext] ?? 0) + 1;
    }
    final exts = counts.keys.toList()
      ..sort((a, b) => counts[b]!.compareTo(counts[a]!));
    return exts;
  }

  bool _matches(SharedLink link) {
    if (_sourceFilter != null && link.source != _sourceFilter) return false;
    if (_extFilter != null && link.fileExt != _extFilter) return false;
    if (_timeFilter != _TimeFilter.all) {
      if (link.createdAt <= 0) return false;
      final created = DateTime.fromMillisecondsSinceEpoch(link.createdAt);
      final now = DateTime.now();
      final diff = now.difference(created);
      switch (_timeFilter) {
        case _TimeFilter.today:
          if (created.year != now.year || created.month != now.month || created.day != now.day) return false;
        case _TimeFilter.week:
          if (diff.inDays > 7) return false;
        case _TimeFilter.month:
          if (diff.inDays > 30) return false;
        case _TimeFilter.all:
          break;
      }
    }
    return true;
  }

  List<SharedLink> get _filtered => _links.where(_matches).toList();

  bool get _hasFilter => _sourceFilter != null || _extFilter != null || _timeFilter != _TimeFilter.all;

  void _resetFilter() => setState(() {
        _sourceFilter = null;
        _extFilter = null;
        _timeFilter = _TimeFilter.all;
      });

  Future<void> _copy(SharedLink link) async {
    await Clipboard.setData(ClipboardData(text: link.url));
    if (mounted) showToast(context, '链接已复制');
  }

  Future<void> _edit(SharedLink link) async {
    final service = context.read<AppState>().service;
    // Immich 分享链接的编辑（密码/有效期）目前需在 Immich 端操作，
    // 这里给出说明，避免调用 DSM 接口导致报错。
    if (link.source == ShareSource.immich) {
      await showConfirm(
        context,
        title: '编辑 Immich 分享链接',
        message: 'Immich 链接的密码与有效期请在创建时设置；本页可复制、打开或删除该链接。若需更换设置，请删除后重新生成。',
        confirmText: '知道了',
      );
      return;
    }
    final options = await showShareOptions(context, fileName: link.owner.isEmpty ? link.url : link.owner);
    if (options == null) return;
    try {
      final expireDate = options.days <= 0 ? null : DateTime.now().add(Duration(days: options.days));
      await service!.editSharingLink(
            link.id,
            password: options.password,
            expireDate: expireDate,
            expireTimes: options.times,
          );
      // 同步更新本地台账的有效期（若在台账中）。
      await SharedLinkStore.upsert(link.copyWith(expireDate: expireDate?.toIso8601String() ?? ''));
      if (mounted) showToast(context, '已更新共享链接');
      await _load();
    } on DsmException catch (e) {
      if (mounted) showErrorToast(context, e.message);
    }
  }

  Future<void> _delete(SharedLink link) async {
    final service = context.read<AppState>().service;
    final ok = await showConfirm(context, title: '删除这条共享链接？', message: '已分享出去的链接将立即失效。', confirmText: '删除', danger: true);
    if (!ok) return;
    try {
      if (link.source == ShareSource.immich) {
        final client = ImmichClient(url: link.immichUrl, apiKey: link.immichKey, trustSelfSigned: link.trustSelfSigned);
        try {
          await client.deleteSharedLink(link.id);
        } finally {
          client.dispose();
        }
        await SharedLinkStore.remove(link.id);
      } else {
        await service!.deleteSharingLinks([link.id]);
        // 本地台账若有同一条记录，一并移除。
        await SharedLinkStore.remove(link.id);
      }
      if (mounted) showToast(context, '已删除共享链接');
      await _load();
    } on DsmException catch (e) {
      if (mounted) showErrorToast(context, e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final filtered = _filtered;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: PageScaffold(
        child: Column(
          children: [
            DetailHeader(
              title: '共享链接',
              subtitle: _links.isEmpty ? '管理所有服务分享出去的链接' : '共 ${filtered.length}${_hasFilter ? ' / ${_links.length}' : ''} 条链接',
              actions: [CircleIconButton(icon: Icons.refresh_rounded, onTap: _load, size: 20)],
            ),
            // 筛选栏
            _buildFilterBar(c),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator(strokeWidth: 2.4))
                  : _error != null
                      ? Center(child: EmptyHint(icon: Icons.cloud_off_rounded, title: '无法读取共享链接', subtitle: _error, action: FilledButton(onPressed: _load, child: const Text('重试'))))
                      : filtered.isEmpty
                          ? Center(child: EmptyHint(icon: Icons.filter_alt_off_rounded, title: _hasFilter ? '没有符合条件的链接' : '还没有共享链接', subtitle: _hasFilter ? '试试调整筛选条件' : '在文件详情中点击「创建共享链接」即可生成', action: _hasFilter ? TextButton(onPressed: _resetFilter, child: const Text('清除筛选')) : null))
                          : RefreshIndicator(
                              onRefresh: _load,
                              color: c.primary,
                              child: ListView.separated(
                                physics: const AlwaysScrollableScrollPhysics(parent: BouncingScrollPhysics()),
                                padding: const EdgeInsets.fromLTRB(20, 8, 20, 40),
                                itemCount: filtered.length,
                                separatorBuilder: (_, __) => const SizedBox(height: 10),
                                itemBuilder: (context, index) => _buildCard(filtered[index], c),
                              ),
                            ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFilterBar(AppColors c) {
    final exts = _availableExts;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 2, 20, 8),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            // 来源筛选
            _FilterDropdown<ShareSource?>(
              label: '来源',
              value: _sourceFilter,
              items: const [
                DropdownMenuItem(value: null, child: Text('全部来源')),
                DropdownMenuItem(value: ShareSource.dsmFile, child: Text('DSM 文件')),
                DropdownMenuItem(value: ShareSource.synologyPhotos, child: Text('Synology Photos')),
                DropdownMenuItem(value: ShareSource.immich, child: Text('Immich')),
              ],
              onChanged: (v) => setState(() => _sourceFilter = v),
            ),
            const SizedBox(width: 8),
            // 后缀筛选
            _FilterDropdown<String?>(
              label: '后缀',
              value: _extFilter,
              items: [
                const DropdownMenuItem(value: null, child: Text('全部后缀')),
                for (final ext in exts) DropdownMenuItem(value: ext, child: Text('.$ext')),
              ],
              onChanged: (v) => setState(() => _extFilter = v),
            ),
            const SizedBox(width: 8),
            // 时间筛选
            _FilterDropdown<_TimeFilter>(
              label: '时间',
              value: _timeFilter,
              items: const [
                DropdownMenuItem(value: _TimeFilter.all, child: Text('全部时间')),
                DropdownMenuItem(value: _TimeFilter.today, child: Text('今天')),
                DropdownMenuItem(value: _TimeFilter.week, child: Text('近 7 天')),
                DropdownMenuItem(value: _TimeFilter.month, child: Text('近 30 天')),
              ],
              onChanged: (v) => setState(() => _timeFilter = v ?? _TimeFilter.all),
            ),
            if (_hasFilter) ...[
              const SizedBox(width: 8),
              GestureDetector(
                onTap: _resetFilter,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  decoration: BoxDecoration(color: c.danger.withValues(alpha: 0.10), borderRadius: BorderRadius.circular(9)),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.close_rounded, size: 14, color: c.danger),
                      const SizedBox(width: 4),
                      Text('清除', style: context.texts.labelSmall?.copyWith(color: c.danger, fontSize: 11)),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildCard(SharedLink link, AppColors c) {
    // 后台检测判定为不可达：名称加删除线、变灰，仅保留删除按钮可用。
    final unreachable = _reachable[link.url] == false;
    final titleStyle = context.texts.bodyMedium?.copyWith(
          color: unreachable ? c.textTertiary : c.textPrimary,
          fontSize: 13,
          decoration: unreachable ? TextDecoration.lineThrough : TextDecoration.none,
        );
    return SoftCard(
      padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
      radius: 20,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _Thumb(link: link, c: c),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      link.title.isNotEmpty ? link.title : (link.owner.isNotEmpty ? link.owner : '分享链接'),
                      style: titleStyle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: (unreachable ? c.textTertiary : _sourceColor(link.source, c)).withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            unreachable ? '已失效' : link.source.label,
                            style: context.texts.labelSmall?.copyWith(
                              color: unreachable ? c.textTertiary : _sourceColor(link.source, c),
                              fontSize: 9.5,
                            ),
                          ),
                        ),
                        if (link.fileExt.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(color: c.surfaceAlt, borderRadius: BorderRadius.circular(5)),
                            child: Text('.${link.fileExt}', style: context.texts.labelSmall?.copyWith(color: c.textSecondary, fontSize: 9.5)),
                          ),
                        ],
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            link.url,
                            style: context.texts.bodySmall?.copyWith(color: c.textSecondary, fontSize: 11),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (link.expireDate.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text('有效期：${link.expireDate}', style: context.texts.labelSmall?.copyWith(color: c.textTertiary, fontSize: 10.5)),
          ],
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              _LinkAction(icon: Icons.copy_rounded, label: '复制', enabled: !unreachable, onTap: () => _copy(link)),
              const SizedBox(width: 8),
              if (link.source != ShareSource.immich) ...[
                _LinkAction(icon: Icons.edit_outlined, label: '编辑', enabled: !unreachable, onTap: () => _edit(link)),
                const SizedBox(width: 8),
              ],
              _LinkAction(icon: Icons.open_in_new_rounded, label: '打开', enabled: !unreachable, onTap: () => launchUrl(Uri.parse(link.url), mode: LaunchMode.externalApplication)),
              const SizedBox(width: 8),
              // 删除始终保留可用，方便清理失效链接。
              _LinkAction(icon: Icons.delete_outline_rounded, label: '删除', danger: true, onTap: () => _delete(link)),
            ],
          ),
        ],
      ),
    );
  }

  Color _sourceColor(ShareSource source, AppColors c) => switch (source) {
        ShareSource.dsmFile => c.primary,
        ShareSource.synologyPhotos => const Color(0xFF2E9BDF),
        ShareSource.immich => const Color(0xFF19B39B),
      };
}

/// 通用下拉筛选芯片。
class _FilterDropdown<T> extends StatelessWidget {
  final String label;
  final T value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?> onChanged;
  const _FilterDropdown({required this.label, required this.value, required this.items, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(color: c.surface, borderRadius: BorderRadius.circular(9), border: Border.all(color: c.border.withValues(alpha: 0.7))),
      child: DropdownButton<T>(
        value: value,
        items: items,
        onChanged: onChanged,
        underline: const SizedBox.shrink(),
        isDense: true,
        icon: Icon(Icons.expand_more_rounded, size: 16, color: c.textSecondary),
        style: context.texts.bodySmall?.copyWith(color: c.textPrimary, fontSize: 11.5),
        borderRadius: BorderRadius.circular(12),
      ),
    );
  }
}

/// 链接缩略图：DSM / Synology Photos 走 FileStation 缩略图，Immich 走其资源缩略图；
/// 失败则回退到来源图标。缩略图 URL 运行时按当前会话重建，避免 sid 过期。
class _Thumb extends StatelessWidget {
  final SharedLink link;
  final AppColors c;
  const _Thumb({required this.link, required this.c});

  @override
  Widget build(BuildContext context) {
    final fallback = Container(
      width: 38,
      height: 38,
      decoration: BoxDecoration(color: _color.withValues(alpha: 0.10), borderRadius: BorderRadius.circular(11)),
      child: Icon(_icon, size: 19, color: _color),
    );

    final state = context.read<AppState>();
    String? url;
    Map<String, String> headers = const {};
    if (link.source == ShareSource.immich) {
      if (link.immichAssetId.isNotEmpty) {
        // 优先用分享链接自带的 key 走公开缩略图（不依赖 API key、源切换后仍可用）；
        // 解析不出分享 key 时回退到存量的 baseUrl + API key 方式。
        url = ImmichClient.publicThumbnailUrl(link.url, link.immichAssetId);
        if (url == null && link.immichUrl.isNotEmpty) {
          url = ImmichClient.thumbnailUrlStatic(link.immichUrl, link.immichAssetId);
          headers = {'x-api-key': link.immichKey};
        }
      }
    } else if (link.filePath.isNotEmpty && state.service != null) {
      url = state.service!.thumbnailUri(link.filePath).toString();
      headers = state.service!.imageHeaders;
    }
    if (url == null || url.isEmpty) return fallback;

    return ClipRRect(
      borderRadius: BorderRadius.circular(11),
      child: Image.network(
        url,
        headers: headers,
        width: 38,
        height: 38,
        fit: BoxFit.cover,
        cacheWidth: 114,
        errorBuilder: (_, __, ___) => fallback,
        loadingBuilder: (context, child, progress) => progress == null
            ? child
            : Container(width: 38, height: 38, color: c.surfaceAlt, child: Center(child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 1.6, color: _color)))),
      ),
    );
  }

  IconData get _icon => switch (link.source) {
        ShareSource.dsmFile => Icons.folder_open_rounded,
        ShareSource.synologyPhotos => Icons.photo_library_rounded,
        ShareSource.immich => Icons.cloud_rounded,
      };

  Color get _color => switch (link.source) {
        ShareSource.dsmFile => c.primary,
        ShareSource.synologyPhotos => const Color(0xFF2E9BDF),
        ShareSource.immich => const Color(0xFF19B39B),
      };
}

class _LinkAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool danger;
  final bool enabled;
  const _LinkAction({
    required this.icon,
    required this.label,
    required this.onTap,
    this.danger = false,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final base = danger ? c.danger : c.primary;
    final color = enabled ? base : c.textTertiary;
    return GestureDetector(
      onTap: enabled ? onTap : null,
      behavior: enabled ? HitTestBehavior.opaque : HitTestBehavior.deferToChild,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: (enabled ? base : c.textTertiary).withValues(alpha: enabled ? 0.10 : 0.05),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            Icon(icon, size: 14, color: color),
            const SizedBox(width: 4),
            Text(label, style: context.texts.labelSmall?.copyWith(color: color, fontSize: 11)),
          ],
        ),
      ),
    );
  }
}
