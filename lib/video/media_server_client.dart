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
  /// 服务端给出的真实码率（bps）；0 表示未知，改用 size/时长估算。
  final int bitrateBps;
  final DateTime? takenAt;
  final Map<String, String> headers;

  const VideoItem({
    required this.id,
    required this.name,
    required this.streamUrl,
    this.imageUrl = '',
    this.path = '',
    this.size = 0,
    this.bitrateBps = 0,
    this.takenAt,
    this.headers = const {},
  });

  VideoItem copyWith({
    String? id,
    String? name,
    String? streamUrl,
    String? imageUrl,
    String? path,
    int? size,
    int? bitrateBps,
    DateTime? takenAt,
    Map<String, String>? headers,
  }) =>
      VideoItem(
        id: id ?? this.id,
        name: name ?? this.name,
        streamUrl: streamUrl ?? this.streamUrl,
        imageUrl: imageUrl ?? this.imageUrl,
        path: path ?? this.path,
        size: size ?? this.size,
        bitrateBps: bitrateBps ?? this.bitrateBps,
        takenAt: takenAt ?? this.takenAt,
        headers: headers ?? this.headers,
      );
}

/// 服务端播放信息：能否转码、真实码率、分辨率、媒体详情、服务端给出的转码地址。
class PlaybackDetail {
  final bool canTranscode;
  /// 视频流码率（bps）。
  final int bitrateBps;
  final int width;
  final int height;
  /// 服务端 PlaybackInfo 给出的转码地址（已带 PlaySessionId 等参数）。
  /// 可能是相对路径（`/videos/xxx/master.m3u8?...`），已在此归一化为绝对地址。
  final String transcodingUrl;
  /// 媒体源 id，转码地址里必须带上，否则服务端不知道转哪一路流。
  final String mediaSourceId;
  /// 本次播放会话 id，转码地址里必须带上。
  final String playSessionId;
  /// 媒体源 ETag（服务端日志里的 Tag）：自行拼装转码地址时带上，服务端才不会 404。
  final String tag;

  /// ---- 媒体详情（来自 MediaStreams，用于详情页展示 + 设备解码能力判断）----
  /// 容器，如 mp4 / mkv。
  final String container;
  /// 视频编码，如 h264 / hevc / av1 / vp9 / mpeg4。
  final String videoCodec;
  /// 编码标签，如 avc1 / hvc1。
  final String videoCodecTag;
  /// 配置，如 High / Main 10。
  final String videoProfile;
  final int videoLevel;
  /// 位深：8 / 10。
  final int bitDepth;
  /// 动态范围：SDR / HDR10 / HLG / DOVI。
  final String videoRange;
  /// 帧率。
  final double frameRate;
  /// 像素格式，如 yuv420p。
  final String pixelFormat;
  /// 音频编码，如 aac。
  final String audioCodec;
  final int audioChannels;
  final int audioBitrateBps;
  final int audioSampleRate;

  const PlaybackDetail({
    this.canTranscode = false,
    this.bitrateBps = 0,
    this.width = 0,
    this.height = 0,
    this.transcodingUrl = '',
    this.mediaSourceId = '',
    this.playSessionId = '',
    this.tag = '',
    this.container = '',
    this.videoCodec = '',
    this.videoCodecTag = '',
    this.videoProfile = '',
    this.videoLevel = 0,
    this.bitDepth = 0,
    this.videoRange = '',
    this.frameRate = 0,
    this.pixelFormat = '',
    this.audioCodec = '',
    this.audioChannels = 0,
    this.audioBitrateBps = 0,
    this.audioSampleRate = 0,
  });
}

/// 转码码率档位。
///
/// Jellyfin / Emby 已移除按分辨率限制转码的参数，实际画质由码率决定，
/// 因此这里只按码率分档，转码时只传 MaxStreamingBitrate，不再传 maxWidth。
class TranscodeProfile {
  final String label;
  /// 目标码率（bps）。
  final int bitrate;

  const TranscodeProfile(this.label, this.bitrate);

