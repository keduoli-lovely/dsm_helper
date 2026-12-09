import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// Docker 容器/镜像图标解析与持久化缓存。
///
/// 顺序：用户自定义 > 持久化缓存（含前缀共享）> 端口 favicon 嗅探 >
/// 多 CDN 回退 > 默认图标。

/// 常见服务名 -> 图标名（dashboard-icons）。
const dockerIconNames = <String, String>{
  'nginx': 'nginx', 'nginxproxymanager': 'nginx-proxy-manager', 'traefik': 'traefik',
  'redis': 'redis', 'mysql': 'mysql', 'mariadb': 'mariadb', 'postgres': 'postgresql',
  'postgresql': 'postgresql', 'mongodb': 'mongodb', 'elasticsearch': 'elasticsearch',
  'portainer': 'portainer', 'homeassistant': 'home-assistant',
  'jellyfin': 'jellyfin', 'emby': 'emby', 'plex': 'plex', 'sonarr': 'sonarr', 'radarr': 'radarr',
  'qbittorrent': 'qbittorrent', 'transmission': 'transmission', 'aria2': 'aria2',
  'nextcloud': 'nextcloud', 'photoprism': 'photoprism', 'immich': 'immich',
  'grafana': 'grafana', 'prometheus': 'prometheus', 'influxdb': 'influxdb',
  'gitlab': 'gitlab', 'gitea': 'gitea', 'jenkins': 'jenkins', 'minio': 'minio',
  'wordpress': 'wordpress', 'ghost': 'ghost', 'vaultwarden': 'vaultwarden', 'bitwarden': 'bitwarden',
  'adguardhome': 'adguard-home', 'pihole': 'pihole', 'cloudflare': 'cloudflare',
  'homebox': 'homebox', 'alist': 'alist', 'code-server': 'code-server', 'visualstudiocode': 'visualstudiocode',
  'syncthing': 'syncthing', 'tautulli': 'tautulli', 'overseerr': 'overseerr', 'nzbget': 'nzbget',
  'sabnzbd': 'sabnzbd', 'frp': 'frp', 'lucky': 'lucky', 'metube': 'metube', 'halo': 'halo',
  'navidrome': 'navidrome', 'searxng': 'searxng', 'it-tools': 'it-tools', 'uptimekuma': 'uptime-kuma',
  'uptime-kuma': 'uptime-kuma', 'openwebui': 'open-webui', 'open-webui': 'open-webui', 'n8n': 'n8n',
  'portainer-ce': 'portainer', 'emby-server': 'emby', 'paperless': 'paperless-ngx', 'paperlessngx': 'paperless-ngx',
};

/// 多个 CDN 主机，逐个回退（jsDelivr 在国内偶发不可达）。
const _cdnHosts = [
  'https://cdn.jsdelivr.net/gh/homarr-labs/dashboard-icons/png/',
  'https://fastly.jsdelivr.net/gh/homarr-labs/dashboard-icons/png/',
  'https://gcore.jsdelivr.net/gh/homarr-labs/dashboard-icons/png/',
];

/// 名称候选：immich_server -> [immich_server, immich]，用于前缀共享图标。
///
/// 同时剥掉尾部的实例序号（searxng-1 -> searxng、jellyfin_2 -> jellyfin），
/// 否则带序号的容器名在 CDN 上永远匹配不到图标。
List<String> nameCandidates(String name) {
  var cleaned = name.toLowerCase().trim().split(':').first;
  // 先去掉 registry 前缀（ghcr.io/immich-app/immich-server -> immich-server）。
  final slash = cleaned.lastIndexOf('/');
  if (slash >= 0) cleaned = cleaned.substring(slash + 1);
  final result = <String>[cleaned];
  // 去掉尾部序号（-1 / _2 / .3）。
  final noSeq = cleaned.replaceFirst(RegExp(r'[_\-.]+\d{1,3}$'), '');
  if (noSeq.isNotEmpty && noSeq != cleaned) result.add(noSeq);
  // 逐级前缀：immich_server -> immich。
  for (final base in [cleaned, noSeq]) {
    final parts = base.split(RegExp(r'[_\-.]+')).where((e) => e.isNotEmpty).toList();
    for (var i = 1; i < parts.length; i++) {
      result.add(parts.sublist(0, i).join('-'));
    }
  }
  return result.where((e) => e.isNotEmpty).toSet().toList();
}

/// 去掉 registry / 命名空间 / tag，取镜像短名（jellyfin/jellyfin:latest -> jellyfin）。
String shortName(String image) {
  var name = image.toLowerCase().split(':').first;
  final slash = name.lastIndexOf('/');
  if (slash >= 0) name = name.substring(slash + 1);
  return name;
}

/// 从端口字符串提取宿主端口。
List<int> parsePorts(String ports) {
  final result = <int>{};
  for (final match in RegExp(r'(?:[\d.]+):(\d{2,5})\s*->').allMatches(ports)) {
    final port = int.tryParse(match.group(1) ?? '');
    if (port != null) result.add(port);
  }
  for (final match in RegExp(r'\b(\d{2,5})/tcp\b').allMatches(ports)) {
    final port = int.tryParse(match.group(1) ?? '');
    if (port != null) result.add(port);
  }
  return result.toList();
}

