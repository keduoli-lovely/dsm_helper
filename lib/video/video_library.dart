import '../dsm/dsm_service.dart';
import '../dsm/models.dart';
import 'media_server_client.dart';

/// 一个「影视条目」：对应 NAS 上以影片名命名的那一级文件夹。
///
/// NAS 常见结构是「总文件夹 / 以视频名命名的子文件夹 / 视频 + 刮削封面 + nfo 详情」，
/// 一个条目下可以有多个视频（剧集多集、多版本、花絮）。视频主页按这个维度展示，
/// 而不是把所有视频文件平铺混在一起。
class VideoCollection {
  final String id;
  final String name;
  final String folderPath;

  /// 封面 URL：优先刮削海报（poster/folder/cover/同名图），否则回退到 DSM 视频缩略图。
  final String posterUrl;
  final String? posterPath;
  final String? backdropUrl;
  final String? nfoPath;
  final List<VideoItem> videos;
  final DateTime? takenAt;
  final String? year;
  final String? overview;

  /// 是否找到了刮削封面（false 表示用的是视频缩略图 / 需要截帧）。
  final bool hasScrapedPoster;

  const VideoCollection({
    required this.id,
    required this.name,
    required this.folderPath,
    this.posterUrl = '',
    this.posterPath,
    this.backdropUrl,
    this.nfoPath,
    required this.videos,
    this.takenAt,
    this.year,
    this.overview,
    this.hasScrapedPoster = false,
  });

  int get videoCount => videos.length;
  VideoItem get primary => videos.first;
  bool get hasPoster => posterUrl.isNotEmpty;

  String get subtitle {
    if (videoCount > 1) return '$videoCount 个视频';
    if (year != null && year!.isNotEmpty) return year!;
    return '1 个视频';
  }

  VideoCollection copyWith({
    String? name,
    String? year,
    String? overview,
    String? posterUrl,
  }) =>
      VideoCollection(
        id: id,
        name: name ?? this.name,
        folderPath: folderPath,
        posterUrl: posterUrl ?? this.posterUrl,
        posterPath: posterPath,
        backdropUrl: backdropUrl,
        nfoPath: nfoPath,
        videos: videos,
        takenAt: takenAt,
        year: year ?? this.year,
        overview: overview ?? this.overview,
        hasScrapedPoster: hasScrapedPoster,
      );

  /// Emby / Jellyfin 返回的单个影片包装成同一模型，让 UI 只维护一套渲染逻辑。
  factory VideoCollection.fromSingle(VideoItem item) => VideoCollection(
        id: item.id.isEmpty ? item.path : item.id,
        name: item.name,
        folderPath: '',
        posterUrl: item.imageUrl,
        videos: [item],
        takenAt: item.takenAt,
        hasScrapedPoster: item.imageUrl.isNotEmpty,
      );
}

// ---------------------------------------------------------------------------
// 可单独测试的纯函数
// ---------------------------------------------------------------------------

String normalizeRoot(String root) {
  final r = root.trim().replaceAll(RegExp(r'/+$'), '');
  return r.isEmpty ? '/' : r;
}

String basename(String path) {
  final p = path.replaceAll(RegExp(r'/+$'), '');
  final i = p.lastIndexOf('/');
  return i < 0 ? p : p.substring(i + 1);
}

String parentOf(String path) {
  final i = path.lastIndexOf('/');
  return i <= 0 ? '/' : path.substring(0, i);
}

String stem(String name) {
  final i = name.lastIndexOf('.');
  return i <= 0 ? name : name.substring(0, i);
}

/// 从文件名 / 文件夹名里提取发行年份。
/// 排除「1920x802」这类分辨率（1920 后面跟 x 时不是年份）。
String? extractYear(String raw) {
  final match = RegExp(r'(?<!\d)(19\d{2}|20\d{2})(?![\dxX])').firstMatch(raw);
  return match?.group(1);
}

