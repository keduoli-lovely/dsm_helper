import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:dsm_helper/video/video_surface_layout.dart';

void main() {
  const box = Size(800, 400); // 2:1 横屏视口

  group('videoSurfaceRect', () {
    test('拉伸模式铺满整个视口且不保持比例', () {
      final r = videoSurfaceRect(mode: VideoFitMode.fill, aspectRatio: 16 / 9, box: box);
      expect(r.left, 0);
      expect(r.top, 0);
      expect(r.width, box.width);
      expect(r.height, box.height);
    });

    test('填充模式保持比例铺满视口，矩形尺寸恒为正（黑屏回归）', () {
      final r = videoSurfaceRect(mode: VideoFitMode.cover, aspectRatio: 16 / 9, box: box);
      // 视口 2:1 比视频 16:9 更宽：cover 铺满宽度（800），高 450 超出被上下裁掉。
      expect(r.width, closeTo(800, 0.01));
      expect(r.height, closeTo(450, 0.01));
      expect(r.height, greaterThan(0));
      expect(r.left, 0);
      expect(r.top, closeTo(-25, 0.01)); // 居中后上边为负，超出部分被裁掉
    });

    test('适应模式完整放入视口，矩形尺寸恒为正', () {
      final r = videoSurfaceRect(mode: VideoFitMode.contain, aspectRatio: 16 / 9, box: box);
      // contain 完整放入：高铺满 400，宽 400*16/9 ≈ 711.11，左右留黑边。
      expect(r.height, closeTo(400, 0.01));
      expect(r.width, closeTo(711.11, 0.01));
      expect(r.width, greaterThan(0));
      expect(r.top, 0);
      expect(r.left, closeTo(44.44, 0.01));
    });

    test('竖屏视口下 cover/contain 同样返回非零尺寸', () {
      const portrait = Size(400, 800);
      for (final mode in VideoFitMode.values) {
        final r = videoSurfaceRect(mode: mode, aspectRatio: 16 / 9, box: portrait);
        expect(r.width, greaterThan(0), reason: '$mode 宽度为 0 会导致黑屏');
        expect(r.height, greaterThan(0), reason: '$mode 高度为 0 会导致黑屏');
      }
    });

    test('非法宽高比回退到 16:9，不产生 NaN', () {
      final r = videoSurfaceRect(mode: VideoFitMode.cover, aspectRatio: 0, box: box);
      expect(r.width.isNaN || r.height.isNaN, isFalse);
      expect(r.width, greaterThan(0));
    });

    test('零尺寸视口返回零矩形（初始化未完成时不崩）', () {
      final r = videoSurfaceRect(mode: VideoFitMode.cover, aspectRatio: 16 / 9, box: Size.zero);
      expect(r, Rect.zero);
    });
  });

  group('playerBackAction', () {
    test('横屏时返回键先切竖屏', () {
      expect(playerBackAction(landscape: true), PlayerBackAction.toPortrait);
    });

    test('竖屏时返回键直接退出', () {
      expect(playerBackAction(landscape: false), PlayerBackAction.exit);
    });
  });
}
