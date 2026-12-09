import 'package:dsm_helper/dsm/models.dart';
import 'package:dsm_helper/video/media_server_client.dart';
import 'package:dsm_helper/video/video_library.dart';
import 'package:flutter_test/flutter_test.dart';

FileEntry file(String name, [String path = '']) => FileEntry(
      name: name,
      path: path.isEmpty ? '/v/M/$name' : path,
      isDir: false,
    );

void main() {
  group('Jellyfin / Emby 认证头', () {
    test('同时带 MediaBrowser Token 与 X-Emby-Token 兼容新旧版本', () {
      final headers = MediaServerClient.authHeaders('abc123');
      expect(headers['Authorization'], 'MediaBrowser Token="abc123"');
      expect(headers['X-Emby-Token'], 'abc123');
    });
  });
  group('片名清理 cleanMediaTitle', () {
    test('去掉点号、压制与编码标记，保留可读片名', () {
      final title = cleanMediaTitle('The.Matrix.1999.1080p.BluRay.x264-GROUP');
      expect(title, contains('The Matrix'));
      expect(title.contains('1080p'), isFalse);
      expect(title.contains('BluRay'), isFalse);
      expect(title.contains('x264'), isFalse);
      expect(title.contains('.'), isFalse);
    });

    test('清理中文标记与质量标记', () {
      final title = cleanMediaTitle('[电影] 星际穿越 国语 中字 1080p');
      expect(title, contains('星际穿越'));
      expect(title.contains('国语'), isFalse);
      expect(title.contains('中字'), isFalse);
      expect(title.contains('1080p'), isFalse);
    });

    test('去掉视频扩展名', () {
      expect(cleanMediaTitle('Avengers.Endgame.2019.2160p.HDR.x265.10bit.mkv'), contains('Avengers Endgame'));
      expect(cleanMediaTitle('a.b.mkv').contains('.mkv'), isFalse);
    });

    test('普通文件夹名保持不变', () {
      expect(cleanMediaTitle('Inception (2010)'), 'Inception (2010)');
      expect(cleanMediaTitle('纪录片'), '纪录片');
    });

    test('分辨率与音频标记会被清掉，不会误当年份', () {
      final title = cleanMediaTitle('[Group] Natsu e no Tunnel [1920x802 - FLAC]');
      expect(title, contains('Natsu e no Tunnel'));
      expect(title.contains('1920x802'), isFalse);
      expect(title.contains('FLAC'), isFalse);
      expect(extractYear('[1920x802 - FLAC]'), isNull);
    });
  });

  group('年份提取 extractYear', () {
    test('从名称里读出 19xx / 20xx 年份', () {
      expect(extractYear('Inception (2010)'), '2010');
      expect(extractYear('Movie.1999.1080p'), '1999');
    });

    test('没有年份时返回 null', () {
      expect(extractYear('Season 1'), isNull);
      expect(extractYear('1080p 2160p'), isNull);
    });
  });

  group('影片分组 groupKeyFor', () {
    test('子文件夹里的视频按「目录 + 系列名」归并', () {
      final key = groupKeyFor('/video/Inception/Inception.mkv', '/video');
      // 归并键必须落在该视频所在目录内，不会跨目录聚合。
      expect(key, startsWith('/video/Inception'));
      expect(key, contains('Inception'));
    });

    test('同目录下只有集数不同的视频合并成一个条目', () {
      // 用户实际遇到的场景：一个文件夹里放了整季多集，只有集数不同。
      const e05 = '[樱桃花字幕组] 欢迎来到实力至上主义的教室 第四季 S04E05.mp4';
      const e15 = '[樱桃花字幕组] 欢迎来到实力至上主义的教室 第四季 S04E15.mp4';
      expect(
        groupKeyFor('/video/$e05', '/video'),
        groupKeyFor('/video/$e15', '/video'),
        reason: '只有集数不同时应合并展示',
      );
      // 子文件夹里同样适用（早先按文件夹分组会把每集拆成独立条目）。
      expect(
        groupKeyFor('/video/Show/$e05', '/video'),
        groupKeyFor('/video/Show/$e15', '/video'),
      );
    });

    test('根目录直接平铺的视频按文件名归并，同系列聚成一张卡片', () {
      // 不同片名仍各自成条目，不会挤在一起。
      expect(groupKeyFor('/video/A.mkv', '/video'), isNot(groupKeyFor('/video/B.mkv', '/video')));
      // 同一系列的集数归并到同一个条目。
      expect(
        groupKeyFor('/video/Show S01E01.mkv', '/video'),
        groupKeyFor('/video/Show S01E02.mkv', '/video'),
      );
      // 末尾斜杠不影响归并结果。
      expect(groupKeyFor('/video/A.mkv', '/video/'), groupKeyFor('/video/A.mkv', '/video'));
    });

    test('系列主名提取 seriesKeyOf 剥掉集数标记', () {
      expect(seriesKeyOf('世界最强的魔女，就此开始 S01E09.mkv'), '世界最强的魔女，就此开始');
      expect(seriesKeyOf('Show.S01E01.mkv'), 'Show');
      expect(seriesKeyOf('Show 1x02.mkv'), 'Show');
      expect(seriesKeyOf('动画 第09话.mkv'), '动画');
      // 整个文件名就是集数时剥不出主名，返回 null。
      expect(seriesKeyOf('E09.mkv'), isNull);
    });

    test('Season / Disc 目录上提到剧集名那一层', () {
      expect(groupKeyFor('/video/ShowA/Season 1/E01.mkv', '/video'), '/video/ShowA');
      expect(groupKeyFor('/video/ShowA/Disc 2/movie.mkv', '/video'), '/video/ShowA');
    });

    test('用户直接选到剧集目录时按季分组', () {
      expect(groupKeyFor('/video/ShowA/Season 1/E01.mkv', '/video/ShowA'), '/video/ShowA/Season 1');
    });

    test('不同影片文件夹的视频不会合并', () {
      final a = groupKeyFor('/video/MovieA/MovieA.mkv', '/video');
      final b = groupKeyFor('/video/MovieB/MovieB.mkv', '/video');
      expect(a, isNot(b), reason: '不同影片不能挤在同一个条目里');
      expect(<String>{a, b}.length, 2);
    });

    test('季目录判定', () {
      for (final name in ['Season 1', 'season 02', 'S01', 'Specials', 'Disc 2', 'CD1', '第 2 季']) {
        expect(isSeasonFolder(name), isTrue, reason: name);
      }
      expect(isSeasonFolder('Inception'), isFalse);
      expect(isSeasonFolder('Movies'), isFalse);
    });
  });

  group('刮削封面挑选', () {
    test('poster 优先于 folder，logo/clearart 不作为封面', () {
      expect(posterScore('poster.jpg', const {}), 100);
      expect(posterScore('folder.jpg', const {}), 90);
      expect(posterScore('Movie-poster.png', const {}), 85);
      expect(posterScore('logo.png', const {}), -1);
      expect(posterScore('clearlogo.png', const {}), -1);
    });

    test('与视频同名的图片可作为封面', () {
      expect(posterScore('Inception.jpg', {'inception'}), 80);
    });

    test('pickPoster 选出优先级最高的一张', () {
      final images = [file('folder.jpg'), file('poster.jpg'), file('logo.png')];
      final videos = [file('Movie.mkv')];
      expect(pickPoster(images, videos)?.name, 'poster.jpg');
      expect(pickPoster([file('logo.png')], videos), isNull);
      expect(pickPoster(<FileEntry>[], videos), isNull);
    });

    test('fanart 可作为详情页背景', () {
      expect(pickBackdrop([file('poster.jpg'), file('fanart.jpg')])?.name, 'fanart.jpg');
      expect(pickBackdrop([file('poster.jpg')]), isNull);
    });

    test('pickNfo 优先 movie.nfo / 同名 nfo', () {
      final nfos = [file('other.nfo'), file('movie.nfo'), file('tvshow.nfo')];
      expect(pickNfo(nfos, 'Inception', [file('Inception.mkv')])?.name, 'movie.nfo');
      expect(pickNfo([file('Inception.nfo')], 'Inception', [file('Inception.mkv')])?.name, 'Inception.nfo');
      expect(pickNfo(<FileEntry>[], 'x', []), isNull);
    });
  });

  group('nfo 刮削信息解析 parseNfo', () {
    test('解析标题、年份与含 CDATA 的简介', () {
      const nfo = '<movie><title>盗梦空间</title><year>2010</year>'
          '<plot>A thief <![CDATA[who steals]]> secrets</plot></movie>';
      final info = parseNfo(nfo);
      expect(info.title, '盗梦空间');
      expect(info.year, '2010');
      expect(info.plot, contains('who steals'));
      expect(info.isEmpty, isFalse);
    });

    test('兼容 tvshow / outline 标签与大小写', () {
      final info = parseNfo('<TVSHOW><TITLE>Show</TITLE><OUTLINE>简介</OUTLINE></TVSHOW>');
      expect(info.title, 'Show');
      expect(info.plot, '简介');
    });

    test('空 nfo 返回空结果', () {
      expect(parseNfo('<movie></movie>').isEmpty, isTrue);
    });
  });

  group('剧集自然排序', () {
    test('S01E2 排在 S01E10 前面', () {
      expect(naturalCompare('S01E2.mkv', 'S01E10.mkv'), lessThan(0));
      expect(naturalCompare('E10.mkv', 'E2.mkv'), greaterThan(0));
    });
  });

  group('扫描目录过滤', () {
    test('跳过系统 / 附件目录，保留影片目录', () {
      for (final name in ['@eaDir', '#recycle', '.@__thumb', 'extrafanart', 'subtitles', 'sample']) {
        expect(skipVideoDir(name), isTrue, reason: name);
      }
      expect(skipVideoDir('Inception (2010)'), isFalse);
      expect(skipVideoDir('Season 1'), isFalse);
    });
  });

  group('VideoCollection 模型', () {
    const item = VideoItem(id: '42', name: 'Movie', streamUrl: 'http://x/stream', imageUrl: 'http://x/poster');

    test('Emby / Jellyfin 单项包装成同模型', () {
      final c = VideoCollection.fromSingle(item);
      expect(c.videoCount, 1);
      expect(c.primary.name, 'Movie');
      expect(c.subtitle, '1 个视频');
      expect(c.hasScrapedPoster, isTrue);
    });

    test('多视频条目显示集数，copyWith 可补充刮削信息', () {
      final c = VideoCollection(
        id: '/v/Show',
        name: 'Show',
        folderPath: '/v/Show',
        videos: const [item, item],
        year: '2020',
      );
      expect(c.subtitle, '2 个视频');
      expect(c.hasPoster, isFalse);
      final updated = c.copyWith(name: '新片名', overview: '简介');
      expect(updated.name, '新片名');
      expect(updated.overview, '简介');
      expect(updated.videos.length, 2);
      expect(updated.year, '2020');
    });
  });
}
