import 'package:flutter/material.dart';

/// 单行跑马灯文本：宽度不足时来回滚动，足够时静止显示。
///
/// 用在音乐播放页顶部标题栏显示当前歌词——歌词可能很长，
/// 被 DetailHeader 的 Expanded 限宽后需要滚动才能看全。
class MarqueeText extends StatefulWidget {
  final String text;
  final TextStyle? style;
  final TextAlign textAlign;

  const MarqueeText({
    super.key,
    required this.text,
    this.style,
    this.textAlign = TextAlign.start,
  });

  @override
  State<MarqueeText> createState() => _MarqueeTextState();
}

class _MarqueeTextState extends State<MarqueeText> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(vsync: this, duration: const Duration(seconds: 7));
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _startIfNeeded());
  }

  @override
  void didUpdateWidget(covariant MarqueeText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) {
      // 歌词切换：重置动画，重新测量后决定是否滚动。
      _ctrl.stop();
      _ctrl.reset();
      WidgetsBinding.instance.addPostFrameCallback((_) => _startIfNeeded());
    }
  }

  Future<void> _startIfNeeded() async {
    if (!mounted || !_scroll.hasClients) return;
    if (_scroll.position.maxScrollExtent <= 0) return;
    await _ctrl.forward();
    if (!mounted) return;
    await Future<void>.delayed(const Duration(seconds: 1));
    if (!mounted) return;
    await _ctrl.reverse();
    if (!mounted) return;
    await Future<void>.delayed(const Duration(seconds: 1));
    if (mounted) _startIfNeeded();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      controller: _scroll,
      scrollDirection: Axis.horizontal,
      physics: const NeverScrollableScrollPhysics(),
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (context, child) {
          if (_scroll.hasClients) {
            final max = _scroll.position.maxScrollExtent;
            _scroll.jumpTo(max * _ctrl.value);
          }
          return child!;
        },
        child: Text(widget.text, maxLines: 1, softWrap: false, textAlign: widget.textAlign, style: widget.style),
      ),
    );
  }
}
