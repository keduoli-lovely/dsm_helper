import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dsm_helper/audio/mini_bar_layout.dart';

void main() {
  testWidgets('弹窗打开时 sheetOpen 为 true，关闭后恢复 false', (tester) async {
    final navKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navKey,
      navigatorObservers: [DepthObserver()],
      home: const Scaffold(body: Text('home')),
    ));
    expect(MiniBarLayout.instance.sheetOpen, isFalse, reason: '初始应为 false');

    // 打开底部弹窗
    showModalBottomSheet<void>(
      context: navKey.currentContext!,
      builder: (_) => const SizedBox(height: 200, child: Text('sheet')),
    );
    await tester.pumpAndSettle();
    expect(MiniBarLayout.instance.sheetOpen, isTrue, reason: '弹窗打开后应为 true');

    // 关闭弹窗
    Navigator.of(navKey.currentContext!).pop();
    await tester.pumpAndSettle();
    expect(MiniBarLayout.instance.sheetOpen, isFalse, reason: '弹窗关闭后应恢复 false');
  });

  testWidgets('对话框同样计数，且连续开关多次不会卡住', (tester) async {
    final navKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navKey,
      navigatorObservers: [DepthObserver()],
      home: const Scaffold(body: Text('home')),
    ));

    for (var i = 0; i < 3; i++) {
      showDialog<void>(context: navKey.currentContext!, builder: (_) => const AlertDialog(title: Text('d')));
      await tester.pumpAndSettle();
      expect(MiniBarLayout.instance.sheetOpen, isTrue, reason: '第 $i 次打开应为 true');
      Navigator.of(navKey.currentContext!).pop();
      await tester.pumpAndSettle();
      expect(MiniBarLayout.instance.sheetOpen, isFalse, reason: '第 $i 次关闭应为 false');
    }
  });


  _popupRegressionTests();

  testWidgets('弹窗开关后底部导航判定应恢复', (tester) async {
    final navKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navKey,
      navigatorObservers: [DepthObserver()],
      home: const Scaffold(body: Text('home')),
    ));
    expect(MiniBarLayout.instance.hasBottomNav, isTrue);

    showModalBottomSheet<void>(context: navKey.currentContext!, builder: (_) => const SizedBox(height: 200));
    await tester.pumpAndSettle();
    Navigator.of(navKey.currentContext!).pop();
    await tester.pumpAndSettle();
    expect(MiniBarLayout.instance.hasBottomNav, isTrue, reason: '弹窗关闭后应回到根路由');

    // 二级页进出
    navKey.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('p'))));
    await tester.pumpAndSettle();
    expect(MiniBarLayout.instance.hasBottomNav, isFalse, reason: '二级页应无底部导航');
    navKey.currentState!.pop();
    await tester.pumpAndSettle();
    expect(MiniBarLayout.instance.hasBottomNav, isTrue, reason: '返回后应恢复底部导航');
  });
}

/// 模拟 MaterialApp 每次 build 都 new 一个观察器的情况。
class _RebuildingApp extends StatefulWidget {
  const _RebuildingApp();
  @override
  State<_RebuildingApp> createState() => _RebuildingAppState();
}

class _RebuildingAppState extends State<_RebuildingApp> {
  final _navKey = GlobalKey<NavigatorState>();
  int _ticks = 0;

  void rebuild() => setState(() => _ticks++);

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: _navKey,
      // 故意每次 build 都创建新实例，复现「观察器被替换」的场景。
      navigatorObservers: [DepthObserver()],
      home: Scaffold(body: Text('tick $_ticks')),
    );
  }
}

void _popupRegressionTests() {
  testWidgets('观察器实例被重建后，弹窗关闭仍能恢复', (tester) async {
    await tester.pumpWidget(const _RebuildingApp());
    final state = tester.state<_RebuildingAppState>(find.byType(_RebuildingApp));
    final nav = state._navKey.currentState!;

    showModalBottomSheet<void>(context: nav.context, builder: (_) => const SizedBox(height: 200));
    await tester.pumpAndSettle();
    expect(MiniBarLayout.instance.sheetOpen, isTrue);

    // 弹窗打开期间触发重建，替换掉正在统计的观察器实例
    state.rebuild();
    await tester.pumpAndSettle();

    Navigator.of(nav.context).pop();
    await tester.pumpAndSettle();
    expect(MiniBarLayout.instance.sheetOpen, isFalse, reason: '观察器换过实例后仍应能减回去');
  });
}
