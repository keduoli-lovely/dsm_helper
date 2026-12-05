import 'dart:convert';

import 'package:http/http.dart' as http;

import '../dsm/dsm_client.dart';

/// 一个可播放的视频条目。
class VideoItem {
  final String id;
  final String name;
  final String streamUrl;
  final String imageUrl;
  final String path;
  final int size;
  final DateTime? takenAt;
  final Map<String, String> headers;

  const VideoItem({
    required this.id,
    required this.name,
    required this.streamUrl,
    this.imageUrl = '',
    this.path = '',
    this.size = 0,
    this.takenAt,
    this.headers = const {},
  });
}

/// Emby / Jellyfin 通用客户端（两者 API 高度兼容）。
class MediaServerClient {
  final String baseUrl;
  final String apiKey;
  final http.Client _http;

  MediaServerClient({required this.baseUrl, required this.apiKey, bool trustSelfSigned = true})
      : _http = trustSelfSigned ? http.Client() : http.Client();

  String get _root => baseUrl.replaceAll(RegExp(r'/+$'), '');

  /// Jellyfin 12.x 起改用 `Authorization: MediaBrowser Token="{key}"`，
  /// 旧的 X-Emby-Token / api_key 查询参数在部分版本已被禁用（返回 401）。
  /// 三种方式都带上以兼容各版本的 Jellyfin / Emby。
  static Map<String, String> authHeaders(String apiKey) => {
        'Authorization': 'MediaBrowser Token="$apiKey"',
        'X-Emby-Token': apiKey,
      };

  Map<String, String> get _headers => authHeaders(apiKey);

  Uri _uri(String path, [Map<String, String>? query]) => Uri.parse('$_root$path').replace(
        queryParameters: {'api_key': apiKey, ...?query},
      );

  Future<List<VideoItem>> library({int limit = 300}) async {
    final data = await _get('/Items', {
      'Recursive': 'true',
      'IncludeTypes': 'Movie,Episode,Video',
      'Limit': '$limit',
      'Fields': 'Path,Size,DateCreated',
    });
    final items = (data['Items'] as List?) ?? const [];
    // 某些 Jellyfin 版本忽略 IncludeTypes，把 UserView/Folder 也返回；
    // 过滤掉文件夹与未知类型，只保留真正的视频条目。
    const videoTypes = {'Movie', 'Episode', 'Video', 'MusicVideo', 'Series'};
    return items.whereType<Map>().where((raw) {
      final type = '${raw['Type'] ?? ''}';
      return videoTypes.contains(type) && raw['IsFolder'] != true;
    }).map((raw) {
      final m = raw.cast<String, dynamic>();
      final id = '${m['Id'] ?? ''}';
      return VideoItem(
        id: id,
        name: '${m['Name'] ?? '未命名'}',
        streamUrl: _uri('/Videos/$id/stream').toString(),
        imageUrl: _uri('/Items/$id/Images/Primary', {'maxWidth': '300'}).toString(),
        path: '${m['Path'] ?? ''}',
        size: (m['Size'] as num?)?.toInt() ?? 0,
        takenAt: m['DateCreated'] is String ? DateTime.tryParse(m['DateCreated']) : null,
      );
    }).toList();
  }

  Future<Map<String, dynamic>> _get(String path, [Map<String, String>? query]) async {
    final response = await _http
        .get(_uri(path, query), headers: _headers)
        .timeout(const Duration(seconds: 25));
    if (response.statusCode == 401) {
      throw DsmException(-1, '认证失败（401）：API Key 无效或已过期，请在 Jellyfin/Emby 的「用户设置 → API Key」中重新生成后重试');
    }
    if (response.statusCode >= 400) throw DsmException(-1, '媒体服务器返回 HTTP ${response.statusCode}');
    return jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
  }

  void dispose() => _http.close();
}
