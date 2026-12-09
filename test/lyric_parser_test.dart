import 'package:flutter_test/flutter_test.dart';

import 'package:dsm_helper/audio/lyric_parser.dart';

void main() {
  group('parseLyrics', () {
    test('解析 mm:ss.xx 时间戳，丢弃无时间戳的元数据行', () {
      final lines = parseLyrics('[ar:某某]\n[00:01.50]第一行\n[00:03.00]第二行');
      expect(lines.length, 2);
      expect(lines[0].time, const Duration(milliseconds: 1500));
      expect(lines[0].text, '第一行');
      expect(lines[1].time, const Duration(seconds: 3));
      expect(lines[1].text, '第二行');
    });

    test('按时间升序排列', () {
      final lines = parseLyrics('[00:05]后句\n[00:01]前句');
      expect(lines.map((l) => l.text).toList(), ['前句', '后句']);
    });

    test('毫秒级时间戳不会丢精度', () {
      final lines = parseLyrics('[01:02.345]歌词');
      expect(lines.single.time, const Duration(milliseconds: 62345));
    });
  });

  group('activeLyricIndex', () {
    test('按播放位置返回当前行', () {
      final lines = parseLyrics('[00:01]A\n[00:02]B\n[00:05]C');
      expect(activeLyricIndex(lines, Duration.zero), -1);
      expect(activeLyricIndex(lines, const Duration(milliseconds: 999)), -1);
      expect(activeLyricIndex(lines, const Duration(seconds: 1)), 0);
      expect(activeLyricIndex(lines, const Duration(seconds: 2)), 1);
      expect(activeLyricIndex(lines, const Duration(seconds: 4)), 1);
      expect(activeLyricIndex(lines, const Duration(seconds: 5)), 2);
      expect(activeLyricIndex(lines, const Duration(seconds: 99)), 2);
    });
  });

  group('lyricScrollOffset', () {
    const itemExtent = 34.0;
    const viewport = 300.0;

    test('开头行偏移为 0', () {
      final offset = lyricScrollOffset(
        activeIndex: 0,
        itemCount: 20,
        itemExtent: itemExtent,
        viewportHeight: viewport,
      );
      expect(offset, 0.0);
    });

    test('中间行滚动到可视区中央', () {
      final offset = lyricScrollOffset(
        activeIndex: 10,
        itemCount: 30,
        itemExtent: itemExtent,
        viewportHeight: viewport,
      );
      expect(offset, greaterThan(0));
      // 10 * 34 - (300 - 34)/2 = 340 - 133 = 207
      expect(offset, closeTo(207, 0.01));
    });

    test('结尾行不超出最大滚动范围', () {
      final offset = lyricScrollOffset(
        activeIndex: 29,
        itemCount: 30,
        itemExtent: itemExtent,
        viewportHeight: viewport,
      );
      final max = 30 * itemExtent - viewport;
      expect(offset, lessThanOrEqualTo(max));
      expect(offset, closeTo(max, 0.01));
    });

    test('歌词不足一屏时不滚动', () {
      final offset = lyricScrollOffset(
        activeIndex: 3,
        itemCount: 5,
        itemExtent: itemExtent,
        viewportHeight: viewport,
      );
      expect(offset, 0.0);
    });
  });
}