/// 把 NAS 常见的「The.Matrix.1999.1080p.BluRay.x264-GROUP」清理成可读片名。
String cleanMediaTitle(String raw) {
  var s = raw.trim();
  s = s.replaceFirst(
    RegExp(r'\.(mp4|mkv|avi|mov|wmv|flv|webm|m4v|ts|rmvb|3gp|mpg|mpeg|iso|strm)$', caseSensitive: false),
    '',
  );
  // 常见的点号 / 下划线分隔改成空格。
  s = s.replaceAll(RegExp(r'[._]+'), ' ');
  // 「1920x802」这类分辨率不是年份，也不是片名的一部分。
  s = s.replaceAll(RegExp(r'\b\d{3,4}x\d{3,4}\b', caseSensitive: false), ' ');
  // 英文压制 / 来源 / 编码标记。
  s = s.replaceAll(
    RegExp(
      r'\b(2160p|1080p|720p|480p|4k|8k|hdr10\+?|hdr|sdr|dolby|vision|bluray|blu-ray|bdrip|brrip|dvdrip|hdtv|web-?dl|webrip|remux|h264|h265|x264|x265|hevc|avc|aac|ac3|eac3|dts|ddp|flac|truehd|10bit|8bit|proper|repack|extended|unrated|theatrical|multi|dual|chs|cht|cn|eng|remastered|imax)\b',
      caseSensitive: false,
    ),
    ' ',
  );
  // 中文标记（\b 对中文无效，单独处理）。
  s = s.replaceAll(
    RegExp(r'(内封|外挂|字幕|国语|粤语|中字|高清|蓝光|压制|无水印|修复版|完整版|全集|简繁|双语)'),
    ' ',
  );
  // 清理被技术标记掏空的方括号 / 圆括号（但保留「(2010)」这类含内容的括号）。
  s = s.replaceAll(RegExp(r'[\[\(][\s\-–—,]*[\]\)]'), ' ');
  // 注意：不能删掉尾部的 ')' / ']'，NAS 上「Inception (2010)」这类文件夹名很常见。
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  s = s.replaceAll(RegExp(r'^[\s\-–—]+|[\s\-–—]+$'), '');
  return s.isEmpty ? raw.trim() : s;
}

/// 季 / 分卷目录：这类目录应上提到剧集名那一层，避免每季一张卡片。
bool isSeasonFolder(String name) {
  final n = name.toLowerCase().trim().replaceAll(RegExp(r'\s+'), ' ');
  return RegExp(r'^(season\s*\d+|s\d{1,2}|specials?|extras?|disc\s*\d+|cd\d+|第\s*\d+\s*季|卷\s*\d+)$').hasMatch(n);
}

/// 扁平目录里按文件名归并的分组键分隔符（不会出现在真实路径里）。
const String kFlatGroupSeparator = '\u0000';

/// 从文件名里剥掉「集数标记」，得到同一系列共用的主名。
///
/// NAS 上把所有视频平铺在一个文件夹时（没有按影片名建子文件夹），
/// 「世界最强的魔女，就此开始 S01E09.mkv」和「S01E10.mkv」应该归成一张卡片，
/// 而不是每个文件一张。剥掉集数后剩下的就是系列主名。
String? seriesKeyOf(String fileName) {
  var s = stem(fileName);
  // S01E09 / s1e9 / S01.E09 / S01-E09
  s = s.replaceAll(RegExp(r'[\s._-]*[sS]\d{1,2}[\s._-]*[eE]\d{1,3}\b'), '');
  // 1x09 这类季集写法
  s = s.replaceAll(RegExp(r'[\s._-]+\d{1,2}[xX]\d{1,3}\b'), '');
  // 第09集 / 第 9 话 / 第9话
  s = s.replaceAll(RegExp(r'第\s*\d+\s*[集话话期]'), '');
  // E09 / EP09 / EP.09 单独出现（前面有分隔符）
  s = s.replaceAll(RegExp(r'[\s._-]+(?:EP?\.?\s*)?\d{1,3}\s*$', caseSensitive: false), '');
  // 尾部纯数字序号，如「片名 09」「片名-09」
  s = s.replaceAll(RegExp(r'[\s._-]+\d{1,3}\s*$'), '');
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  s = s.replaceAll(RegExp(r'^[\s\-–—_]+|[\s\-–—_]+$'), '');
  if (s.isEmpty) return null;
  // 整个文件名本身就是一个集数标记（如「E09.mkv」「第09话.mkv」）：
  // 剥不出片名，交给调用方各自成条目，避免把不同剧集的错误聚在一起。
  if (RegExp(r'^(?:[sS]\d{1,2}[\s._-]*)?[eE][pP]?\.?\s*\d{1,3}$').hasMatch(s)) return null;
  if (RegExp(r'^\d{1,2}[xX]\d{1,3}$').hasMatch(s)) return null;
  if (RegExp(r'^第\s*\d+\s*[集话话期]$').hasMatch(s)) return null;
  return s;
}

