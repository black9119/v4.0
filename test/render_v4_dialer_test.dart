import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:ios_voice_controller/dialer_screen.dart';

/// 把 5.0.9 的拨号页真实渲染成 1242×2208 PNG，用于和用户的原生截图逐像素对比。
///
/// 字体策略（Linux 上没有 iOS 系统字体）：
///   .SF UI Display / .SF UI Text  ← 真正的 SF Pro（OTF，跳过明文 8.7MB 不入库）
///   PingFang SC                   ← Noto Sans CJK SC
///   CupertinoIcons / MaterialIcons ← Flutter 自带
/// 布局、字号、间距、颜色、图标全部走 5.0.9 的真实代码。
void main() {
  const String sf = '/tmp/sfpro';
  const String cjk =
      '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc';
  const String cupertino =
      '/home/user/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.8/assets/CupertinoIcons.ttf';
  const String material =
      '/home/user/flutter-sdk/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf';

  Future<void> load(String family, List<String> paths) async {
    final FontLoader loader = FontLoader(family);
    for (final String p in paths) {
      final File f = File(p);
      if (!f.existsSync()) continue;
      final Uint8List bytes = f.readAsBytesSync();
      loader.addFont(Future<ByteData>.value(ByteData.view(bytes.buffer)));
    }
    await loader.load();
  }

  testWidgets('渲染 4.0.50 拨号页', (WidgetTester tester) async {
    // 真 SF Pro：宽度与 iOS 原生完全一致（Inter 会宽 13%）
    await load('.SF UI Display', <String>[
      '$sf/SF-Pro-Display-Regular.otf',
      '$sf/SF-Pro-Display-Medium.otf',
      '$sf/SF-Pro-Text-Semibold.otf',
    ]);
    await load('.SF UI Text', <String>[
      '$sf/SF-Pro-Text-Regular.otf',
      '$sf/SF-Pro-Text-Semibold.otf',
    ]);
    await load('PingFang SC', <String>[cjk]);
    // Icon 数据的 fontPackage 是 cupertino_icons，Flutter 实际查找的族名带包前缀
    await load('packages/cupertino_icons/CupertinoIcons', <String>[cupertino]);
    await load('CupertinoIcons', <String>[cupertino]);
    await load('MaterialIcons', <String>[material]);
    await load('packages/material_design_icons_flutter/MaterialIcons', <String>[material]);

    // 未接来电 1 条 → 「最近通话」红点显示 1（与用户截图的状态一致）
    SharedPreferences.setMockInitialValues(<String, Object>{
      'call_records': <String>[
        '{"id":"1","number":"18702141234","time":${DateTime.now().millisecondsSinceEpoch - 600000},"duration":0,"answered":false,"direction":"in"}',
      ],
    });

    tester.view.physicalSize = const Size(1242, 2208);
    tester.view.devicePixelRatio = 3.0;
    tester.view.padding = const FakeViewPadding(top: 60);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const MaterialApp(
        debugShowCheckedModeBanner: false, home: DialerScreen()));
    await tester.pumpAndSettle();
    for (final String k in <String>['1', '8', '7', '0']) {
      await tester.tap(find.text(k).first);
      await tester.pump();
    }
    await tester.pumpAndSettle();

    // 通讯录 Tab 用的是抠图位图，golden 前必须等它解码完成，否则渲成空白
    await tester.runAsync(() async {
      for (final Element e in find.byType(Image).evaluate()) {
        final Image img = e.widget as Image;
        await precacheImage(img.image, e);
      }
    });
    await tester.pumpAndSettle();

    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('/tmp/v4_dialer.png'),
    );
  });
}
