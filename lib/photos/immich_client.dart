import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../dsm/dsm_client.dart';
import '../dsm/models.dart';

/// Immich 创建分享链接的结果。
class ImmichShareLink {
  final String id;
  final String key;
  final String slug;
  final String url;
  final String expiresAt;
  /// 该分享链接关联的第一个资源 id，用于缩略图（老版本台账可能缺失）。
  final String assetId;
  const ImmichShareLink({
    required this.id,
    required this.key,
    required this.slug,
    required this.url,
    this.expiresAt = '',
    this.assetId = '',
  });
}

/// 从分享链接 URL 解析出的服务地址与分享 key。
class ShareUrlInfo {
  final String baseUrl;
  final String key;
  const ShareUrlInfo({required this.baseUrl, required this.key});
}

/// 轻量 Immich API 客户端：只依赖 /api/server/about、/api/search/metadata 与缩略图接口。
class ImmichClient {
  final String baseUrl;
  final String apiKey;
  final bool trustSelfSigned;
  late final http.Client _http = (baseUrl.startsWith('https') && trustSelfSigned)
      ? IOClient(DsmClient.trustAllHttpClient())
      : http.Client();

  ImmichClient({required String url, required this.apiKey, this.trustSelfSigned = true})
      : baseUrl = url.replaceFirst(RegExp(r'/+$'), '');

  Uri _uri(String path) => Uri.parse('$baseUrl$path');

  Map<String, String> get headers => {
        'x-api-key': apiKey,
        'Accept': 'application/json',
      };