/// 计算一个视频归属的「条目 key」。
///
/// 归并规则：**同一目录内**，文件名只有集数不同的视频归成一张卡片
/// （如「S04E05」与「S04E15」）；其余情况以「视频上一级文件夹」为条目。
///
/// - 视频直接位于所选根目录时：按「目录 + 系列名」归并，否则不同电影会挤在一起。
/// - 位于子文件夹时：同样按「目录 + 系列名」归并——一个文件夹里放了整季多集时，
///   早先按文件夹分组会把每集都拆成独立条目（用户看到的「29 个文件夹各 1 个视频」）。
/// - Season / Disc 之类目录：上提到剧集名那一层，让整部剧聚合成一张卡片。
///
/// 剥不出系列主名（整个文件名就是集数，如「E09.mkv」）时退回按目录分组，
/// 避免把不同剧集错聚在一起。
String groupKeyFor(String videoPath, String root) {
  final r = normalizeRoot(root);
  final parent = parentOf(videoPath);
  // Season / Disc 目录：上提到剧集名那一层。
  if (isSeasonFolder(basename(parent))) {
    final grand = parentOf(parent);
    if (grand != r && grand != '/') return grand;
  }
  // 同一目录内按系列主名归并；剥不出主名时以该目录为条目。
  final series = seriesKeyOf(basename(videoPath));
  if (series == null) return parent;
  return '$parent$kFlatGroupSeparator$series';
}

/// 分组键是否为「扁平目录按文件名归并」得到的（而非某个真实文件夹路径）。
bool isFlatGroupKey(String key) => key.contains(kFlatGroupSeparator);

/// 扁平分组键里的目录部分与系列主名。
(String dir, String series) splitFlatGroupKey(String key) {
  final i = key.indexOf(kFlatGroupSeparator);
  if (i < 0) return (key, basename(key));
  return (key.substring(0, i), key.substring(i + kFlatGroupSeparator.length));
}

/// 刮削封面的优先级分数；<= 0 表示不适合做封面。
int posterScore(String fileName, Set<String> videoStems) {
  final s = stem(fileName).toLowerCase().trim();
  if (RegExp(r'(logo|banner|clearart|clearlogo|disc|cdart|icon|characterart|spinner)', caseSensitive: false).hasMatch(s)) {
    return -1;
  }
  if (s == 'poster' || s == 'posters' || s == 'poster-1') return 100;
  if (const {'folder', 'cover', 'movie', 'default', 'front', 'poster2'}.contains(s)) return 90;
  if (s.endsWith('-poster') || s.endsWith('_poster') || s.endsWith('.poster')) return 85;
  if (videoStems.contains(s)) return 80;
  if (s == 'fanart' || s == 'backdrop' || s == 'background' || s.endsWith('-fanart')) return 40;
  if (s == 'thumb' || s == 'landscape') return 30;
  return 10;
}

FileEntry? pickPoster(List<FileEntry> images, List<FileEntry> videos) {
  if (images.isEmpty) return null;
  final stems = videos.map((v) => stem(v.name).toLowerCase()).toSet();
  FileEntry? best;
  var bestScore = 0;
  for (final image in images) {
    final score = posterScore(image.name, stems);
    if (score > bestScore) {
      bestScore = score;
      best = image;
    }
  }
  return best;
}

FileEntry? pickBackdrop(List<FileEntry> images) {
  for (final image in images) {
    final s = stem(image.name).toLowerCase();
    if (s == 'fanart' || s == 'backdrop' || s == 'background' || s.endsWith('-fanart')) return image;
  }
  return null;
}

FileEntry? pickNfo(List<FileEntry> nfos, String folderName, List<FileEntry> videos) {
  if (nfos.isEmpty) return null;
  final wanted = <String>{
    'movie',
    'tvshow',
    'season',
    folderName.toLowerCase(),
    ...videos.map((v) => stem(v.name).toLowerCase()),
  };
  for (final nfo in nfos) {
    if (wanted.contains(stem(nfo.name).toLowerCase())) return nfo;
  }
  return nfos.first;
}

