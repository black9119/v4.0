import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ios_voice_controller/dialer_screen.dart';

/// 拨号页几何自检：按用户原生截图（414×736pt）实测值核对关键元素位置。
/// 期望值来自原图 1242×2208 @3x 逐像素换算，容差 3pt。
void main() {
  Future<Map<String, Rect>> layout(WidgetTester tester, Size pt) async {
    tester.view.physicalSize = Size(pt.width * 3, pt.height * 3);
    tester.view.devicePixelRatio = 3.0;
    // 模拟 iPhone 状态栏 20pt（真机 body 顶就从这里开始）
    tester.view.padding = const FakeViewPadding(top: 60);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: DialerScreen()));
    await tester.pumpAndSettle();
    for (final String k in <String>['1', '8', '7', '0']) {
      await tester.tap(find.text(k).first);
      await tester.pump();
    }
    await tester.pumpAndSettle();
    return <String, Rect>{
      'number': tester.getRect(find.text('187 0')),
      // 「添加号码」已是原生字形位图（固定文案），按 key 取
      'addNumber': tester.getRect(find.byKey(const ValueKey<String>('addNumber'))),
      'key1': tester.getRect(find.text('1').first),
      'key0': tester.getRect(find.text('0').first),
    };
  }

  testWidgets('414x736（用户截图机型）关键位置与原生实测一致', (WidgetTester t) async {
    final Map<String, Rect> r = await layout(t, const Size(414, 736));
    // ignore: avoid_print
    print('number=${r['number']} add=${r['addNumber']} key1=${r['key1']} key0=${r['key0']}');
    expect(t.takeException(), isNull);
    // 测试环境无状态栏/SafeArea，所以这里量到的是 body 相对值。
    // 真机上 body 顶 = 状态栏 20pt，号码 Text 顶 = 20+41.8 = 61.8，字形顶 67（原生实测 67）。
    expect((r['number']!.top - 61.8).abs() < 3, true, reason: '号码顶偏移');
    expect((r['number']!.height - 36).abs() < 1.5, true, reason: '号码行高');
    // 「添加号码」顶 = 41.8 + 36 + 12 = 89.8（真机 +20 = 109.8，原生字形顶 112）
    expect((r['addNumber']!.top - 109.8).abs() < 3, true, reason: '添加号码偏移');
    // 拨出键顶 = 41.8+36+12+22+42.2+385+16 = 555（真机 +20 = 575，圆心 616 = 原生 616.5）
    final Rect call = t.getRect(find.byWidgetPredicate((Widget w) =>
        w is Container &&
        w.decoration is BoxDecoration &&
        (w.decoration as BoxDecoration).color == const Color(0xFF30D158)));
    // ignore: avoid_print
    print('call=$call');
    expect((call.top - 575).abs() < 4, true, reason: '拨出键顶偏移');
    expect((call.center.dy - 616.5).abs() < 4, true, reason: '拨出键圆心偏移');
  });

  testWidgets('375x667（iPhone 7）不溢出', (WidgetTester t) async {
    final Map<String, Rect> r = await layout(t, const Size(375, 667));
    // ignore: avoid_print
    print('[375x667] number=${r['number']} key1=${r['key1']} key0=${r['key0']}');
    expect(t.takeException(), isNull);
    expect(r['key0']!.bottom < 667, true, reason: '键盘压到屏幕底');
  });

  testWidgets('320x568（最小屏）不溢出', (WidgetTester t) async {
    final Map<String, Rect> r = await layout(t, const Size(320, 568));
    // ignore: avoid_print
    print('[320x568] number=${r['number']} key1=${r['key1']} key0=${r['key0']}');
    expect(t.takeException(), isNull);
    expect(r['key0']!.bottom < 568, true, reason: '键盘压到屏幕底');
  });
}