/// 常见图标文件名（含多级目录），按命中概率排序。
const _iconPaths = <String>[
  // 第一批：命中率最高，并发探测。
  '/favicon.ico',
  '/favicon.png',
  '/favicon.svg',
  '/favicon.webp',
  '/apple-touch-icon.png',
  '/logo.png',
  // 第二批。
  '/logo.svg',
  '/logo.ico',
  '/icon.png',
  '/icon.svg',
  '/icon.ico',
  '/apple-touch-icon-precomposed.png',
  // 第三批：常见子目录。
  '/static/favicon.ico',
  '/static/favicon.png',
  '/static/logo.png',
  '/static/icon.png',
  '/assets/favicon.png',
  '/assets/logo.png',
  '/assets/icon.png',
  '/assets/images/logo.png',
  '/images/logo.png',
  '/img/logo.png',
];

/// 端口图标候选（常见命名与后缀，含多级目录）。
///
/// http 与 https 都试：不少容器只监听 https，只试 http 会全部探测失败。
List<String> faviconCandidates(String host, String ports) {
  final candidates = <String>[];
  for (final port in parsePorts(ports).take(3)) {
    for (final scheme in const ['http', 'https']) {
      final base = '$scheme://$host:$port';
      for (final path in _iconPaths) {
        candidates.add('$base$path');
      }
    }
  }
  return candidates;
}

Future<bool> _ok(String url, {Duration timeout = const Duration(milliseconds: 1200)}) async {
  try {
    final response = await http.get(Uri.parse(url)).timeout(timeout);
    if (response.statusCode != 200) return false;
    final type = response.headers['content-type'] ?? '';
    if (type.startsWith('image/')) return true;
    final bytes = response.bodyBytes;
    if (bytes.isEmpty) return false;
    // 兼容 svg / ico / webp 等未正确声明 content-type 的情况。
    if (bytes.length >= 8 && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) return true;
    if (bytes.length >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8) return true; // jpeg
    if (bytes.length >= 6 && bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46) return true; // gif
    if (bytes.length >= 4 && bytes[0] == 0x00 && bytes[1] == 0x00 && bytes[2] == 0x01 && bytes[3] == 0x00) return true; // ico
    if (bytes.length >= 12 && bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46) return true; // webp (RIFF)
    final head = utf8.decode(bytes.sublist(0, bytes.length > 256 ? 256 : bytes.length), allowMalformed: true).trimLeft();
    return head.startsWith('<svg') || head.toLowerCase().contains('<svg') || (head.startsWith('<?xml') && head.contains('<svg'));
  } catch (_) {
    return false;
  }
}

/// 从 HTML 中解析 <link rel="...icon..."> / og:image，得到候选图标地址。
Future<List<String>> _iconsFromHtml(String base) async {
  final found = <String>[];
  try {
    final response = await http.get(Uri.parse('$base/')).timeout(const Duration(milliseconds: 2000));
    if (response.statusCode != 200) return found;
    final html = utf8.decode(response.bodyBytes, allowMalformed: true);
    // <link rel="icon" href="/xxx.png">（含 shortcut icon / apple-touch-icon）
    for (final match in RegExp(r'<link[^>]+>', caseSensitive: false).allMatches(html)) {
      final tag = match.group(0)!;
      final rel = RegExp(r'rel\s*=\s*["\x27]([^"\x27]+)["\x27]', caseSensitive: false).firstMatch(tag)?.group(1) ?? '';
      if (!rel.toLowerCase().contains('icon')) continue;
      final href = RegExp(r'href\s*=\s*["\x27]([^"\x27]+)["\x27]', caseSensitive: false).firstMatch(tag)?.group(1);
      if (href == null || href.isEmpty) continue;
      found.add(_absolute(base, href));
    }
    // 社交分享图也常是 logo。
    final og = RegExp(r'<meta[^>]+property\s*=\s*["\x27]og:image["\x27][^>]*>', caseSensitive: false).firstMatch(html)?.group(0);
    if (og != null) {
      final href = RegExp(r'content\s*=\s*["\x27]([^"\x27]+)["\x27]', caseSensitive: false).firstMatch(og)?.group(1);
      if (href != null && href.isNotEmpty) found.add(_absolute(base, href));
    }
  } catch (_) {}
  return found;
}

/// 部分应用把图标写在 web app manifest 里。
Future<List<String>> _iconsFromManifest(String base) async {
  final found = <String>[];
  for (final name in const ['/manifest.json', '/site.webmanifest', '/manifest.webmanifest']) {
    try {
      final response = await http.get(Uri.parse('$base$name')).timeout(const Duration(milliseconds: 2000));
      if (response.statusCode != 200) continue;
      final map = jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
      final icons = (map is Map ? map['icons'] : null);
      if (icons is List) {
        for (final icon in icons) {
          if (icon is Map && icon['src'] != null) {
            found.add(_absolute(base, '${icon['src']}'));
          }
        }
      }
      if (found.isNotEmpty) break;
    } catch (_) {}
  }
  return found;
}

