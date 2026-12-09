import 'dart:convert';

import 'package:http/http.dart' as http;

import '../dsm/dsm_client.dart';
import '../dsm/models.dart';

/// Navidrome 客户端（Subsonic API 兼容）。
///
/// Navidrome 不托管在 DSM 上，路径不归 DSM 管，因此**不提供创建共享链接**——
/// 调用方应据 [MusicSource.canShare] 决定是否显示分享按钮。
class NavidromeClient {
  final String baseUrl;
  final String username;
  final String password;
  final http.Client _http;

  NavidromeClient({
    required this.baseUrl,
    required this.username,
    required this.password,
    bool trustSelfSigned = true,
  }) : _http = http.Client();

  String get _root => baseUrl.replaceAll(RegExp(r'/+$'), '');

  /// Subsonic 要求每次请求带 user / password 与客户端标识。
  Map<String, String> _auth() => {
        'u': username,
        'p': password,
        'v': '1.16.1',
        'c': 'dsm_helper',
        'f': 'json',
      };

  Uri _uri(String method, [Map<String, String>? query]) => Uri.parse('$_root/rest/$method').replace(
        queryParameters: {..._auth(), ...?query},
      );

  /// 连通性校验：能取到服务信息即视为成功。
  Future<void> ping() async {
    await _get('ping');
  }

  /// 列出音乐库里的歌曲（分页取到 [limit] 为止）。
  ///
  /// [FileEntry.path] 存 Subsonic 的 song id；播放地址由 [streamUrl] 生成。
  /// 封面、歌手、专辑随条目带出，播放页与列表直接使用。
  Future<List<FileEntry>> songs({int limit = 2000}) async {
    final result = <FileEntry>[];
    const pageSize = 500;
    for (var offset = 0; offset < limit; offset += pageSize) {
      // Subsonic 的 search3 用空 query 即列出全部歌曲。
      final data = await _get('search3', {
        'query': '',
        'songOffset': '$offset',
        'songCount': '$pageSize',
        'albumCount': '0',
        'artistCount': '0',
      });
      final list = (data['searchResult3'] as Map?)?['song'] as List? ?? const [];
      result.addAll(list.whereType<Map>().map(_fromSong));
      if (list.length < pageSize) break;
    }
    return result;
  }

  /// 按歌名 / 歌手 / 专辑搜索。
  Future<List<FileEntry>> search(String keyword, {int count = 200}) async {
    final data = await _get('search3', {
      'query': keyword,
      'songCount': '$count',
      'albumCount': '0',
      'artistCount': '0',
    });
    final list = (data['searchResult3'] as Map?)?['song'] as List? ?? const [];
    return list.whereType<Map>().map(_fromSong).toList();
  }

  FileEntry _fromSong(dynamic raw) {
    final m = (raw as Map).cast<String, dynamic>();
    final title = '${m['title'] ?? '未命名'}';
    final suffix = '${m['suffix'] ?? ''}';
    final artist = '${m['artist'] ?? ''}';
    final album = '${m['album'] ?? ''}';
    final coverArt = '${m['coverArt'] ?? ''}';
    return FileEntry(
      name: suffix.isEmpty ? title : '$title.$suffix',
      path: '${m['id'] ?? ''}',
      isDir: false,
      size: (m['size'] as num?)?.toInt() ?? 0,
      // 歌手放 owner（通知栏艺人位）；歌手 + 专辑放列表副标题。
      owner: artist,
      subtitle: [artist, album].where((e) => e.isNotEmpty).join(' · '),
      coverUrl: coverArt.isEmpty ? '' : coverUrl(coverArt),
    );
  }

  /// 某首歌的流地址。
  String streamUrl(String songId, {int maxBitRate = 0}) {
    return _uri('stream', {
      'id': songId,
      if (maxBitRate > 0) 'maxBitRate': '$maxBitRate',
    }).toString();
  }

  /// 不建连接也能拼出流地址（切歌时用，避免每次新建客户端）。
  static String streamUrlFor({
    required String baseUrl,
    required String username,
    required String password,
    required String songId,
  }) {
    return Uri.parse('${baseUrl.replaceAll(RegExp(r'/+$'), '')}/rest/stream').replace(queryParameters: {
      'u': username,
      'p': password,
      'v': '1.16.1',
      'c': 'dsm_helper',
      'f': 'json',
      'id': songId,
    }).toString();
  }

  /// 封面地址；没有 coverArt 时返回空串。
  String coverUrl(String coverArt, {int size = 600}) {
    if (coverArt.isEmpty) return '';
    return _uri('getCoverArt', {'id': coverArt, 'size': '$size'}).toString();
  }

  Future<Map<String, dynamic>> _get(String method, [Map<String, String>? query]) async {
    final response = await _http
        .get(_uri(method, query))
        .timeout(const Duration(seconds: 25));
    if (response.statusCode >= 400) {
      throw DsmException(-1, 'Navidrome 返回 HTTP ${response.statusCode}');
    }
    final json = jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
    final body = (json['subsonic-response'] as Map?)?.cast<String, dynamic>() ?? const {};
    if (body['status'] == 'failed') {
      final error = (body['error'] as Map?)?.cast<String, dynamic>() ?? const {};
      throw DsmException(-1, '${error['message'] ?? 'Navidrome 请求失败'}（错误码 ${error['code'] ?? '未知'}）');
    }
    return body;
  }

  void dispose() => _http.close();
}
