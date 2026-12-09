import 'dart:convert';

/// 一行带时间戳的歌词。
class LyricLine {
  final Duration time;
  final String text;
  const LyricLine({required this.time, required this.text});
}

/// 解析 LRC 文本：只保留带 `[mm:ss.xx]` 时间戳的行，按时间升序。
///
/// 无时间戳的元数据行（如 `[ar:歌手]`）会被忽略；一行里多个时间戳只取第一个。
List<LyricLine> parseLyrics(String raw) {
  final re = RegExp(r'\[(\d+):(\d+(?:\.\d+)?)\]');
  final result = <LyricLine>[];
  for (final line in const LineSplitter().convert(raw)) {
    final m = re.firstMatch(line);
    if (m == null) continue;
    final min = int.tryParse(m.group(1)!) ?? 0;
    final sec = double.tryParse(m.group(2)!) ?? 0;
    final time = Duration(milliseconds: (min * 60 * 1000 + sec * 1000).round());
    final text = line.replaceAll(re, '').trim();
    result.add(LyricLine(time: time, text: text));
  }
  result.sort((a, b) => a.time.compareTo(b.time));
  return result;
}

/// 返回 [position] 所在歌词行的索引；还没到第一行时返回 -1。
int activeLyricIndex(List<LyricLine> lines, Duration position) {
  var idx = -1;
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].time <= position) {
      idx = i;
    } else {
      break;
    }
  }
  return idx;
}

/// 取当前播放位置对应的歌词行文本；还没到第一行时返回空串。
String currentLyricText(List<LyricLine> lines, Duration position) {
  final idx = activeLyricIndex(lines, position);
  return idx < 0 ? '' : lines[idx].text.trim();
}

/// 分享歌词时的文本：有歌名时带上歌名，否则只有歌词本身。
String lyricShareText({required String song, required String lyric}) {
  final l = lyric.trim();
  final s = song.trim();
  if (l.isEmpty) return s;
  if (s.isEmpty) return l;
  return '$s\n$l';
}

/// 让第 [activeIndex] 行落在可视区正中所需的滚动偏移，clamp 到合法范围。
///
/// 歌词列表的上下 padding 为 (viewportHeight - itemExtent)/2，
/// 因此第 i 行中心到视口中心的距离恰好是 i * itemExtent —— 用它作偏移，
/// 当前行才会真正居中（旧公式少算了 padding，导致当前行偏下）。
double lyricScrollOffset({
  required int activeIndex,
  required int itemCount,
  required double itemExtent,
  required double viewportHeight,
}) {
  if (activeIndex < 0 || itemCount <= 0) return 0.0;
  // 上下 padding 让最后一行也能滚到正中：最大偏移 = (n-1) * itemExtent。
  final max = ((itemCount - 1) * itemExtent).clamp(0.0, double.infinity).toDouble();
  return (activeIndex * itemExtent).clamp(0.0, max);
}