  Future<void> testConnection() async {
    final response = await _http.get(_uri('/api/server/about'), headers: headers).timeout(const Duration(seconds: 8));
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw const DsmException(-1, 'Immich 认证失败，请检查 API Key');
    }
    if (response.statusCode != 200) {
      throw DsmException(-1, '无法连接 Immich（HTTP ${response.statusCode}）');
    }
  }

  Future<List<PhotoItem>> search({int page = 1, int size = 80}) async {
    final response = await _http
        .post(
          _uri('/api/search/metadata'),
          headers: {...headers, 'Content-Type': 'application/json'},
          body: jsonEncode({'page': page, 'size': size}),
        )
        .timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) {
      throw DsmException(-1, 'Immich 返回错误（HTTP ${response.statusCode}）');
    }
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    List<dynamic> items = const [];
    if (decoded is Map) {
      final assets = decoded['assets'];
      if (assets is Map && assets['items'] is List) {
        items = assets['items'] as List;
      } else if (decoded['items'] is List) {
        items = decoded['items'] as List;
      }
    }
    final result = <PhotoItem>[];
    for (final raw in items) {
      if (raw is! Map) continue;
      final item = raw.cast<String, dynamic>();
      if ((item['type'] ?? 'IMAGE').toString().toUpperCase() != 'IMAGE') continue;
      final id = '${item['id']}';
      final exif = (item['exifInfo'] as Map?)?.cast<String, dynamic>() ?? const {};
      final time = item['fileCreatedAt'] ?? item['localDateTime'] ?? exif['dateTimeOriginal'];
      DateTime? takenAt;
      if (time is String) takenAt = DateTime.tryParse(time)?.toLocal();
      final size = (item['fileSizeInByte'] as num?)?.toInt() ?? (exif['fileSizeInByte'] as num?)?.toInt() ?? 0;
      result.add(PhotoItem(
        id: id,
        name: '${item['originalFileName'] ?? item['originalPath'] ?? ''}',
        takenAt: takenAt,
        createdAt: takenAt,
        size: size,
        thumbUrl: thumbnailUrl(id, 'preview'),
        originalUrl: originalUrl(id),
        headers: {'x-api-key': apiKey},
      ));
    }
    return result;
  }

  /// 供共享链接页等无需完整客户端的场景重建缩略图地址。
  static String thumbnailUrlStatic(String baseUrl, String id, [String size = 'thumbnail']) =>
      '$baseUrl/api/assets/$id/thumbnail?size=$size';

  /// 公开分享链接的缩略图地址： Immich 分享页用 `?key={分享key}` 授权访问资源，
  /// 不依赖登录态或 API key，因此老台账即使没存 API key 也能显示缩略图。
  /// [shareUrl] 形如 `http://host:2283/share/{key}`，[assetId] 为资源 id。
  static String? publicThumbnailUrl(String shareUrl, String assetId, {String size = 'thumbnail'}) {
    final parsed = parseShareUrl(shareUrl);
    if (parsed == null || assetId.isEmpty) return null;
    return '${parsed.baseUrl}/api/assets/$assetId/thumbnail?size=$size&key=${Uri.encodeComponent(parsed.key)}';
  }

  /// 从分享链接 URL 解析出服务地址与分享 key。
  static ShareUrlInfo? parseShareUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    final shareIndex = segments.lastIndexOf('share');
    if (shareIndex < 0 || shareIndex + 1 >= segments.length) return null;
    final key = segments[shareIndex + 1];
    if (key.isEmpty) return null;
    final baseUrl = '${uri.scheme}://${uri.authority}';
    return ShareUrlInfo(baseUrl: baseUrl, key: key);
  }

  /// 通过分享链接自带的 key 获取分享信息（含资源 id），无需 API key / 登录。
  /// Immich 公开分享页自身就是调用 `/api/shared-links/me?key=...` 加载资源的，
  /// 因此旧台账即使没存 API key、或相册源已切换，仍能拿到 assetId 并判断链接可达性。
  /// 返回 null 表示链接不可达 / 已失效 / 需要密码。
  static Future<ImmichShareLink?> fetchPublicShare(
    String shareUrl, {
    bool trustSelfSigned = true,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final parsed = parseShareUrl(shareUrl);
    if (parsed == null) return null;
    final http.Client client = (parsed.baseUrl.startsWith('https') && trustSelfSigned)
        ? IOClient(DsmClient.trustAllHttpClient())
        : http.Client();
    try {
      final uri = Uri.parse('${parsed.baseUrl}/api/shared-links/me?key=${Uri.encodeComponent(parsed.key)}');
      final response = await client
          .get(uri, headers: const {'Accept': 'application/json'})
          .timeout(timeout);
      if (response.statusCode != 200) return null;
      final data = jsonDecode(utf8.decode(response.bodyBytes));
      if (data is! Map) return null;
      String assetId = '';
      final assets = data['assets'];
      if (assets is List && assets.isNotEmpty) {
        final first = assets.first;
        if (first is Map) assetId = (first['id'] ?? '').toString();
      }
      return ImmichShareLink(
        id: (data['id'] ?? '').toString(),
        key: parsed.key,
        slug: (data['slug'] ?? '').toString(),
        url: shareUrl,
        expiresAt: (data['expiresAt'] ?? '').toString(),
        assetId: assetId,
      );
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  String thumbnailUrl(String id, [String size = 'thumbnail']) => thumbnailUrlStatic(baseUrl, id, size);

  String originalUrl(String id) => '$baseUrl/api/assets/$id/original';

  /// 从文件名/日期生成一个易读的 slug（Immich 支持自定义短链接）。
  /// 只保留字母数字与连字符，长度受限；非法或为空时返回 null 让服务端自动生成。
  static String? buildSlug(String fileName, DateTime? takenAt) {
    final buffer = StringBuffer();
    if (takenAt != null) {
      buffer.write('${takenAt.year.toString().padLeft(4, '0')}-${takenAt.month.toString().padLeft(2, '0')}');
    }
    // 去掉扩展名，转小写，非字母数字折叠为连字符。
    final stem = fileName.replaceFirst(RegExp(r'\.[^.]+$'), '');
    final cleaned = stem
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9\u4e00-\u9fa5]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    if (cleaned.isNotEmpty) {
      if (buffer.isNotEmpty) buffer.write('-');
      buffer.write(cleaned);
    }
    var slug = buffer.toString().replaceAll(RegExp(r'-+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');
    if (slug.length > 60) slug = slug.substring(0, 60).replaceAll(RegExp(r'-+$'), '');
    return slug.isEmpty ? null : slug;
  }

  /// 创建单张图片的分享链接。
  ///
  /// Immich 支持密码、过期时间、下载开关与自定义 slug（短链接），
  /// 这里在服务端支持时全部用上：[slug] 让链接更易识别，[password] 提供保护。
  /// [expiresAt] 传 ISO 8601 时间字符串；为空则永久有效。
  Future<ImmichShareLink> createShareLink(
    String assetId, {
    String? slug,
    String? password,
    String? expiresAt,
    bool allowDownload = true,
    String? description,
  }) async {
    final body = <String, dynamic>{
      'type': 'INDIVIDUAL',
      'assetIds': [assetId],
      'allowDownload': allowDownload,
    };
    if (password != null && password.isNotEmpty) body['password'] = password;
    if (expiresAt != null && expiresAt.isNotEmpty) body['expiresAt'] = expiresAt;
    if (description != null && description.isNotEmpty) body['description'] = description;

    Future<http.Response> postWithSlug(bool includeSlug) {
      final payload = Map<String, dynamic>.from(body);
      if (includeSlug && slug != null && slug.isNotEmpty) payload['slug'] = slug;
      return _http
          .post(
            _uri('/api/shared-links'),
            headers: {...headers, 'Content-Type': 'application/json'},
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 15));
    }

    var response = await postWithSlug(true);
    // 自定义 slug 可能已被占用（同一照片重复生成 / 同名照片）而被服务端拒绝。
    // 这种情况下去掉 slug 重试一次，让服务端自动生成，保证链接仍能创建成功。
    if ((response.statusCode < 200 || response.statusCode >= 300) && slug != null && slug.isNotEmpty) {
      response = await postWithSlug(false);
    }
    if (response.statusCode != 200 && response.statusCode != 201) {
      throw DsmException(-1, 'Immich 创建分享链接失败（HTTP ${response.statusCode}: ${response.body}）');
    }
    final data = jsonDecode(utf8.decode(response.bodyBytes));
    if (data is! Map) throw const DsmException(-1, 'Immich 未返回分享链接');
    final id = (data['id'] ?? '').toString();
    final key = (data['key'] ?? '').toString();
    final resolvedSlug = (data['slug'] ?? '').toString();
    // 访问链接始终用 key：Immich 的 /share/{key} 路由只认 base64url token，
    // 把自定义 slug 拼到 /share/ 后面会被当成 key 解析 → "invalid share key"。
    // 新版本虽然支持 /s/{slug} 短链，但用户的服务端版本未知，故统一用 key 保证可用；
    // slug 仍保留在服务端作为易识别别名（可在 Immich 端管理）。
    final sharePart = key.isNotEmpty ? key : id;
    if (sharePart.isEmpty) throw const DsmException(-1, 'Immich 未返回分享链接标识');
    return ImmichShareLink(
      id: id,
      key: key,
      slug: resolvedSlug,
      url: '$baseUrl/share/$sharePart',
      expiresAt: (data['expiresAt'] ?? '').toString(),
      assetId: assetId,
    );
  }

  /// 列出 Immich 上所有分享链接（用于在共享链接页统一管理）。
  Future<List<ImmichShareLink>> sharedLinks() async {
    final response = await _http.get(_uri('/api/shared-links'), headers: headers).timeout(const Duration(seconds: 15));
    if (response.statusCode != 200) {
      throw DsmException(-1, 'Immich 读取分享链接失败（HTTP ${response.statusCode}）');
    }
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    final list = decoded is List ? decoded : const [];
    return list.whereType<Map>().map((raw) {
      final item = raw.cast<String, dynamic>();
      final key = (item['key'] ?? '').toString();
      final slug = (item['slug'] ?? '').toString();
      final id = (item['id'] ?? '').toString();
      // 与创建时保持一致：始终用 key，避免 slug 被当成 key 导致 invalid share key。
      final part = key.isNotEmpty ? key : id;
      // 解析关联资源 id：新版返回 assets 列表，老版本可能只有 assetIds。
      String assetId = '';
      final assets = item['assets'];
      if (assets is List && assets.isNotEmpty) {
        final first = assets.first;
        if (first is Map) assetId = (first['id'] ?? first['assetId'] ?? '').toString();
      }
      if (assetId.isEmpty) {
        final ids = item['assetIds'];
        if (ids is List && ids.isNotEmpty) assetId = ids.first.toString();
      }
      return ImmichShareLink(
        id: id,
        key: key,
        slug: slug,
        url: '$baseUrl/share/$part',
        expiresAt: (item['expiresAt'] ?? '').toString(),
        assetId: assetId,
      );
    }).toList();
  }

  /// 删除 Immich 上的一条分享链接。
  Future<void> deleteSharedLink(String id) async {
    final response = await _http.delete(_uri('/api/shared-links/$id'), headers: headers).timeout(const Duration(seconds: 15));
    if (response.statusCode != 200 && response.statusCode != 204) {
      throw DsmException(-1, 'Immich 删除分享链接失败（HTTP ${response.statusCode}）');
    }
  }

  void dispose() => _http.close();
}
