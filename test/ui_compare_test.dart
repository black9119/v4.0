import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:ios_voice_controller/app_fonts.dart';
import 'package:ios_voice_controller/glass.dart';
import 'package:ios_voice_controller/pressable.dart';

const Color _dim = Color(0x66FFFFFF);
const Color _red = Color(0xFFFF3B30);

Future<void> _loadFonts() async {
  Future<ByteData> read(String p) async =>
      ByteData.sublistView(await File(p).readAsBytes());
  const String fdir = '/home/user/fonts_for_test';
  final FontLoader display = FontLoader('.SF UI Display')
    ..addFont(read('$fdir/SF-Pro-Display-Regular.otf'));
  await display.load();
  final FontLoader text = FontLoader('.SF UI Text')
    ..addFont(read('$fdir/SF-Pro-Text-Regular.otf'));
  await text.load();
  final FontLoader cjk = FontLoader('PingFang SC')
    ..addFont(read('$fdir/PingFangSC-Regular.otf'));
  await cjk.load();
  final FontLoader icons = FontLoader('packages/cupertino_icons/CupertinoIcons')
    ..addFont(read(
        '/home/user/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.8/assets/CupertinoIcons.ttf'));
  await icons.load();
}

// 与 ACallScreen._buildCallUI 布局逐行一致（仅状态参数化、无副作用）
class _CallPreview extends StatelessWidget {
  final bool connected;
  final String number;
  final String timeText;

  static const Color _red = Color(0xFFFF3B30);
  static const Color _dimText = Color(0x33FFFFFF);
  static const Color _dimIcon = Color(0x0EFFFFFF);
  static const Color _activeGreen = Color(0xFF34C759);
  static const double _btnCircle = 85;
  static const double _hangUpCircle = 82.2;
  static const double _btnLabelSize = 16;
  static const double _btnLabelGap = 4.6;

  const _CallPreview({
    required this.connected,
    required this.number,
    required this.timeText,
  });

