// v4.0.54：免提键「激活态」像素校验。
// 用户给的 iOS 12 原生截图（1242×2208 @3x）实测：白圆 253×252px、黑喇叭 109×88px、
// 图标中心比圆心偏 (-1,-1)px。这里按生产代码 lib/a_call_screen.dart 的 _actionBtn 画法
// 单独渲染激活态按钮，产出 PNG 后由脚本量像素，确认三处几何都对得上。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const double _btnCircle = 85;
const double _btnActiveCircle = 253 / 3.0;

class _SpeakerBtn extends StatelessWidget {
  final bool legacy; // true = 4.0.53 的旧样式（绿图标 + 原圆底图）
  const _SpeakerBtn({this.legacy = false});

  @override
  Widget build(BuildContext context) {
    return Container(
      color: const Color(0xFF1B1030),
      alignment: Alignment.center,
      child: SizedBox(
        width: _btnCircle,
        height: _btnCircle,
        child: Stack(
          alignment: Alignment.center,
          children: <Widget>[
            if (legacy)
              Positioned.fill(
                child: Image.asset('assets/ui/icons/btnbg_r1c3.png',
                    fit: BoxFit.fill, filterQuality: FilterQuality.high),
              )
            else
              Positioned.fill(
                child: Padding(
                  padding: const EdgeInsets.all((_btnCircle - _btnActiveCircle) / 2),
                  child: const DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.white,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ),
            Transform.translate(
              offset: const Offset(-0.5, -0.5),
              child: Image.asset(
                'assets/ui/icons/ic_speaker.png',
                width: 38.67,
                height: 32.0,
                color: legacy ? const Color(0xFF34C759) : Colors.black,
                colorBlendMode: BlendMode.srcIn,
                filterQuality: FilterQuality.high,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

void main() {
  final TestWidgetsFlutterBinding binding =
      TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('免提激活态几何', (tester) async {
    await tester.runAsync(() async {
      await rootBundle.load('assets/ui/icons/ic_speaker.png');
      await rootBundle.load('assets/ui/icons/btnbg_r1c3.png');
    });
    tester.view.devicePixelRatio = 3.0;
    tester.view.physicalSize = const Size(255, 255);
    await tester.pumpWidget(const MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(body: _SpeakerBtn()),
    ));
    await tester.runAsync(() async {
      await precacheImage(
        const AssetImage('assets/ui/icons/ic_speaker.png'),
        tester.element(find.byType(MaterialApp)),
      );
    });
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/speaker_active.png'),
    );
    // 修改前的旧样式（4.0.53：绿图标 + 半透明圆底），用于出「修改前后对比图」
    await tester.pumpWidget(const MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(body: _SpeakerBtn(legacy: true)),
    ));
    await tester.runAsync(() async {
      await precacheImage(const AssetImage('assets/ui/icons/btnbg_r1c3.png'),
          tester.element(find.byType(MaterialApp)));
    });
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/speaker_before.png'),
    );
    final File f = File('test/goldens/speaker_active.png');
    // ignore: avoid_print
    print('golden=${f.absolute.path} exists=${f.existsSync()}');
  });
}
