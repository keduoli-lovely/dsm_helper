import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';

import 'audio/audio_handler.dart';
import 'audio/audio_player_page.dart';
import 'audio/mini_bar_layout.dart';
import 'audio/mini_music_bar.dart';
import 'audio/music_controller.dart';
import 'audio/track_extras.dart';
import 'pages/login_page.dart';
import 'pages/shell.dart';
import 'state/app_state.dart';
import 'util/notification_permission.dart';
import 'theme/app_theme.dart';
import 'util/http_overrides.dart';
import 'widgets/ui_kit.dart';

/// 全局导航器 key。
///
/// 音乐悬浮条挂在 MaterialApp.builder 里（位于 Navigator 之上），
/// 那里 `Navigator.of(context)` 找不到可用的 Navigator，必须通过它来跳转。
final GlobalKey<NavigatorState> appNavigatorKey = GlobalKey<NavigatorState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = TrustedHttpOverrides();
  // 全局沉浸：隐藏系统状态栏与导航栏（从边缘上滑可临时唤出）。
  // 用户明确要求隐藏顶部时间/电量等状态栏内容。
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  // 全局锁竖屏：只有视频播放页会临时放开方向。
  // 若放在页面里设置，进程被回收时 dispose 不执行，会让所有页面都能旋转。
  await SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]);
  PaintingBinding.instance.imageCache.maximumSizeBytes = 256 * 1024 * 1024;
  // 初始化媒体通知服务：后台播放 + 通知栏播放控件。
  final handler = await AudioService.init(
    builder: () => DsmAudioHandler(),
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'fit.flutter.dsm_helper.playback',
      androidNotificationChannelName: '媒体播放',
      // 暂停时退出「前台服务」状态但保留通知（DETACH），这样：
      // 1) 通知栏仍可点播放恢复；2) 点「关闭」时系统才允许真正取消通知，
      //    否则前台服务的通知会被系统强制保留，表现为「没声音但卡片还在」。
      androidNotificationOngoing: false,
      androidStopForegroundOnPause: true,
    ),
  );
  MusicController.instance.attach(handler);
  final state = await AppState.load();
  // 曲目封面 / 歌词加载器：闭包读取当前 service 与会话头（登录后才有），
  // 让通知栏 / 悬浮条切歌时也能拿到内嵌封面，而不必先进播放页。
  MusicController.instance.setExtrasResolver(
    (entry) => TrackExtrasResolver(service: state.service, headers: state.imageHeaders).resolve(entry),
  );
  runApp(ChangeNotifierProvider.value(value: state, child: const DsmHelperApp()));
}

class DsmHelperApp extends StatelessWidget {
  const DsmHelperApp({super.key});

  /// 路由观察器必须是同一个实例。
  ///
  /// [build] 会随 AppState 变化反复执行，如果每次 new 一个观察器，正在统计的
  /// 弹窗路由会丢在新的空集合里——弹窗关掉时减不回去，悬浮条就再也不出现了。
  static final DepthObserver _depthObserver = DepthObserver();

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    AppColors.accentOverride = state.accentColor;
    return MaterialApp(
      title: '群晖助手',
      debugShowCheckedModeBanner: false,
      themeMode: state.themeMode,
      theme: AppTheme.light(),
      darkTheme: AppTheme.dark(),
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN'), Locale('en', 'US')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: const RootPage(),
      navigatorKey: appNavigatorKey,
      navigatorObservers: [_depthObserver],
      builder: (context, child) {
        // 状态栏图标颜色跟随主题：深色主题用浅色图标，浅色主题用深色图标。
        final isDark = Theme.of(context).brightness == Brightness.dark;
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: SystemUiOverlayStyle(
            statusBarColor: Colors.transparent,
            statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
            statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
            systemNavigationBarColor: Colors.transparent,
            systemNavigationBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
            systemNavigationBarDividerColor: Colors.transparent,
          ),
          child: _buildWithBottomGuard(context, child),
        );
      },
    );
  }

  Widget _buildWithBottomGuard(BuildContext context, Widget? child) {
    final bottom = MediaQuery.of(context).padding.bottom;
    return Stack(
      children: [
        if (child != null) child,
        // 音乐悬浮小按钮：挂在 Navigator 之上，所有路由都可见。
        // 位置随页面形态联动：有底部导航栏时浮在其上，二级页下移到底部，
        // 弹层打开时上移避免被遮盖。
        ListenableBuilder(
          listenable: MiniBarLayout.instance,
          builder: (context, _) {
            final layout = MiniBarLayout.instance;
            // 导航栏高度约 68；无导航栏时只需避开系统底部安全区。
            final offset = layout.sheetOpen
                ? 78.0 + bottom
                : (layout.hasBottomNav ? 78.0 + bottom : bottom + 6);
            return Positioned(
              left: 0,
              right: 0,
              bottom: offset,
              // 限定高度并底部对齐：悬浮条本身按内容自适应高度，
              // 即便某个子组件渲染异常，也不会把整条撑到铺满屏幕。
              height: 96,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: MiniMusicBar(
                onOpen: () {
                  final music = MusicController.instance;
                  final nav = appNavigatorKey.currentState;
                  if (nav == null) return;
                  // 播放列表为空时（例如从通知栏续播、进程重建）退化为单曲，
                  // 保证点悬浮条始终能打开播放页。
                  final tracks = music.playlist.isNotEmpty
                      ? music.playlist
                      : (music.track == null ? null : [music.track!]);
                  if (tracks == null || tracks.isEmpty) return;
                  // 来源（DSM / Navidrome）与是否可分享由 MusicController 记住的
                  // 上次播放上下文决定，播放页会自行读取。
                  nav.push(appRoute(AudioPlayerPage(
                    tracks: tracks,
                    initialIndex: music.playlist.isNotEmpty ? music.index : 0,
                  )));
                },
                ),
              ),
            );
          },
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          height: bottom > 0 ? bottom : 4,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onVerticalDragStart: (_) {},
            onVerticalDragUpdate: (_) {},
            child: const SizedBox.expand(),
          ),
        ),
      ],
    );
  }
}

class RootPage extends StatefulWidget {
  const RootPage({super.key});

  @override
  State<RootPage> createState() => _RootPageState();
}

class _RootPageState extends State<RootPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      NotificationPermission.request();
      context.read<AppState>().boot();
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final Widget child = switch (state.phase) {
      BootPhase.booting => const SplashPage(),
      BootPhase.needLogin => const LoginPage(),
      BootPhase.ready => AppShell(key: ValueKey(state.server?.host ?? 'shell')),
    };
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 380),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      child: child,
    );
  }
}

class SplashPage extends StatelessWidget {
  const SplashPage({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Container(
        decoration: BoxDecoration(gradient: c.background),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const BrandMark(size: 84),
              const SizedBox(height: 22),
              Text('群晖助手', style: context.texts.headlineMedium),
              const SizedBox(height: 8),
              Text('正在连接你的私有云…', style: context.texts.bodySmall?.copyWith(color: c.textTertiary)),
              const SizedBox(height: 28),
              SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2.4, color: c.primary),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
