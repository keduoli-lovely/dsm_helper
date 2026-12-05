import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../state/app_state.dart';
import '../theme/app_theme.dart';
import '../widgets/nav_bar.dart';
import 'apps_page.dart';
import 'downloads_page.dart';
import 'files_page.dart';
import 'home_page.dart';
import 'settings_page.dart';

class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  int _index = 0;

  void _switchTab(int index) {
    if (index == _index) return;
    // 切走首页时退出编辑态，避免底部导航一直隐藏。
    context.read<AppState>().setHomeEditing(false);
    setState(() => _index = index);
  }

  @override
  Widget build(BuildContext context) {
    final hideNav = context.watch<AppState>().homeEditing && _index == 0;
    final c = context.colors;
    return PopScope(
      canPop: _index == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _index != 0) {
          setState(() => _index = 0);
        }
      },
      child: Scaffold(
        // 键盘弹起时不让 body 整体上移，避免底部导航栏被顶到顶部。
        resizeToAvoidBottomInset: false,
        extendBody: true,
        backgroundColor: Colors.transparent,
        body: Stack(
          children: [
            IndexedStack(
              index: _index,
              children: [
                HomePage(onOpenTab: _switchTab),
                FilesPage(active: _index == 1),
                DownloadsPage(active: _index == 2),
                AppsPage(active: _index == 3),
                const SettingsPage(),
              ],
            ),
            if (!hideNav) ...[
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: MediaQuery.of(context).padding.bottom,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onVerticalDragUpdate: (_) {},
                  child: const SizedBox.expand(),
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onVerticalDragUpdate: (_) {},
                  child: SafeArea(
                    top: false,
                    child: AppBottomNav(index: _index, onChanged: _switchTab),
                  ),
                ),
              ),
            ],
            // 首页编辑态：底栏换成「添加组件」。
            // 用 GestureDetector + Container 自绘按钮（点击区稳定、样式与主题一致）。
            if (hideNav)
              Positioned(
                left: 20,
                right: 20,
                bottom: 0,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => showAddWidgetSheet(context),
                  child: Container(
                    height: 50,
                    margin: EdgeInsets.only(bottom: MediaQuery.of(context).padding.bottom + 14),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(colors: [c.primary, c.primary.withValues(alpha: 0.86)]),
                      borderRadius: BorderRadius.circular(17),
                      boxShadow: [BoxShadow(color: c.primary.withValues(alpha: 0.30), blurRadius: 16, offset: const Offset(0, 6))],
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(Icons.add_rounded, size: 20, color: Colors.white),
                        const SizedBox(width: 8),
                        Text('添加组件', style: context.texts.titleSmall?.copyWith(color: Colors.white)),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