/// 刮削 nfo 里的关键信息（只做轻量正则解析，不引入 xml 依赖）。
class NfoInfo {
  final String? title;
  final String? year;
  final String? plot;
  const NfoInfo({this.title, this.year, this.plot});

  bool get isEmpty => (title == null || title!.isEmpty) && (year == null || year!.isEmpty) && (plot == null || plot!.isEmpty);
}

NfoInfo parseNfo(String text) {
  String? pick(List<String> tags) {
    for (final tag in tags) {
      final match = RegExp('<$tag\\b[^>]*>([\\s\\S]*?)</$tag>', caseSensitive: false).firstMatch(text);
      if (match == null) continue;
      var value = match.group(1) ?? '';
      value = value.replaceAll(RegExp(r'<!\[CDATA\[|\]\]>'), '');
      value = value.replaceAll(RegExp(r'<[^>]+>'), ' ');
      value = value.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (value.isNotEmpty) return value;
    }
    return null;
  }

  return NfoInfo(
    title: pick(const ['originaltitle', 'title', 'name', 'sorttitle']),
    year: pick(const ['year', 'premiered', 'releasedate']),
    plot: pick(const ['plot', 'outline', 'description', 'tagline']),
  );
}

/// 自然排序：让 S01E2 排在 S01E10 前面。
String naturalKey(String s) => s.toLowerCase().replaceAllMapped(
      RegExp(r'\d+'),
      (m) => m.group(0)!.padLeft(8, '0'),
    );

int naturalCompare(String a, String b) => naturalKey(a).compareTo(naturalKey(b));

// ---------------------------------------------------------------------------
// 扫描器
// ---------------------------------------------------------------------------

class _Group {
  final String key;
  final List<FileEntry> videos = [];
  _Group(this.key);
}

bool skipVideoDir(String name) {
  final n = name.toLowerCase();
  if (n.startsWith('@') || n.startsWith('#') || n.startsWith('.')) return true;
  const skip = {
    'extrafanart',
    'extrathumbs',
    'thumbs',
    'thumbnails',
    'thumbnail',
    'metadata',
    'sub',
    'subs',
    'subtitle',
    'subtitles',
    'backup',
    'backups',
    'tmp',
    'temp',
    'recycle',
    'lost+found',
    'sample',
    'samples',
    'encoded-video',
    'model-cache',
  };
  return skip.contains(n);
}

/// 从用户选择的总目录向下递归查找视频，并聚合成 [VideoCollection]。
///
/// 采用 BFS，边扫边通过 [onProgress] 把已完成的条目推给 UI，避免大目录长时间空白。
class VideoLibraryScanner {
  final DsmService service;
  const VideoLibraryScanner(this.service);

  Future<List<VideoCollection>> scan(
    String root, {
    void Function(List<VideoCollection> partial, int scannedDirs)? onProgress,
    bool Function()? isCancelled,
    int maxDirs = 400,
    int maxEntries = 12000,
  }) async {
    final r = normalizeRoot(root);
    if (r.isEmpty) return const [];

    final queue = <String>[r];
    final visited = <String>{};
    final groups = <String, _Group>{};
    // 每个目录的刮削附件按目录路径留存，季目录上提到剧集名后仍能取到正确封面。
    final dirImages = <String, List<FileEntry>>{};
    final dirNfos = <String, List<FileEntry>>{};
    var scannedDirs = 0;
    var entriesSeen = 0;
    var lastGroupCount = -1;

    while (queue.isNotEmpty && scannedDirs < maxDirs && entriesSeen < maxEntries) {
      if (isCancelled?.call() == true) break;
      final dir = queue.removeAt(0);
      if (!visited.add(dir)) continue;

      List<FileEntry> entries;
      try {
        entries = await service.files(dir);
      } catch (_) {
        continue;
      }
      scannedDirs++;
      entriesSeen += entries.length;

      final videos = <FileEntry>[];
      final images = <FileEntry>[];
      final nfos = <FileEntry>[];
      final subDirs = <String>[];
      for (final e in entries) {
        if (e.isDir) {
          if (!skipVideoDir(e.name)) subDirs.add(e.path);
          continue;
        }
        switch (e.kind) {
          case FileKind.video:
            videos.add(e);
            break;
          case FileKind.image:
            images.add(e);
            break;
          default:
            if (e.extension == 'nfo') nfos.add(e);
        }
      }
      queue.addAll(subDirs);
      if (images.isNotEmpty) dirImages[dir] = images;
      if (nfos.isNotEmpty) dirNfos[dir] = nfos;

      if (videos.isEmpty) continue;
      final byKey = <String, List<FileEntry>>{};
      for (final v in videos) {
        byKey.putIfAbsent(groupKeyFor(v.path, r), () => []).add(v);
      }
      for (final entry in byKey.entries) {
        final group = groups.putIfAbsent(entry.key, () => _Group(entry.key));
        group.videos.addAll(entry.value);
      }
      // 只有条目数量变化时才重建 / 推送，避免大剧集库反复构造整个列表。
      if (groups.length != lastGroupCount) {
        lastGroupCount = groups.length;
        onProgress?.call(_buildCollections(groups, dirImages, dirNfos), scannedDirs);
      }
    }

    return _buildCollections(groups, dirImages, dirNfos);
  }

