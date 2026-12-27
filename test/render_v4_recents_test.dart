import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:ios_voice_controller/dialer_screen.dart';

/// 把「最近通话」页真实渲染成 1242×2208，用于和用户的原生截图逐像素比对。
/// 字体用真 SF Pro（/tmp/sfpro），中文用 Noto（Linux 无苹方）。
void main() {
  const String sf = '/tmp/sfpro';
  const String cjk = '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc';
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

  testWidgets('渲染 4.0.50 最近通话页', (WidgetTester tester) async {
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
    await load('packages/cupertino_icons/CupertinoIcons', <String>[cupertino]);
    await load('CupertinoIcons', <String>[cupertino]);
    await load('MaterialIcons', <String>[material]);

    final int now = DateTime.now().millisecondsSinceEpoch;
    SharedPreferences.setMockInitialValues(<String, Object>{
      'call_records': <String>[
        '{"id":"1","number":"085188967675","time":${now - 86400000},"duration":0,"answered":false,"direction":"in"}',
        '{"id":"2","number":"13031627230","time":${now - 2 * 86400000},"duration":0,"answered":true,"direction":"in"}',
        '{"id":"3","number":"19011595476","time":${now - 2 * 86400000},"duration":0,"answered":false,"direction":"in"}',
        '{"id":"4","number":"17521653231","time":${now - 2 * 86400000},"duration":32,"answered":true,"direction":"out"}',
        '{"id":"5","number":"10086","time":${now - 2 * 86400000},"duration":10,"answered":true,"direction":"out"}',
        '{"id":"6","number":"10010","time":${now - 2 * 86400000},"duration":8,"answered":true,"direction":"out"}',
        '{"id":"7","number":"10086","time":${now - 49 * 86400000},"duration":3,"answered":true,"direction":"out"}',
        '{"id":"8","number":"10010","time":${now - 49 * 86400000},"duration":4,"answered":true,"direction":"out"}',
        '{"id":"9","number":"17521653231","time":${now - 49 * 86400000},"duration":20,"answered":true,"direction":"out"}',
        '{"id":"10","number":"18854217474","time":${now - 49 * 86400000},"duration":20,"answered":true,"direction":"out"}',
      ],
    });

    tester.view.physicalSize = const Size(1242, 2208);
    tester.view.devicePixelRatio = 3.0;
    tester.view.padding = const FakeViewPadding(top: 60);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const MaterialApp(
        debugShowCheckedModeBanner: false, home: DialerScreen()));
    await tester.pumpAndSettle();
    // 切到「最近通话」Tab
    await tester.tap(find.text('最近通话').last);
    await tester.pumpAndSettle();
    // 等归属地异步查询落定
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 900));
    });
    await tester.pumpAndSettle();

    await expectLater(find.byType(DialerScreen),
        matchesGoldenFile('/tmp/v4_recents.png'));
  });
}
