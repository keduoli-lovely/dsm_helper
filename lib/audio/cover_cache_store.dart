import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

/// 音乐列表封面缩略图的磁盘缓存。
///
/// DSM 曲目的封面嵌在音频文件头里，读取要发 Range 请求下载前 2MB，
/// 逐首读既慢又占带宽。这里把读到的封面字节按曲目路径落盘，
/// 应用重启后直接读本地文件，避免重复下载与由此带来的列表卡顿。
class CoverCacheStore {
  CoverCacheStore._();
  static final CoverCacheStore instance = CoverCacheStore._();

  Directory? _dir;

  Future<Directory> _ensureDir() async {
    final cached = _dir;
    final Directory dir;
    if (cached != null) {
      dir = cached;
    } else {
      final base = await getApplicationDocumentsDirectory();
      dir = Directory('${base.path}${Platform.pathSeparator}cover_cache');
      _dir = dir;
    }
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// 用路径哈希做文件名，避免路径里的斜杠、中文等非法字符。
  String _fileName(String key) => 'c_${key.hashCode.abs().toRadixString(16)}.jpg';

  Future<Uint8List?> read(String key) async {
    try {
      final file = File('${(await _ensureDir()).path}${Platform.pathSeparator}${_fileName(key)}');
      if (!await file.exists()) return null;
      return await file.readAsBytes();
    } catch (_) {
      return null;
    }
  }

  Future<void> write(String key, Uint8List bytes) async {
    try {
      final file = File('${(await _ensureDir()).path}${Platform.pathSeparator}${_fileName(key)}');
      await file.writeAsBytes(bytes, flush: true);
    } catch (_) {
      // 缓存写入失败不影响列表显示，下次再读。
    }
  }
}