  /// 把分组结果转换成 UI 直接可用的条目列表。
  List<VideoCollection> _buildCollections(
    Map<String, _Group> groups,
    Map<String, List<FileEntry>> dirImages,
    Map<String, List<FileEntry>> dirNfos,
  ) {
    final result = <VideoCollection>[];
    for (final group in groups.values) {
      final vids = [...group.videos]..sort((a, b) => naturalCompare(a.name, b.name));
      if (vids.isEmpty) continue;
      // 归并键带目录前缀时是「同目录按系列名归并」，此时条目名取系列主名，
      // 刮削附件仍从该目录取（同一目录里的封面 / nfo 对整组都适用）。
      final flat = isFlatGroupKey(group.key);
      final sidecarDir = flat ? splitFlatGroupKey(group.key).$1 : group.key;
      final sidecarImages = dirImages[sidecarDir] ?? const <FileEntry>[];
      final sidecarNfos = dirNfos[sidecarDir] ?? const <FileEntry>[];

      final rawName = flat ? splitFlatGroupKey(group.key).$2 : basename(group.key);
      final title = cleanMediaTitle(rawName);
      final year = extractYear(rawName);
      final poster = pickPoster(sidecarImages, vids);
      final backdrop = pickBackdrop(sidecarImages);
      final nfo = sidecarNfos.isEmpty ? null : pickNfo(sidecarNfos, rawName, vids);

      // 封面优先级：同文件夹内的图片（刮削海报 / 同名图）> 视频截图 > 默认占位。
      // 两者都拿不到时 posterUrl 留空，UI 会回落到截帧与占位图标。
      final posterUrl = poster != null
          ? (service.thumbnailUri(poster.path, size: 'large')?.toString() ?? '')
          : '';
      final backdropUrl = backdrop == null ? null : service.thumbnailUri(backdrop.path, size: 'large')?.toString();

      final items = vids
          .map((f) => VideoItem(
                id: f.path,
                name: cleanMediaTitle(stem(f.name)),
                streamUrl: service.downloadUri(f.path, open: true).toString(),
                imageUrl: posterUrl,
                path: f.path,
                size: f.size,
                takenAt: f.mtime,
              ))
          .toList();

      DateTime? takenAt;
      for (final v in vids) {
        final t = v.mtime;
        if (t != null && (takenAt == null || t.isAfter(takenAt))) takenAt = t;
      }

      result.add(VideoCollection(
        id: group.key,
        name: title.isEmpty ? rawName : title,
        folderPath: sidecarDir,
        posterUrl: posterUrl,
        posterPath: poster?.path,
        backdropUrl: (backdropUrl == null || backdropUrl.isEmpty) ? null : backdropUrl,
        nfoPath: nfo?.path,
        videos: items,
        takenAt: takenAt,
        year: year,
        hasScrapedPoster: poster != null,
      ));
    }

    result.sort((a, b) {
      final ta = a.takenAt?.millisecondsSinceEpoch ?? 0;
      final tb = b.takenAt?.millisecondsSinceEpoch ?? 0;
      if (ta != tb) return tb.compareTo(ta);
      return naturalCompare(a.name, b.name);
    });
    return result;
  }
}
