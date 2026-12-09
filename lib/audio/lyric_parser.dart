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

/// 让第 [activeIndex] 行居中所需的滚动偏移，结果 clamp 到合法范围。
double lyricScrollOffset({
  required int activeIndex,
  required int itemCount,
  required double itemExtent,
  required double viewportHeight,
}) {
  if (activeIndex < 0 || itemCount <= 0) return 0.0;
  final max = (itemCount * itemExtent - viewportHeight).clamp(0.0, double.infinity).toDouble();
  final target = activeIndex * itemExtent - (viewportHeight - itemExtent) / 2;
  return target.clamp(0.0, max).toDouble();
}