String _absolute(String base, String href) {
  if (href.startsWith('http://') || href.startsWith('https://')) return href;
  if (href.startsWith('//')) return 'http:$href';
  if (href.startsWith('/')) return '$base$href';
  return '$base/$href';
}

/// 图标缓存：内存 + SharedPreferences 持久化，避免每次打开都重新请求。
/// 负缓存标记前缀：值为 `none@<毫秒时间戳>`。
const _nonePrefix = 'none@';

/// 供调用方判断“已确认没有图标”。
const noneMarker = 'none';

class DockerIconStore {
  static final Map<String, String> resolved = {};
  static bool _loaded = false;
  static const _prefsKey = 'docker_icon_cache_v1';

  static Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw != null && raw.isNotEmpty) {
        final map = jsonDecode(raw) as Map;
        map.forEach((k, v) => resolved['$k'] = '$v');
      }
    } catch (_) {}
  }

  static Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsKey, jsonEncode(resolved));
    } catch (_) {}
  }

  /// 缓存命中的键：同时写入前缀键，实现 immich_server 与 immich_redis 共享。
  /// 负缓存（一段时间内确认没有图标）返回 [noneMarker]。
  static String? cached(String name) {
    for (final key in nameCandidates(name)) {
      final hit = resolved[key];
      if (hit == null || hit.isEmpty) continue;
      if (hit.startsWith(_nonePrefix)) {
        final ts = int.tryParse(hit.substring(_nonePrefix.length)) ?? 0;
        final age = DateTime.now().millisecondsSinceEpoch - ts;
        // 超过 7 天重新探测，避免服务后来加了 favicon 却一直显示默认图标。
        if (age < const Duration(days: 7).inMilliseconds) return noneMarker;
        continue;
      }
      return hit;
    }
    return null;
  }

  static Future<void> _save(String name, String url) async {
    final value = url == noneMarker ? '$_nonePrefix${DateTime.now().millisecondsSinceEpoch}' : url;
    for (final key in nameCandidates(name)) {
      resolved[key] = value;
    }
    await _persist();
  }

  /// 解析图标 URL；找不到返回 null（调用方显示默认图标）。
  static Future<String?> resolve({
    required String name,
    String image = '',
    String host = '',
    String ports = '',
  }) async {
    await ensureLoaded();
    final source = image.isNotEmpty ? shortName(image) : shortName(name);

    // 1. 缓存（含前缀共享）。命中的负缓存表示近期已探测过且没有图标。
    final cachedUrl = cached(source) ?? cached(name);
    if (cachedUrl != null) return cachedUrl == noneMarker ? null : cachedUrl;

    // 2. 端口嗅探：常见路径批量并发探测（任一命中即采用）。
    if (host.isNotEmpty && ports.isNotEmpty) {
      final candidates = faviconCandidates(host, ports);
      final hit = await _firstHit(candidates);
      if (hit != null) {
        await _save(source, hit);
        return hit;
      }
      // 2.1 HTML / manifest 里声明的图标（Vite、Next.js 等常见情况）。
      for (final port in parsePorts(ports).take(2)) {
        for (final scheme in const ['http', 'https']) {
          final base = '$scheme://$host:$port';
          final declared = [...await _iconsFromHtml(base), ...await _iconsFromManifest(base)];
          final declaredHit = await _firstHit(declared);
          if (declaredHit != null) {
            await _save(source, declaredHit);
            return declaredHit;
          }
        }
      }
    }

    // 3. CDN 推断（多主机回退）。
    final iconName = _iconNameFor(source) ?? source.replaceAll(RegExp(r'[^a-z0-9-]'), '');
    if (iconName.isNotEmpty) {
      for (final cdn in _cdnHosts) {
        final url = '$cdn$iconName.png';
        if (await _ok(url, timeout: const Duration(seconds: 3))) {
          await _save(source, url);
          return url;
        }
      }
    }
    // 4. 记录“没有图标”，避免每次打开 Docker 都重新嗅探（7 天后自动重试）。
    await _save(source, noneMarker);
    return null;
  }

  /// 并发探测候选地址，返回第一个可用者（保持候选优先级）。
  static Future<String?> _firstHit(List<String> urls) async {
    if (urls.isEmpty) return null;
    // 分批并发，避免一次性发起几十个请求。
    const batchSize = 6;
    for (var i = 0; i < urls.length; i += batchSize) {
      final batch = urls.sublist(i, i + batchSize > urls.length ? urls.length : i + batchSize);
      final results = await Future.wait(batch.map(_ok));
      final index = results.indexOf(true);
      if (index >= 0) return batch[index];
    }
    return null;
  }

  static String? _iconNameFor(String name) {
    for (final candidate in nameCandidates(name)) {
      if (dockerIconNames.containsKey(candidate)) return dockerIconNames[candidate];
    }
    // 兜底：容器名里可能拼了后缀，做包含匹配。
    final normalized = name.replaceAll(RegExp(r'[^a-z0-9-]'), '');
    for (final entry in dockerIconNames.entries) {
      if (normalized.contains(entry.key)) return entry.value;
    }
    return null;
  }
}
