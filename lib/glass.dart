import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// 圆形毛玻璃按钮底（iOS 通话页按钮质感）
class GlassCircle extends StatelessWidget {
  final double size;
  final Widget child;
  final Color tint;
  final double blur;

  const GlassCircle({
    super.key,
    required this.size,
    required this.child,
    this.tint = const Color(0x21FFFFFF),
    this.blur = 22,
  });

  @override
  Widget build(BuildContext context) {
    return ClipOval(
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: blur, sigmaY: blur),
        child: Container(
          width: size,
          height: size,
          color: tint,
          alignment: Alignment.center,
          child: child,
        ),
      ),
    );
  }
}

/// 圆角毛玻璃面板（B 端变声面板）
class GlassPanel extends StatelessWidget {
  final Widget child;
  final BorderRadius radius;
  final Color tint;
  final double blur;

  const GlassPanel({
    super.key,
    required this.child,
    this.radius = const BorderRadius.all(Radius.circular(14)),
    this.tint = const Color(0x14FFFFFF),
    this.blur = 26,
  });

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: radius,
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: blur, sigmaY: blur),
        child: Container(color: tint, child: child),
      ),
    );
  }
}

/// 通话页背景（自适应系统深浅色：iOS 12 恒浅色→白，iOS 18 跟随系统）
/// `colorful=true` 时用 iOS 去电原生彩色渐变（深蓝→灰紫→紫红），供 A 端对齐 iOS 12 截图。
class CallBackground extends StatelessWidget {
  final Widget child;
  final bool colorful;

  const CallBackground({super.key, required this.child, this.colorful = false});

  @override
  Widget build(BuildContext context) {
    final bool dark =
        MediaQuery.of(context).platformBrightness == Brightness.dark;
    final List<Color> colors = colorful
        ? const <Color>[
            Color(0xFF1D3249), // 左上深蓝
            Color(0xFF423E46), // 中间灰紫
            Color(0xFF5A3050), // 右下紫红
          ]
        : (dark
            ? const <Color>[
                Color(0xFF3C3C41),
                Color(0xFF2C2C30),
                Color(0xFF1C1C1E),
                Color(0xFF161618),
              ]
            : const <Color>[
                Color(0xFFFFFFFF),
                Color(0xFFFFFFFF),
                Color(0xFFFFFFFF),
                Color(0xFFF2F2F7),
              ]);
    final List<double> stops = colorful
        ? const <double>[0.0, 0.5, 1.0]
        : const <double>[0.0, 0.26, 0.62, 1.0];
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: colorful ? Alignment.topLeft : Alignment.topCenter,
          end: colorful ? Alignment.bottomRight : Alignment.bottomCenter,
          colors: colors,
          stops: stops,
        ),
      ),
      child: child,
    );
  }
}
