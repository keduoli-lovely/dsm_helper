import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// 从音频文件头部读取内嵌的歌词与封面。
///
/// 主流格式的元信息都在文件头几 MB 内，因此用 HTTP Range 只读前 2MB，
/// 避免为了一段歌词把整首歌（可能上百 MB）下载下来。
/// - MP3: ID3v2 的 USLT（歌词）/ APIC（封面）
/// - FLAC: Vorbis Comment 的 LYRICS/UNSYNCEDLYRICS + PICTURE 块
/// - M4A/MP4: ilst 的 ©lyr（歌词）/ covr（封面）
class EmbeddedMetadata {
  final String? lyrics;
  final Uint8List? cover;
  final String? coverMime;

  const EmbeddedMetadata({this.lyrics, this.cover, this.coverMime});

  bool get isEmpty => lyrics == null && cover == null;
}

class AudioMetadataReader {
  AudioMetadataReader._();

  /// 最多读取的头部字节数（2MB）。
  static const _maxBytes = 2 * 1024 * 1024;

  static Future<EmbeddedMetadata> read({
    required Uri uri,
    Map<String, String> headers = const {},
    required String extension,
  }) async {
    try {
      final request = http.Request('GET', uri);
      request.headers.addAll(headers);
      request.headers['Range'] = 'bytes=0-$_maxBytes';
      final response = await request.send();
      // 206 Partial Content 理想；部分服务端忽略 Range 返回 200，下面仍只取前 2MB。
      if (response.statusCode >= 400) return const EmbeddedMetadata();
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.stream) {
        builder.add(chunk);
        if (builder.length >= _maxBytes) break;
      }
      final bytes = builder.takeBytes();
      if (bytes.isEmpty) return const EmbeddedMetadata();

      switch (extension.toLowerCase()) {
        case 'mp3':
          return _readMp3(bytes);
        case 'flac':
          return _readFlac(bytes);
        case 'm4a':
        case 'mp4':
        case 'aac':
          return _readM4a(bytes);
        default:
          return const EmbeddedMetadata();
      }
    } catch (_) {
      return const EmbeddedMetadata();
    }
  }

  // ---------------------------------------------------------------------------
  // 通用解码
  // ---------------------------------------------------------------------------

  static String _decodeText(Uint8List data, int encoding) {
    try {
      switch (encoding) {
        case 0: // ISO-8859-1
          return latin1.decode(data);
        case 1: // UTF-16 with BOM
          if (data.length >= 2 && data[0] == 0xFF && data[1] == 0xFE) {
            return _decodeUtf16(data.sublist(2), Endian.little);
          }
          if (data.length >= 2 && data[0] == 0xFE && data[1] == 0xFF) {
            return _decodeUtf16(data.sublist(2), Endian.big);
          }
          return utf8.decode(data, allowMalformed: true);
        case 2: // UTF-16BE without BOM
          return _decodeUtf16(data, Endian.big);
        case 3: // UTF-8
        default:
          return utf8.decode(data, allowMalformed: true);
      }
    } catch (_) {
      return '';
    }
  }

  /// Dart 的 dart:convert 没有 utf16 解码器，这里手动实现。
  static String _decodeUtf16(Uint8List data, Endian endian) {
    const replacement = 0xFFFD;
    final units = <int>[];
    for (var i = 0; i + 1 < data.length; i += 2) {
      units.add(endian == Endian.little ? (data[i] | (data[i + 1] << 8)) : ((data[i] << 8) | data[i + 1]));
    }
    try {
      return String.fromCharCodes(units.where((u) => u != 0 && u != replacement));
    } catch (_) {
      return '';
    }
  }

  /// 找到以 0 结尾的字符串，返回 [内容, 结束下标]。
  static List<dynamic> _readTerminated(Uint8List data, int start, int encoding) {
    final unit = (encoding == 1 || encoding == 2) ? 2 : 1;
    var i = start;
    while (i + unit <= data.length) {
      bool isEnd;
      if (unit == 2) {
        isEnd = data[i] == 0 && data[i + 1] == 0;
      } else {
        isEnd = data[i] == 0;
      }
      if (isEnd) {
        return [_decodeText(Uint8List.sublistView(data, start, i), encoding), i + unit];
      }
      i += unit;
    }
    return [_decodeText(Uint8List.sublistView(data, start), encoding), data.length];
  }

  static int _synchsafe(List<int> b, int off) =>
      ((b[off] & 0x7F) << 21) | ((b[off + 1] & 0x7F) << 14) | ((b[off + 2] & 0x7F) << 7) | (b[off + 3] & 0x7F);

  static int _be32(Uint8List b, int off) =>
      (b[off] << 24) | (b[off + 1] << 16) | (b[off + 2] << 8) | b[off + 3];

  static int _le32(Uint8List b, int off) =>
      b[off] | (b[off + 1] << 8) | (b[off + 2] << 16) | (b[off + 3] << 24);

  // ---------------------------------------------------------------------------
  // MP3 / ID3v2
  // ---------------------------------------------------------------------------

  static EmbeddedMetadata _readMp3(Uint8List d) {
    if (d.length < 10 || d[0] != 0x49 || d[1] != 0x44 || d[2] != 0x33) {
      return const EmbeddedMetadata();
    }
    final major = d[3];
    final tagSize = _synchsafe(d, 6);
    var pos = 10;
    final end = d.length < 10 + tagSize ? d.length : 10 + tagSize;
    String? lyrics;
    Uint8List? cover;
    String? mime;

    while (pos + 10 <= end) {
      final id = String.fromCharCodes(Uint8List.sublistView(d, pos, pos + 4));
      if (id.codeUnits.any((c) => c == 0)) break;
      final frameSize = major == 4 ? _synchsafe(d, pos + 4) : _be32(d, pos + 4);
      if (frameSize <= 0 || pos + 10 + frameSize > d.length) break;
      final body = Uint8List.sublistView(d, pos + 10, pos + 10 + frameSize);

      if (id == 'USLT' && lyrics == null && body.isNotEmpty) {
        final encoding = body[0];
        // encoding(1) + language(3) + description(null-terminated) + lyrics
        final descResult = _readTerminated(body, 4, encoding);
        final lyricsStart = descResult[1] as int;
        lyrics = _decodeText(Uint8List.sublistView(body, lyricsStart), encoding);
      } else if (id == 'APIC' && cover == null && body.isNotEmpty) {
        final encoding = body[0];
        final mimeResult = _readTerminated(body, 1, 0); // MIME 固定 latin1
        final mimeEnd = mimeResult[1] as int;
        mime = mimeResult[0] as String;
        // picture type(1) + description(null-terminated) → 图片数据起点
        final descResult = _readTerminated(body, mimeEnd + 1, encoding);
        final imageStart = descResult[1] as int;
        if (imageStart < body.length) {
          cover = Uint8List.fromList(Uint8List.sublistView(body, imageStart));
        }
      }
      pos += 10 + frameSize;
    }
    return EmbeddedMetadata(lyrics: lyrics, cover: cover, coverMime: mime);
  }

  // ---------------------------------------------------------------------------
  // FLAC / Vorbis Comment（参考 CSDN 文章的解析思路）
  // ---------------------------------------------------------------------------

  static EmbeddedMetadata _readFlac(Uint8List d) {
    // "fLaC"
    if (d.length < 4 || d[0] != 0x66 || d[1] != 0x4C || d[2] != 0x61 || d[3] != 0x43) {
      return const EmbeddedMetadata();
    }
    var pos = 4;
    String? lyrics;
    Uint8List? cover;
    String? mime;

    while (pos + 4 <= d.length) {
      final header = d[pos];
      final last = (header & 0x80) != 0;
      final type = header & 0x7F;
      final blockLen = (d[pos + 1] << 16) | (d[pos + 2] << 8) | d[pos + 3];
      final start = pos + 4;
      if (start + blockLen > d.length) break;

      if (type == 4 && lyrics == null) {
        // VORBIS_COMMENT: vendorLength(4 LE) + vendor + count(4 LE) + 每项
        var p = start;
        final vendorLen = _le32(d, p);
        p += 4 + vendorLen;
        if (p + 4 > d.length) break;
        final count = _le32(d, p);
        p += 4;
        for (var i = 0; i < count && p + 4 <= d.length; i++) {
          final len = _le32(d, p);
          p += 4;
          if (p + len > d.length) break;
          final field = utf8.decode(Uint8List.sublistView(d, p, p + len), allowMalformed: true);
          p += len;
          final eq = field.indexOf('=');
          if (eq <= 0) continue;
          final key = field.substring(0, eq).toUpperCase();
          final value = field.substring(eq + 1);
          // 常见内嵌歌词字段名：LYRICS / UNSYNCEDLYRICS / LYRIC
          if (key == 'LYRICS' || key == 'UNSYNCEDLYRICS' || key == 'LYRIC') {
            lyrics = value;
            break;
          }
        }
      } else if (type == 6 && cover == null) {
        // PICTURE: type(4 BE) + mimeLen(4 BE) + mime + descLen(4 BE) + desc
        //          + width/height/depth/colors(16) + imageLen(4 BE) + image
        var p = start;
        p += 4; // picture type
        final mimeLen = _be32(d, p);
        p += 4;
        if (p + mimeLen > d.length) break;
        mime = utf8.decode(Uint8List.sublistView(d, p, p + mimeLen), allowMalformed: true);
        p += mimeLen;
        final descLen = _be32(d, p);
        p += 4 + descLen + 16; // description + width/height/depth/colors
        if (p + 4 > d.length) break;
        final imageLen = _be32(d, p);
        p += 4;
        if (p + imageLen <= d.length) {
          cover = Uint8List.fromList(Uint8List.sublistView(d, p, p + imageLen));
        }
      }

      if (last) break;
      pos = start + blockLen;
    }
    return EmbeddedMetadata(lyrics: lyrics, cover: cover, coverMime: mime);
  }

  // ---------------------------------------------------------------------------
  // M4A / MP4 atoms
  // ---------------------------------------------------------------------------

  static EmbeddedMetadata _readM4a(Uint8List d) {
    // 找到 moov → udta → meta → ilst 的字节范围。
    final ilst = _findIlst(d);
    if (ilst == null) return const EmbeddedMetadata();
    final start = ilst[0];
    final end = ilst[1];
    String? lyrics;
    Uint8List? cover;
    String? mime;

    var p = start;
    while (p + 8 <= end) {
      final size = _be32(d, p);
      if (size < 8 || p + size > end) break;
      final type = String.fromCharCodes(Uint8List.sublistView(d, p + 4, p + 8));
      final atomStart = p + 8;
      final atomEnd = p + size;
      if (type == '\u00A9lyr' || type == 'lyr\u00A9') {
        // ©lyr：内部 data atom，头部 8 字节后是 flags/locale(8)，再是文本。
        final text = _readM4aData(d, atomStart, atomEnd);
        if (text != null) lyrics = utf8.decode(text, allowMalformed: true);
      } else if (type == 'covr') {
        final data = _readM4aData(d, atomStart, atomEnd);
        if (data != null && data.isNotEmpty) {
          cover = Uint8List.fromList(data);
          mime = 'image/jpeg'; // covr 通常为 jpeg/png，Image.memory 可自动识别。
        }
      }
      p += size;
    }
    return EmbeddedMetadata(lyrics: lyrics, cover: cover, coverMime: mime);
  }

  /// 返回 ilst 的 [数据区起点, 数据区终点]，找不到返回 null。
  static List<int>? _findIlst(Uint8List d) {
    List<int>? range;
    void walk(int start, int end, List<String> path) {
      if (range != null) return;
      var p = start;
      while (p + 8 <= end) {
        final size = _be32(d, p);
        if (size < 8 || p + size > end) break;
        final type = String.fromCharCodes(Uint8List.sublistView(d, p + 4, p + 8));
        final next = [...path, type];
        if (next.join('/') == 'moov/udta/meta/ilst') {
          range = [p + 8, p + size];
          return;
        }
        // meta 容器前有 4 字节 version/flags。
        if (type == 'meta' && p + 12 <= end) {
          walk(p + 12, p + size, next);
        } else if (const ['moov', 'udta'].contains(type)) {
          walk(p + 8, p + size, next);
        }
        p += size;
      }
    }
    walk(0, d.length, const []);
    return range;
  }

  /// 读取 ilst 子项内部的 data atom payload。
  static Uint8List? _readM4aData(Uint8List d, int start, int end) {
    var p = start;
    while (p + 8 <= end) {
      final size = _be32(d, p);
      if (size < 8 || p + size > end) break;
      final type = String.fromCharCodes(Uint8List.sublistView(d, p + 4, p + 8));
      if (type == 'data') {
        // data atom: size(4) + 'data'(4) + version/flags(4) + locale(4) + payload
        final payloadStart = p + 16;
        if (payloadStart < p + size) {
          return Uint8List.sublistView(d, payloadStart, p + size);
        }
      }
      p += size;
    }
    return null;
  }
}