  Widget _numberHeader() {
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              number,
              maxLines: 1,
              style: const TextStyle(
                color: Colors.white,
                fontFamily: AppFonts.displayFamily,
                fontFamilyFallback: AppFonts.fallback,
                fontSize: 36,
                fontWeight: FontWeight.w400,
                letterSpacing: 0.3,
              ),
            ),
          ),
        ),
        const SizedBox(height: 1),
        Text(
          timeText,
          style: const TextStyle(
            color: Colors.white,
            fontFamily: AppFonts.displayFamily,
            fontFamilyFallback: AppFonts.fallback,
            fontSize: 20,
          ),
        ),
      ],
    );
  }

  Widget _actionBtn(
    String bg,
    String icon,
    double iconW,
    double iconH,
    String label,
    VoidCallback? onTap, {
    bool active = false,
    double dx = 0,
    double dy = 0,
    double letterSpacing = 0,
  }) {
    final bool enabled = onTap != null;
    return Pressable(
      onTap: onTap,
      pressedScale: 0.93,
      child: Column(
        children: <Widget>[
          SizedBox(
            width: _btnCircle,
            height: _btnCircle,
            child: Stack(
              alignment: Alignment.center,
              children: <Widget>[
                Positioned.fill(
                  child: Image.asset(
                    bg,
                    fit: BoxFit.fill,
                    filterQuality: FilterQuality.high,
                  ),
                ),
                Transform.translate(
                  offset: Offset(dx, dy),
                  child: Image.asset(
                    icon,
                    width: iconW,
                    height: iconH,
                    color: !enabled
                        ? _dimIcon
                        : (active ? _activeGreen : Colors.white),
                    colorBlendMode: BlendMode.srcIn,
                    filterQuality: FilterQuality.high,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: _btnLabelGap),
          Text(
            label,
            style: TextStyle(
              color: enabled ? Colors.white : _dimText,
              fontFamily: AppFonts.family,
              fontFamilyFallback: AppFonts.fallback,
              fontSize: _btnLabelSize,
              letterSpacing: letterSpacing,
            ),
          ),
        ],
      ),
    );
  }

  Widget _actionGrid() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 50.5),
      child: Column(
        children: <Widget>[
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              _actionBtn('assets/ui/icons/btnbg_r1c1.png', 'assets/ui/icons/ic_mute.png',
                  22.33, 36.0, '静音', () {},
                  dx: 1.0, dy: -0.2),
              _actionBtn('assets/ui/icons/btnbg_r1c2.png', 'assets/ui/icons/ic_keypad.png',
                  30.67, 31.0, '拨号键盘', () {},
                  dx: 0.2, dy: -0.3),
              _actionBtn(
                  'assets/ui/icons/btnbg_r1c3.png', 'assets/ui/icons/ic_speaker.png',
                  38.67, 32.0, '免提', () {},
                  dx: -0.5, dy: -0.5),
            ],
          ),
          const SizedBox(height: 19.5),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              _actionBtn(
                  connected
                      ? 'assets/ui/icons/btnbg_r2c1.png'
                      : 'assets/ui/icons/btnbg_r2c1_dim.png',
                  'assets/ui/icons/ic_add.png',
                  26.67,
                  28.67,
                  '添加通话',
                  connected ? () {} : null,
                  dx: 0.2,
                  dy: -0.5),
              _actionBtn(
                  connected
                      ? 'assets/ui/icons/btnbg_r2c2.png'
                      : 'assets/ui/icons/btnbg_r2c2_dim.png',
                  'assets/ui/icons/ic_facetime.png',
                  30.67,
                  18.67,
                  'FaceTime',
                  connected ? () {} : null,
                  dx: 0.2,
                  dy: -0.5, letterSpacing: -0.35),
              _actionBtn('assets/ui/icons/btnbg_r2c3.png', 'assets/ui/icons/ic_contacts.png',
                  39.67, 27.33, '通讯录', () {}),
            ],
          ),
        ],
      ),
    );
  }

  Widget _hangUp() {
    return Pressable(
      onTap: () {},
      pressedScale: 0.93,
      child: Container(
        width: _hangUpCircle,
        height: _hangUpCircle,
        alignment: Alignment.center,
        decoration: const BoxDecoration(
          color: _red,
          shape: BoxShape.circle,
        ),
        child: Transform.translate(
          offset: const Offset(0, -1.8),
          child: Image.asset(
            'assets/ui/icons/ic_handset.png',
            width: 40,
            height: 14,
            filterQuality: FilterQuality.high,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MediaQuery(
      data: const MediaQueryData(
        padding: EdgeInsets.only(top: 20),
        size: Size(414, 736),
      ),
      child: CallBackground(
        colorful: true,
        child: SafeArea(
          child: Column(
            children: <Widget>[
              const SizedBox(height: 34),
              _numberHeader(),
              const Spacer(),
              _actionGrid(),
              const SizedBox(height: 90),
              _hangUp(),
              const SizedBox(height: 78.4),
            ],
          ),
        ),
      ),
    );
  }
}

void main() {
  final TestWidgetsFlutterBinding binding =
      TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    // 字体真实 I/O 必须在 runAsync 内完成，否则首帧截到占位符
    await binding.runAsync(() async {
      await _loadFonts();
    });
  });

  Future<void> render(
    WidgetTester tester, {
    required bool connected,
    required String number,
    required String timeText,
    required String name,
  }) async {
    // 预热背景图与图标 asset，避免首帧异步加载未完成就截图
    await tester.runAsync(() async {
      await rootBundle.load('assets/ui/call_bg.png');
      for (final String p in const <String>[
        'assets/ui/icons/btnbg_r1c1.png',
        'assets/ui/icons/btnbg_r1c2.png',
        'assets/ui/icons/btnbg_r1c3.png',
        'assets/ui/icons/btnbg_r2c1.png',
        'assets/ui/icons/btnbg_r2c2.png',
        'assets/ui/icons/btnbg_r2c3.png',
        'assets/ui/icons/btnbg_r2c1_dim.png',
        'assets/ui/icons/btnbg_r2c2_dim.png',
        'assets/ui/icons/ic_mute.png',
        'assets/ui/icons/ic_keypad.png',
        'assets/ui/icons/ic_speaker.png',
        'assets/ui/icons/ic_add.png',
        'assets/ui/icons/ic_facetime.png',
        'assets/ui/icons/ic_contacts.png',
        'assets/ui/icons/ic_handset.png',
      ]) {
        await rootBundle.load(p);
      }
    });
    tester.view.devicePixelRatio = 3.0;
    tester.view.physicalSize = const Size(1242, 2208);
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AppFonts.family),
      home: Scaffold(
        backgroundColor: Colors.white,
        body: _CallPreview(
          connected: connected,
          number: number,
          timeText: timeText,
        ),
      ),
    ));
    // AssetImage 是异步解码，先完整预加载进 imageCache 再截图
    await tester.runAsync(() async {
      for (final String p in const <String>[
        'assets/ui/call_bg.png',
        'assets/ui/icons/btnbg_r1c1.png',
        'assets/ui/icons/btnbg_r1c2.png',
        'assets/ui/icons/btnbg_r1c3.png',
        'assets/ui/icons/btnbg_r2c1.png',
        'assets/ui/icons/btnbg_r2c2.png',
        'assets/ui/icons/btnbg_r2c3.png',
        'assets/ui/icons/btnbg_r2c1_dim.png',
        'assets/ui/icons/btnbg_r2c2_dim.png',
        'assets/ui/icons/ic_mute.png',
        'assets/ui/icons/ic_keypad.png',
        'assets/ui/icons/ic_speaker.png',
        'assets/ui/icons/ic_add.png',
        'assets/ui/icons/ic_facetime.png',
        'assets/ui/icons/ic_contacts.png',
        'assets/ui/icons/ic_handset.png',
      ]) {
        await precacheImage(
          AssetImage(p),
          tester.element(find.byType(MaterialApp)),
        );
      }
    });
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/$name.png'),
    );
  }

  testWidgets('A端未接听', (tester) async {
    await render(tester,
        connected: false, number: '10086', timeText: '正在呼叫...', name: 'a_connecting');
  });

  testWidgets('A端已接听', (tester) async {
    await render(tester,
        connected: true, number: '10086', timeText: '00:02', name: 'a_connected');
  });
}
