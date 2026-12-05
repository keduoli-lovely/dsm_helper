import 'package:dsm_helper/dsm/models.dart';
import 'package:dsm_helper/pages/login_page.dart';
import 'package:dsm_helper/state/app_state.dart';
import 'package:dsm_helper/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('需要两步验证且高级设置展开时应折叠', () {
    expect(shouldCollapseAdvanced(needOtp: true, advanced: true), true);
    expect(shouldCollapseAdvanced(needOtp: true, advanced: false), false);
    expect(shouldCollapseAdvanced(needOtp: false, advanced: true), false);
    expect(shouldCollapseAdvanced(needOtp: false, advanced: false), false);
  });

  testWidgets('需要两步验证时显示动态码与后续无需验证且高级设置默认折叠', (tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    addTearDown(tester.view.resetPhysicalSize);
    SharedPreferences.setMockInitialValues({});
    final state = await AppState.load();
    state.needOtp = true;
    state.bootError = '需要两步验证动态码，请在下方输入动态码';

    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: state,
      child: MaterialApp(theme: AppTheme.light(), home: const LoginPage()),
    ));
    await tester.pump();

    expect(find.text('该账号已开启两步验证，请输入验证器中的 6 位动态码'), findsOneWidget);
    expect(find.text('动态码'), findsOneWidget);
    expect(find.text('验证并登录'), findsOneWidget);
    expect(find.text('后续无需验证'), findsOneWidget);
    // 高级设置默认折叠（AnimatedCrossFade 显示第一个 child）。
    expect(
      tester.widget<AnimatedCrossFade>(find.byType(AnimatedCrossFade)).crossFadeState,
      CrossFadeState.showFirst,
    );
  });

  testWidgets('点击已保存设备：HTTPS 跟随设备、密码填入、三个开关保持用户修改', (tester) async {
    tester.view.physicalSize = const Size(1200, 2600);
    addTearDown(tester.view.resetPhysicalSize);
    SharedPreferences.setMockInitialValues({});
    final state = await AppState.load();

    const current = DsmServer(host: '10.0.0.1', port: '5000', account: 'cur', https: false);
    const saved = DsmServer(
      host: '10.0.0.9',
      port: '5001',
      https: true,
      trustSelfSigned: false,
      account: 'saved',
      password: 'saved-password',
      autoLogin: false,
      rememberPassword: true,
      trustDevice: true,
    );
    // 当前设备是 HTTP；列表里第二台是 HTTPS 且记住了密码。
    state.server = current;
    state.servers = [current, saved];

    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: state,
      child: MaterialApp(theme: AppTheme.light(), home: const LoginPage()),
    ));
    await tester.pump();

    // 展开高级设置并关闭「记住密码」（用户修改）。
    await tester.tap(find.text('高级设置'));
    await tester.pumpAndSettle();
    Finder switchesInAdvanced() => find.descendant(
          of: find.byType(AnimatedCrossFade),
          matching: find.byType(Switch),
        );
    final switches = switchesInAdvanced();
    // 当前 HTTPS=false：展开页内为 HTTPS(0)、自动登录(1)、记住密码(2)、后续无需验证(3)。
    expect(switches, findsNWidgets(4));
    expect(tester.widget<Switch>(switches.at(2)).value, true, reason: '记住密码默认开启');
    await tester.tap(switches.at(2));
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(switches.at(2)).value, false);

    // 点击已保存的 HTTPS 设备。
    final savedTile = find.textContaining('saved@10.0.0.9:5001');
    await tester.scrollUntilVisible(savedTile, 300, scrollable: find.byType(Scrollable).first);
    await tester.tap(savedTile);
    await tester.pumpAndSettle();

    // HTTPS 跟随设备变为开启，因此多出「忽略证书校验」开关。
    final switchesAfter = switchesInAdvanced();
    expect(tester.widget<Switch>(switchesAfter.at(0)).value, true, reason: 'HTTPS 应跟随设备开启');
    // 三个开关保持用户修改，不被设备值覆盖：自动登录(2)、记住密码(3)、后续无需验证(4)。
    expect(tester.widget<Switch>(switchesAfter.at(2)).value, false, reason: '自动登录应保持当前值');
    expect(tester.widget<Switch>(switchesAfter.at(3)).value, false, reason: '记住密码应保持用户的修改');
    // 连接信息与密码已填入。
    expect(tester.widget<TextField>(find.byType(TextField).at(2)).controller!.text, 'saved');
    expect(tester.widget<TextField>(find.byType(TextField).at(3)).controller!.text, 'saved-password',
        reason: '记住过密码的设备应自动填入密码');
  });
}
