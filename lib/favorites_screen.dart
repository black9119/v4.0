import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'app_fonts.dart';
import 'ios_ui.dart';

/// 个人收藏（空态）——按 iOS 原生 Phone 图 4 对齐：
/// 顶栏高 44，标题居中 17pt 半粗体，右侧蓝色加号；
/// 空态「无个人收藏」26pt #666666，位于整屏垂直中心。
class FavoritesView extends StatelessWidget {
  const FavoritesView({super.key});

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: <Widget>[
        Positioned.fill(
          child: Center(
            child: Transform.translate(
              offset: const Offset(0, 14.5),
              child: const Text(
                '无个人收藏',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: IosTheme.dimGrey,
                  fontFamily: AppFonts.family,
                  fontFamilyFallback: AppFonts.fallback,
                  fontSize: 26,
                  fontWeight: FontWeight.w400,
                  height: 1.0,
                  letterSpacing: 0,
                ),
              ),
            ),
          ),
        ),
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: 44,
          child: Stack(
            alignment: Alignment.center,
            children: <Widget>[
              const Text(
                '个人收藏',
                style: TextStyle(
                  color: Colors.white,
                  fontFamily: AppFonts.family,
                  fontFamilyFallback: AppFonts.fallback,
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  height: 1.0,
                  letterSpacing: 0,
                ),
              ),
              Positioned(
                right: 19.25,
                top: 0,
                bottom: 0,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {},
                  child: const Center(
                    child: Icon(
                      CupertinoIcons.add,
                      color: IosTheme.blue,
                      size: 24,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}