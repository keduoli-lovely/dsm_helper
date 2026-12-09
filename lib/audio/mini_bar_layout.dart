import 'package:flutter/material.dart';

/// 音乐悬浮窗的布局状态。
///
/// 悬浮窗挂在 Navigator 之上，需要随当前页面形态调整位置：
/// - 底部有导航栏（shell 内 tab 根路由）→ 浮在导航栏上方
/// - 无导航栏（push 出的二级页）→ 下移到底部
/// - 全屏查看器（图片/视频详情/视频播放）→ 隐藏
/// - 底部弹层打开 → 上移，避免被遮盖
class MiniBarLayout extends ChangeNotifier {
  MiniBarLayout._();
  static final MiniBarLayout instance = MiniBarLayout._();

  /// 当前路由栈深度（1 = shell 根路由，>1 = push 出的页面）。
  int _depth = 1;

  /// 处于全屏查看器中的查看器数量（可能叠多层）。
  int _fullscreenCount = 0;

  /// 当前打开的底部弹层数量。
  int _sheetCount = 0;

  /// 底部是否有导航栏：只有 shell 根路由有。
  bool get hasBottomNav => _depth <= 1;

  /// 是否需要整体隐藏。
  bool get hidden => _fullscreenCount > 0;

  /// 是否有弹层打开（需要上移）。
  bool get sheetOpen => _sheetCount > 0;

  /// 由路由观察器调用。
  void setDepth(int depth) {
    if (_depth == depth) return;
    _depth = depth;
    notifyListeners();
  }

  /// 进入/退出全屏查看器（图片查看、视频详情、视频播放）。
  void pushFullscreen() {
    _fullscreenCount++;
    notifyListeners();
  }

  void popFullscreen() {
    if (_fullscreenCount > 0) _fullscreenCount--;
    notifyListeners();
  }

  void pushSheet() {
    _sheetCount++;
    notifyListeners();
  }

  void popSheet() {
    if (_sheetCount > 0) _sheetCount--;
    notifyListeners();
  }
}

/// 观察路由栈深度，用于判断底部导航栏是否存在。
class DepthObserver extends NavigatorObserver {
  /// 已经计入弹层的路由。
  ///
  /// Flutter 在 pop 时会先回调 [didPop]，动画结束再回调 [didRemove]，
  /// 不去重就会把计数减两次，弹窗关掉后悬浮条再也回不来。
  ///
  /// 用静态集合：观察器实例可能被重建（MaterialApp 每次 build 都会换新实例），
  /// 实例级的集合会让计数只加不减。
  static final Set<Route<dynamic>> _popups = {};

  void _update(NavigatorState nav) {
    // 栈里只有 shell 时深度为 1。
    MiniBarLayout.instance.setDepth(nav.canPop() ? 2 : 1);
  }

  void _countIfPopup(Route<dynamic> route) {
    // 对话框、底部弹窗、菜单、下拉浮层都是 PopupRoute。
    if (route is PopupRoute && _popups.add(route)) {
      MiniBarLayout.instance.pushSheet();
    }
  }

  void _uncountIfPopup(Route<dynamic> route) {
    if (_popups.remove(route)) {
      MiniBarLayout.instance.popSheet();
    }
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    _countIfPopup(route);
    _update(navigator!);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    _uncountIfPopup(route);
    _update(navigator!);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didRemove(route, previousRoute);
    _uncountIfPopup(route);
    _update(navigator!);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
    if (oldRoute != null) _uncountIfPopup(oldRoute);
    if (newRoute != null) _countIfPopup(newRoute);
  }
}
