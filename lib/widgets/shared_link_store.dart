import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../dsm/models.dart';

/// 本地记录本应用生成过的分享链接（含来源标签）。
///
/// DSM File Station 的链接由服务端统一管理（[DsmService.sharingLinks]）；
/// 但 Immich / Synology Photos 生成的链接不在 File Station 里，
/// 需要一个本地台账，才能在「共享链接」页统一查看、复制与删除。
class SharedLinkStore {
  static const _key = 'app_shared_links_v1';
  static List<SharedLink>? _cache;

  /// 读取全部本地链接记录。按创建时间倒序（新生成的在前）。
  static Future<List<SharedLink>> load() async {
    final cached = _cache;
    if (cached != null) return List.unmodifiable(cached);
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    var result = <SharedLink>[];
    if (raw != null && raw.isNotEmpty) {
      try {
        final list = jsonDecode(raw) as List;
        result = list.whereType<Map>().map((e) => SharedLink.fromJson(e.cast<String, dynamic>())).toList();
      } catch (_) {}
    }
    _cache = result;
    return List.unmodifiable(result);
  }

  /// 新增或更新一条链接（按 id 去重，id 用 url 或 Immich 链接 id）。
  static Future<void> upsert(SharedLink link) async {
    final links = List<SharedLink>.from(await load());
    final index = links.indexWhere((e) => e.id == link.id || e.url == link.url);
    if (index >= 0) {
      links[index] = link;
    } else {
      links.insert(0, link);
    }
    await _persist(links);
  }

  /// 删除一条链接记录。
  static Future<void> remove(String id) async {
    final links = (await load()).where((e) => e.id != id).toList();
    await _persist(links);
  }

  static Future<void> _persist(List<SharedLink> links) async {
    _cache = List.unmodifiable(links);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, jsonEncode(links.map((e) => e.toJson()).toList()));
  }

  /// 仅测试用：清空内存缓存。
  static void resetCache() => _cache = null;
}
