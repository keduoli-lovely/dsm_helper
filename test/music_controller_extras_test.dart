import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:dsm_helper/audio/music_controller.dart';
import 'package:dsm_helper/audio/track_extras.dart';
import 'package:dsm_helper/dsm/models.dart';

FileEntry _entry(String name) => FileEntry(name: name, path: '/music/$name', isDir: false);

void main() {
  test('切歌（play）会通过 resolver 加载并发布新曲目的封面与歌词', () async {
    final music = MusicController.instance;
    final requested = <String>[];
    // 注入一个不依赖网络的加载器，记录被请求的曲目。
    music.setExtrasResolver((entry) async {
      requested.add(entry.path);
      return TrackExtras(
        coverBytes: Uint8List.fromList(utf8.encode('cover-${entry.name}')),
        lyrics: '[00:01]第一行\n[00:02]第二行',
      );
    });

    final first = _entry('a.mp3');
    // handler 未初始化时 play() 仍会先触发 extras 加载，再写入播放错误。
    await music.play(
      first,
      'http://unused',
      playlist: [first, _entry('b.mp3')],
      index: 0,
      resolveUrl: (e) => 'http://unused/${e.path}',
    );
    // 等待异步加载完成。
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(requested, contains(first.path), reason: 'play 应触发当前曲目的封面/歌词加载');
    expect(music.coverBytes, isNotNull, reason: '内嵌封面应发布到控制器（悬浮条读取它）');
    expect(music.lyrics, contains('第一行'), reason: '歌词应发布到控制器（播放页读取它）');

    // 切到下一首：应重新加载，且封面/歌词换成新曲目。
    await music.next();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(music.track?.name, 'b.mp3');
    expect(requested, contains('/music/b.mp3'), reason: '切歌应触发新曲目的加载');
    expect(String.fromCharCodes(music.coverBytes!), contains('b.mp3'), reason: '悬浮条封面应换成新曲目');
  });
}
