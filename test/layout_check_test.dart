import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ios_voice_controller/app_fonts.dart';
import 'package:ios_voice_controller/dialer_screen.dart';

Widget wrap(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.black,
        fontFamily: AppFonts.family,
        fontFamilyFallback: AppFonts.fallback,
      ),
      home: child,
    );

void main() {
  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));
  for (final List<double> sz in <List<double>>[
    <double>[414, 896],
    <double>[375, 667],
    <double>[320, 568],
  ]) {
    testWidgets('dialer fits ${sz[0].toInt()}x${sz[1].toInt()}', (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(Size(sz[0], sz[1]));
      tester.view.devicePixelRatio = 1.0;
      tester.view.padding = FakeViewPadding(top: sz[1] >= 812 ? 44 : 20, bottom: sz[1] >= 812 ? 34 : 0);
      addTearDown(() {
        tester.view.reset();
        tester.binding.setSurfaceSize(null);
      });
      await tester.pumpWidget(wrap(const DialerScreen()));
      await tester.pumpAndSettle();
      await expectLater(find.byType(DialerScreen), matchesGoldenFile('goldens/dialer_${sz[0].toInt()}x${sz[1].toInt()}.png'));
      for (final String tab in <String>['个人收藏', '最近通话', '通讯录', '语音留言']) {
        await tester.tap(find.text(tab));
        await tester.pumpAndSettle();
      }
      // 返回拨号键盘输入一串数字，验证号码行/删除键
      await tester.tap(find.text('拨号键盘'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('1'));
      await tester.tap(find.text('3'));
      await tester.tap(find.text('9'));
      await tester.pumpAndSettle();
      await expectLater(find.byType(DialerScreen), matchesGoldenFile('goldens/dialer_input_${sz[0].toInt()}x${sz[1].toInt()}.png'));
    });
  }
}
