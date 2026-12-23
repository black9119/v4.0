import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'app_fonts.dart';

/// iOS 原生 Phone 界面的共用色值 / 控件。
/// 浅色模式（iOS 12 无深色模式，原生 Phone 为白色背景）。
class IosTheme {
  static const Color blue = Color(0xFF007AFF); // iOS 系统蓝
  static const Color grey = Color(0xFF8A8A8E); // systemGray
  static const Color dimGrey = Color(0xFF8A8A8E);
  static const Color red = Color(0xFFFF3B30);
  static const Color field = Color(0xFFEEEEF0); // 搜索框/分段控件浅灰底
  static const Color separator = Color(0xFFE5E5EA); // 浅色分隔线

  static const TextStyle navBlue = TextStyle(
    color: blue,
    fontFamily: AppFonts.family,
    fontFamilyFallback: AppFonts.fallback,
    fontSize: 17,
    fontWeight: FontWeight.w400,
    height: 1.0,
    letterSpacing: 0,
  );

  static const TextStyle largeTitle = TextStyle(
    color: Colors.black,
    fontFamily: AppFonts.displayFamily,
    fontFamilyFallback: AppFonts.fallback,
    fontSize: 34,
    fontWeight: FontWeight.w700,
    height: 1.0,
    letterSpacing: 0,
  );
}

/// 原生搜索框：374×36pt，圆角 10，底色 #1C1C1E。
/// 左放大镜 18pt、占位「搜索」17pt、右麦克风。
class IosSearchBar extends StatelessWidget {
  final TextEditingController? controller;
  final ValueChanged<String>? onChanged;

  const IosSearchBar({super.key, this.controller, this.onChanged});

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: IosTheme.field,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: <Widget>[
          const SizedBox(
            width: 16,
            child: Center(
              child: Icon(CupertinoIcons.search, color: IosTheme.grey, size: 20),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: controller == null
                ? const Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '搜索',
                      style: TextStyle(
                        color: IosTheme.grey,
                        fontFamily: AppFonts.family,
                        fontFamilyFallback: AppFonts.fallback,
                        fontSize: 17,
                        fontWeight: FontWeight.w400,
                        height: 1.0,
                        letterSpacing: 0,
                      ),
                    ),
                  )
                : TextField(
                    controller: controller,
                    onChanged: onChanged,
                    style: const TextStyle(
                      color: Colors.black,
                      fontFamily: AppFonts.family,
                      fontFamilyFallback: AppFonts.fallback,
                      fontSize: 17,
                      height: 1.2,
                    ),
                    cursorColor: IosTheme.blue,
                    decoration: const InputDecoration(
                      isDense: true,
                      isCollapsed: true,
                      contentPadding: EdgeInsets.zero,
                      border: InputBorder.none,
                      hintText: '搜索',
                      hintStyle: TextStyle(
                        color: IosTheme.grey,
                        fontFamily: AppFonts.family,
                        fontFamilyFallback: AppFonts.fallback,
                        fontSize: 17,
                        height: 1.2,
                      ),
                    ),
                  ),
          ),
          SizedBox(
            width: 20,
            child: Center(
              child: Transform.translate(
                offset: const Offset(1.5, 0),
                child: const Icon(CupertinoIcons.mic, color: IosTheme.grey, size: 19),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 原生联系人默认头像：灰蓝渐变圆底 + 白色人像剪影。
/// 原生实测 45pt（最近通话）/ 60pt（我的名片）。
class NativeAvatar extends StatelessWidget {
  final double size;

  const NativeAvatar({super.key, this.size = 45});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: const _NativeAvatarPainter()),
    );
  }
}

class _NativeAvatarPainter extends CustomPainter {
  const _NativeAvatarPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final double w = size.width;
    final double h = size.height;
    final Offset center = Offset(w / 2, h / 2);
    final double radius = w / 2;

    canvas.save();
    canvas.clipPath(Path()..addOval(Rect.fromCircle(center: center, radius: radius)));

    final Paint bg = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[Color(0xFFA6ADB8), Color(0xFF8A8C95)],
      ).createShader(Rect.fromCircle(center: center, radius: radius));
    canvas.drawCircle(center, radius, bg);

    final Paint white = Paint()..color = Colors.white;
    // 头：直径约 15pt（45pt 头像基准），圆心偏上
    canvas.drawCircle(
      Offset(w * 0.5, h * (17.5 / 45.0)),
      w * (7.6 / 45.0),
      white,
    );
    // 肩：白色椭圆，底部在圆内留一点灰边
    final double s = w / 45.0;
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(w * 0.5, 35.5 * s),
        width: 27.0 * s,
        height: 14.5 * s,
      ),
      white,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _NativeAvatarPainter oldDelegate) => false;
}