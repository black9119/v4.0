import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'app_fonts.dart';
import 'ios_ui.dart';

/// 通讯录（无数据，保留原生结构）——按 iOS 原生 Phone 图 7 对齐：
/// 返回「列表」/加号、大标题 iPhone、搜索框、我的名片行、右侧 A-Z 索引。
class ContactsView extends StatelessWidget {
  const ContactsView({super.key});

  static const List<String> _letters = <String>[
    'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M',
    'N', 'O', 'P', 'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z', '#',
  ];

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: <Widget>[
        // 顶部导航：‹ 列表（左）、＋（右）
        Positioned(
          left: 4,
          top: 6,
          height: 32,
          child: Center(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {},
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Transform.translate(
                    offset: const Offset(0, 0.75),
                    child: const Icon(CupertinoIcons.chevron_back, color: IosTheme.blue, size: 30),
                  ),
                  const SizedBox(width: 0.5),
                  const Text('列表', style: IosTheme.navBlue),
                ],
              ),
            ),
          ),
        ),
        Positioned(
          right: 19.25,
          top: 6,
          height: 32,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {},
            child: const Center(
              child: Icon(CupertinoIcons.add, color: IosTheme.blue, size: 24),
            ),
          ),
        ),

        // 大标题 iCloud（iOS 18 通讯录默认群组标题）
        const Positioned(
          left: 20,
          top: 46,
          child: Text('iCloud', style: IosTheme.largeTitle),
        ),

        // 搜索框
        const Positioned(
          left: 20,
          right: 20,
          top: 97,
          height: 36,
          child: IosSearchBar(),
        ),

        // 搜索框下分隔线 y=196（左右各 20pt 缩进）
        Positioned(
          left: 20,
          right: 20,
          top: 148,
          height: 0.5,
          child: Container(color: IosTheme.separator),
        ),

        // 我的名片行：高 80.5，头像 60pt（x16）、文字 x92
        Positioned(
          left: 16,
          right: 20,
          top: 148,
          height: 80.5,
          child: Row(
            children: <Widget>[
              const NativeAvatar(size: 60),
              const SizedBox(width: 15),
              Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: const <Widget>[
                  Text(
                    '我的名片',
                    style: TextStyle(
                      color: Colors.white,
                      fontFamily: AppFonts.family,
                      fontFamilyFallback: AppFonts.fallback,
                      fontSize: 20,
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                      letterSpacing: 0,
                    ),
                  ),
                  SizedBox(height: 2),
                  Text(
                    '我的名片',
                    style: TextStyle(
                      color: IosTheme.grey,
                      fontFamily: AppFonts.family,
                      fontFamilyFallback: AppFonts.fallback,
                      fontSize: 13,
                      fontWeight: FontWeight.w400,
                      height: 1.2,
                      letterSpacing: 0,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),

        // 空态提示（位于我的名片下方剩余区域中心）
        const Positioned(
          left: 0,
          right: 0,
          top: 229,
          bottom: 0,
          child: Center(
            child: Text(
              '暂无联系人',
              style: TextStyle(
                color: IosTheme.dimGrey,
                fontFamily: AppFonts.family,
                fontFamilyFallback: AppFonts.fallback,
                fontSize: 20,
                fontWeight: FontWeight.w400,
                height: 1.0,
                letterSpacing: 0,
              ),
            ),
          ),
        ),

        // 右侧 A-Z # 索引：固定 27 行、行距 14.04pt。
        // XR 上从 y≈267.3 开始（与原生截图 A 对齐）；小屏自动上移避免溢出。
        Positioned(
          right: 0,
          top: 0,
          bottom: 0,
          width: 16,
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints c) {
              final double top = math.min(267.3, c.maxHeight - 379.0 - 8.0);
              return Padding(
                padding: EdgeInsets.only(top: top),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: _letters
                      .map(
                        (String letter) => SizedBox(
                          height: 14.04,
                          child: Center(
                            child: Text(
                              letter,
                              style: const TextStyle(
                                color: IosTheme.blue,
                                fontFamily: AppFonts.family,
                                fontFamilyFallback: AppFonts.fallback,
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                height: 1.0,
                                letterSpacing: 0,
                              ),
                            ),
                          ),
                        ),
                      )
                      .toList(),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}