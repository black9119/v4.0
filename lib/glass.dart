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
    if (colorful) {
      // iOS 去电原生背景是「四角彩色渐变」：左上蓝、右上深红、左下红紫、右下青绿。
      // 用两条对角渐变叠加近似：主渐变 左上蓝→中央紫红→右下青绿，副渐变 右上深红→左下红紫。
      return DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: <Color>[
              Color(0xFF1F354B), // 左上深蓝
              Color(0xFF7F354E), // 中央紫红
              Color(0xFF591523), // 红
              Color(0xFF1A4950), // 右下青绿
            ],
            stops: <double>[0.0, 0.42, 0.66, 1.0],
          ),
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topRight,
              end: Alignment.bottomLeft,
              colors: <Color>[
                Color(0x80321415), // 右上深红（半透明叠加）
                Color(0x00000000), // 中央保持主渐变
                Color(0x8059152E), // 左下红紫（半透明叠加）
              ],
              stops: <double>[0.0, 0.5, 1.0],
            ),
          ),
          child: child,
        ),
      );
    }
    final List<Color> colors = dark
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
          ];
    final List<double> stops = const <double>[0.0, 0.26, 0.62, 1.0];
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: colors,
          stops: stops,
        ),
      ),
      child: child,
    );
  }
}
