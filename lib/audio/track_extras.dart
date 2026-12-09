import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../dsm/dsm_service.dart';
import '../dsm/models.dart';
import 'metadata_reader.dart';

/// 一首曲目的附加信息：封面与歌词。
///
/// 与 [MusicController] 解耦：这里只负责「从来源把数据读出来」，
/// 由控制器决定何时发布到通知栏 / 悬浮条。
class TrackExtras {
  final String? coverUrl;
  final Uint8List? coverBytes;
  final String? lyrics;

  const TrackExtras({this.coverUrl, this.coverBytes, this.lyrics});

  bool get isEmpty => coverUrl == null && coverBytes == null && lyrics == null;
}

/// 从曲目来源读取封面与歌词。
///
/// 这是从原播放页 `_loadExtras` 抽出的纯数据层逻辑，不依赖 BuildContext，
/// 因此通知栏 / 悬浮条切歌时也能调用。
class TrackExtrasResolver {
  final DsmService? service;
  final Map<String, String> headers;

  const TrackExtrasResolver({required this.service, required this.headers});

  /// 只读取封面（内嵌优先，其次同目录 cover 图片），供列表缩略图懒加载使用。
  ///
  /// 与 [resolve] 的区别：不读歌词文本，避免列表滚动时为每个条目多发一个 .lrc 请求。
  Future<TrackExtras> resolveCover(FileEntry entry) async {
    if (entry.coverUrl.isNotEmpty) {
      return TrackExtras(coverUrl: entry.coverUrl);
    }
    final svc = service;
    if (svc == null || !entry.path.startsWith('/')) return const TrackExtras();

    final embedded = await AudioMetadataReader.read(
      uri: svc.downloadUri(entry.path, open: true),
      headers: headers,
      extension: entry.extension,
    );
    if (embedded.cover != null) {
      return TrackExtras(coverBytes: embedded.cover);
    }

    // 没有内嵌封面时退回同目录的 cover/folder/封面 图片。
    final slash = entry.path.lastIndexOf('/');
    if (slash <= 0) return const TrackExtras();
    final dir = entry.path.substring(0, slash);
    try {
      for (final f in await svc.files(dir)) {
        if (f.isDir) continue;
        final lower = f.name.toLowerCase();
        if ((lower.startsWith('cover') || lower.startsWith('folder') || lower.contains('封面')) &&
            const ['jpg', 'jpeg', 'png', 'webp'].contains(f.extension)) {
          return TrackExtras(coverUrl: svc.downloadUri(f.path, open: true).toString());
        }
      }
    } catch (_) {}
    return const TrackExtras();
  }

  Future<TrackExtras> resolve(FileEntry entry) async {
    // 外部来源（Navidrome）自带封面地址：直接用，不必读文件头 / 扫目录。
    if (entry.coverUrl.isNotEmpty) {
      return TrackExtras(coverUrl: entry.coverUrl);
    }
    // 其余来源需要 DSM 文件路径。
    final svc = service;
    if (svc == null || !entry.path.startsWith('/')) return const TrackExtras();

    // 1. 读文件头里的内嵌封面 / 歌词（HTTP Range 前 2MB）。
    final embedded = await AudioMetadataReader.read(
      uri: svc.downloadUri(entry.path, open: true),
      headers: headers,
      extension: entry.extension,
    );
    String? lyrics = embedded.lyrics;
    Uint8List? coverBytes = embedded.cover;

    // 内嵌都拿到了就不用扫目录。
    if (lyrics != null && coverBytes != null) {
      return TrackExtras(coverBytes: coverBytes, lyrics: lyrics);
    }

    // 2. 同目录的 cover/folder 图片与同名 .lrc 作为补充。
    final slash = entry.path.lastIndexOf('/');
    if (slash <= 0) {
      return TrackExtras(coverBytes: coverBytes, lyrics: lyrics);
    }
    final dir = entry.path.substring(0, slash);
    final base = entry.name.contains('.')
        ? entry.name.substring(0, entry.name.lastIndexOf('.'))
        : entry.name;
    try {
      final siblings = await svc.files(dir);
      String? coverPath;
      String? lyricsPath;
      for (final f in siblings) {
        if (f.isDir) continue;
        final lower = f.name.toLowerCase();
        if (coverBytes == null && coverPath == null &&
            (lower.startsWith('cover') || lower.startsWith('folder') || lower.contains('封面')) &&
            const ['jpg', 'jpeg', 'png', 'webp'].contains(f.extension)) {
          coverPath = f.path;
        }
        if (lyrics == null && lyricsPath == null &&
            lower.endsWith('.lrc') &&
            (lower.startsWith(base.toLowerCase()) || lower == 'lyrics.lrc')) {
          lyricsPath = f.path;
        }
      }
      final coverUrl = (coverBytes == null && coverPath != null)
          ? svc.downloadUri(coverPath, open: true).toString()
          : null;
      final fileLyrics = (lyrics == null && lyricsPath != null)
          ? await _readText(svc, lyricsPath)
          : null;
      return TrackExtras(
        coverUrl: coverUrl,
        coverBytes: coverBytes,
        lyrics: lyrics ?? fileLyrics,
      );
    } catch (_) {
      return TrackExtras(coverBytes: coverBytes, lyrics: lyrics);
    }
  }

  Future<String?> _readText(DsmService svc, String path) async {
    try {
      final uri = svc.downloadUri(path, open: true);
      final response = await http.get(uri, headers: headers);
      if (response.statusCode >= 400) return null;
      return utf8.decode(response.bodyBytes, allowMalformed: true);
    } catch (_) {
      return null;
    }
  }
}
