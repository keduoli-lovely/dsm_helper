import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:dsm_helper/audio/mini_bar_layout.dart';
import 'package:dsm_helper/audio/mini_music_bar.dart';
import 'package:dsm_helper/audio/music_controller.dart';
import 'package:dsm_helper/dsm/models.dart';
import 'package:dsm_helper/state/app_state.dart';
import 'package:dsm_helper/theme/app_theme.dart';

void main() {
  testWidgets('迷你播放条在手机宽度下不溢出', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1080, 1920);
    tester.view.devicePixelRatio = 3.0;
    tester.view.padding = const FakeViewPadding(bottom: 60);
    addTearDown(tester.view.reset);
    addTearDown(tester.view.resetPadding);
    final state = await AppState.load();
    final music = MusicController.instance;
    // handler 为空时 play() 只会设置错误文案，但曲目与播放列表照常生效。
    await music.play(
      FileEntry(name: '一首名字特别特别特别长的测试歌曲.flac', path: '/music/a.flac', isDir: false),
      'http://example.com/a.flac',
      playlist: [
        FileEntry(name: '一首名字特别特别特别长的测试歌曲.flac', path: '/music/a.flac', isDir: false),
        FileEntry(name: '第二首.mp3', path: '/music/b.mp3', isDir: false),
      ],
      index: 0,
    );
    // 模拟 main.dart 里的挂载方式：Navigator 之上、贴着底部导航。
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: MaterialApp(
          theme: AppTheme.light(),
          builder: (context, child) => Stack(
            children: [
              if (child != null) child,
              // 与 main.dart 一致：迷你条挂在 Navigator 之上。
              ListenableBuilder(
                listenable: MiniBarLayout.instance,
                builder: (context, _) {
                  final bottom = MediaQuery.of(context).padding.bottom;
                  return Positioned(
                    left: 0,
                    right: 0,
                    bottom: 78.0 + bottom,
                    child: MiniMusicBar(onOpen: () {}),
                  );
                },
              ),
            ],
          ),
          home: const Scaffold(body: SizedBox.expand()),
        ),
      ),
    );
    // MiniBarLayout 默认是否有底部导航由其自身决定；这里强制显示。
    MiniBarLayout.instance.popFullscreen();
    await tester.pump(const Duration(milliseconds: 500));
    final error = tester.takeException();
    // ignore: avoid_print
    print('EXCEPTION: $error');
    // ignore: avoid_print
    print('BAR: ${tester.getSize(find.byType(MiniMusicBar))} ROW: ${tester.getSize(find.descendant(of: find.byType(MiniMusicBar), matching: find.byType(Row)).first)}');
    expect(error, isNull);
  });
}