  static const presets = [
    TranscodeProfile('8 Mbps', 8000000),
    TranscodeProfile('4 Mbps', 4000000),
    TranscodeProfile('2 Mbps', 2000000),
    TranscodeProfile('1 Mbps', 1000000),
    TranscodeProfile('500 Kbps', 500000),
  ];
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
        bitrateBps: (m['Bitrate'] as num?)?.toInt() ?? 0,
        takenAt: m['DateCreated'] is String ? DateTime.tryParse(m['DateCreated']) : null,
        // 分片请求同样要带认证头：Jellyfin 12.x 起部分接口已禁用 api_key 查询参数。
        headers: streamHeaders,
      );
    }).toList();
  }

  /// 读取服务端播放信息：转码能力、真实码率、分辨率、媒体详情、服务端转码地址。
  ///
  /// Emby / Jellyfin 的 PlaybackInfo 会给出每个媒体源的 MediaSources（含 Container）
  /// 与 MediaStreams（视频流含 BitRate / Width / Height / Codec / BitDepth /
  /// VideoRangeType / Profile 等，音频流含 Codec / Channels / SampleRate / BitRate）
  /// 以及 SupportsTranscoding 标记。
  Future<PlaybackDetail> playbackDetail(String itemId) async {
    try {
      final data = await _get('/Items/$itemId/PlaybackInfo');
      final sources = (data['MediaSources'] as List?) ?? const [];
      for (final raw in sources) {
        if (raw is! Map) continue;
        var bitrate = (raw['Bitrate'] as num?)?.toInt() ?? 0;
        var width = 0;
        var height = 0;
        var vCodec = '';
        var vCodecTag = '';
        var vProfile = '';
        var vLevel = 0;
        var bitDepth = 0;
        var videoRange = '';
        var frameRate = 0.0;
        var pixelFormat = '';
        var aCodec = '';
        var aChannels = 0;
        var aBitrate = 0;
        var aSampleRate = 0;
        final streams = (raw['MediaStreams'] as List?) ?? const [];
        for (final s in streams) {
          if (s is! Map) continue;
          final type = '${s['Type'] ?? ''}';
          if (type == 'Video') {
            final b = (s['BitRate'] as num?)?.toInt() ?? 0;
            if (b > 0) bitrate = b;
            width = (s['Width'] as num?)?.toInt() ?? 0;
            height = (s['Height'] as num?)?.toInt() ?? 0;
            vCodec = '${s['Codec'] ?? ''}';
            vCodecTag = '${s['CodecTag'] ?? ''}';
            vProfile = '${s['Profile'] ?? ''}';
            vLevel = (s['Level'] as num?)?.toInt() ?? 0;
            bitDepth = (s['BitDepth'] as num?)?.toInt() ?? 0;
            videoRange = '${s['VideoRangeType'] ?? s['VideoRange'] ?? ''}';
            frameRate = (s['AvgFrameRate'] as num?)?.toDouble() ?? 0;
            if (frameRate <= 0) frameRate = double.tryParse('${s['RealFrameRate'] ?? ''}') ?? 0;
            pixelFormat = '${s['PixelFormat'] ?? ''}';
          } else if (type == 'Audio' && aCodec.isEmpty) {
            aCodec = '${s['Codec'] ?? ''}';
            aChannels = (s['Channels'] as num?)?.toInt() ?? 0;
            aBitrate = (s['BitRate'] as num?)?.toInt() ?? 0;
            aSampleRate = (s['SampleRate'] as num?)?.toInt() ?? 0;
          }
        }
        final canTranscode = raw['SupportsTranscoding'] == true;
        // TranscodingUrl 通常是相对路径（/videos/xxx/master.m3u8?...），
        // 直接当成「不可用」丢弃会让转码整体失效，这里补成绝对地址。
        final transcodingUrl = _absoluteUrl('${raw['TranscodingUrl'] ?? ''}');
        return PlaybackDetail(
          canTranscode: canTranscode,
          bitrateBps: bitrate,
          width: width,
          height: height,
          transcodingUrl: transcodingUrl,
          mediaSourceId: '${raw['Id'] ?? ''}',
          playSessionId: '${data['PlaySessionId'] ?? ''}',
          tag: '${raw['ETag'] ?? ''}',
          container: '${raw['Container'] ?? ''}',
          videoCodec: vCodec,
          videoCodecTag: vCodecTag,
          videoProfile: vProfile,
          videoLevel: vLevel,
          bitDepth: bitDepth,
          videoRange: videoRange,
          frameRate: frameRate,
          pixelFormat: pixelFormat,
          audioCodec: aCodec,
          audioChannels: aChannels,
          audioBitrateBps: aBitrate,
          audioSampleRate: aSampleRate,
        );
      }
    } catch (_) {}
    return const PlaybackDetail();
  }

  /// 服务端是否支持转码（兼容旧调用）。
  Future<bool> supportsTranscode(String itemId) async {
    return (await playbackDetail(itemId)).canTranscode;
  }

  /// 把服务端返回的相对地址补成绝对地址；本身是绝对地址或为空时原样返回。
  String _absoluteUrl(String raw) {
    final value = raw.trim();
    if (value.isEmpty) return '';
    if (value.startsWith('http://') || value.startsWith('https://')) return value;
    return '$_root${value.startsWith('/') ? '' : '/'}$value';
  }

  /// 按码率生成一个转码流地址（分辨率由服务端按码率自行决定）。
  ///
  /// Jellyfin 的视频转码端点**不读 `MaxStreamingBitrate`**，只认 `videoBitRate` /
  /// `audioBitRate`（audio 端点才用 maxStreamingBitrate）。早先只传 MaxStreamingBitrate，
  /// 服务端会按源文件码率转码，于是「切换码率无效」；同时缺 MediaSourceId / Tag
  /// 会让服务端直接 404，表现为「无法读取视频文件」。
  ///
  /// 这里优先复用服务端 PlaybackInfo 给的 [transcodingUrl]（它自带 Tag、
  /// TranscodeReasons 等服务端才有的参数），只覆盖编码与码率；
  /// 服务端没给地址时才按转码端点自行拼装。
  Uri transcodeUri(
    String itemId,
    TranscodeProfile profile, {
    String transcodingUrl = '',
    String mediaSourceId = '',
    String playSessionId = '',
    String tag = '',
  }) {
    // 强制转成 H.264/AAC：模拟器只稳解这套组合，避免转码后仍是 HEVC 等解不了的编码。
    // 音频按 192 kbps 固定预留，其余给视频，两者之和即档位码率。
    const audioBitrate = 192000;
    final videoBitrate = profile.bitrate > audioBitrate ? profile.bitrate - audioBitrate : profile.bitrate;
    final forced = <String, String>{
      'VideoCodec': 'h264',
      'AudioCodec': 'aac',
      // 视频端点只认这两个；MaxStreamingBitrate 一并带上兼容 Emby 与旧版 Jellyfin。
      'videoBitRate': '$videoBitrate',
      'audioBitRate': '$audioBitrate',
      'MaxStreamingBitrate': '${profile.bitrate}',
    };
    if (transcodingUrl.isNotEmpty) {
      final base = Uri.parse(transcodingUrl);
      return base.replace(queryParameters: {
        ...base.queryParameters,
        'api_key': apiKey,
        ...forced,
      });
    }
    // 服务端没给转码地址时走标准转码端点。MediaSourceId / PlaySessionId / Tag
    // 缺失会让服务端拒绝转码或退回原始流，所以尽量带上。
    return _uri('/Videos/$itemId/master.m3u8', {
      ...forced,
      if (mediaSourceId.isNotEmpty) 'MediaSourceId': mediaSourceId,
      if (playSessionId.isNotEmpty) 'PlaySessionId': playSessionId,
      if (tag.isNotEmpty) 'Tag': tag,
      'TranscodingProtocol': 'hls',
      'SegmentContainer': 'ts',
      'MinSegments': '2',
      'BreakOnNonKeyFrames': 'true',
      'RequireAvc': 'false',
    });
  }

  /// 转码流需要的请求头。
  ///
  /// Jellyfin 12.x 起 `api_key` 查询参数在部分接口已被禁用，必须带
  /// `Authorization: MediaBrowser Token="..."` 才能取到分片。
  Map<String, String> get streamHeaders => authHeaders(apiKey);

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
