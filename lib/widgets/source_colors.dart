import 'package:flutter/material.dart';

/// 来源选项图标块的渐变色：统一配色开启时用全局主题色，否则用各自的默认色。
///
/// 抽成共享函数，供相册/视频/音乐三个来源页保持一致（此前相册已适配，视频/音乐遗漏）。
/// 这里刻意接收 [accentColor]（AppState.accentColor）而非主题 primary，
/// 与相册页原有逻辑完全相同。
List<Color> sourceOptionColors(Color accentColor, List<Color> fallback, {required bool unifyAccent}) {
  return unifyAccent ? [accentColor, accentColor.withValues(alpha: 0.78)] : fallback;
}
