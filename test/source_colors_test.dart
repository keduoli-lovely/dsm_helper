import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsm_helper/widgets/source_colors.dart';

void main() {
  const fallback = [Color(0xFF6FB6FF), Color(0xFF2F7CFF)];
  const accent = Color(0xFF6F86A8);

  test('开启统一配色时用主题色及其透明变体', () {
    final colors = sourceOptionColors(accent, fallback, unifyAccent: true);
    expect(colors.length, 2);
    expect(colors.first, accent);
    expect(colors.last.a, closeTo(0.78, 0.01));
  });

  test('关闭统一配色时保留各自默认色', () {
    final colors = sourceOptionColors(accent, fallback, unifyAccent: false);
    expect(colors, fallback);
  });
}
