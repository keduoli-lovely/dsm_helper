import 'dart:ui';

/// 画面比例模式。
enum VideoFitMode {
  /// 适应：保持原始宽高比，完整显示（可能留黑边）。
  contain('适应'),

  /// 填充：保持宽高比，裁掉超出部分铺满屏幕。
  cover('填充'),

  /// 拉伸：铺满屏幕，不保持宽高比（画面会变形）。
  fill('拉伸');

  const VideoFitMode(this.label);
  final String label;
}

/// 计算视频画面在 [box] 容器中的显示矩形（坐标为容器左上角原点）。
///
/// 三种模式都返回一个**有确定尺寸**的矩形，交给 `Positioned.fromRect` +
/// `SizedBox.expand(child: VideoPlayer)` 渲染。这样 VideoPlayer 拿到的是紧约束，
/// 不会出现「FittedBox 给无界约束 → VideoPlayer 尺寸塌成 0 → 黑屏」的问题。
Rect videoSurfaceRect({
  required VideoFitMode mode,
  required double aspectRatio,
  required Size box,
}) {
  final bw = box.width;
  final bh = box.height;
  if (bw <= 0 || bh <= 0) return Rect.zero;
  final r = aspectRatio > 0 ? aspectRatio : 16 / 9;

  switch (mode) {
    case VideoFitMode.fill:
      // 拉伸：不保持比例，直接铺满。
      return Rect.fromLTWH(0, 0, bw, bh);
    case VideoFitMode.contain:
      // 适应：保持比例，完整放入容器（受限于较长的边）。
      final w = bw / bh < r ? bw : bh * r;
      final h = w / r;
      return Rect.fromLTWH((bw - w) / 2, (bh - h) / 2, w, h);
    case VideoFitMode.cover:
      // 填充：保持比例，铺满容器（受限于较短的边），超出部分被裁掉。
      final w = bw / bh > r ? bw : bh * r;
      final h = w / r;
      return Rect.fromLTWH((bw - w) / 2, (bh - h) / 2, w, h);
  }
}

/// 顶部返回键的语义：横屏先转竖屏，竖屏才退出。
enum PlayerBackAction {
  /// 退出播放页。
  exit,

  /// 先切回竖屏（不退出）。
  toPortrait,
}

/// 根据**实际屏幕方向**决定返回键行为。
///
/// 必须用实际方向（MediaQuery.orientationOf）而不是 `_fullscreen` 布尔值：
/// 自动旋转进入横屏时 `_fullscreen` 仍为 false，用它会错误地直接退出播放页。
PlayerBackAction playerBackAction({required bool landscape}) =>
    landscape ? PlayerBackAction.toPortrait : PlayerBackAction.exit;
