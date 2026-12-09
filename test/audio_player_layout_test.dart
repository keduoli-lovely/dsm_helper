import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:dsm_helper/audio/audio_player_page.dart';
import 'package:dsm_helper/dsm/models.dart';
import 'package:dsm_helper/state/app_state.dart';
import 'package:dsm_helper/theme/app_theme.dart';
import 'package:dsm_helper/widgets/ui_kit.dart';

void main() {
  testWidgets('音乐播放页在手机宽度下不溢出', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1080, 1920);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    final state = await AppState.load();
    final tracks = [
      FileEntry(name: '一首名字特别特别长的测试歌曲.flac', path: '/music/a.flac', isDir: false, owner: '某位歌手'),
      FileEntry(name: '第二首.mp3', path: '/music/b.mp3', isDir: false),
    ];
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            backgroundColor: Colors.transparent,
            body: AudioPlayerPage(tracks: tracks, initialIndex: 0),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    final error = tester.takeException();
    // 把完整报错打印出来，便于定位具体行号。
    // ignore: avoid_print
    print('EXCEPTION: $error');
    // ignore: avoid_print
    print('PAGE: ${tester.getSize(find.byType(AudioPlayerPage))} HEADER: ${tester.getSize(find.byType(DetailHeader))}');
    expect(error, isNull);
  });
}
