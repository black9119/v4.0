import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'app_fonts.dart';
import 'globals.dart';
import 'ios_ui.dart';

/// 语音信箱 —— 按 iOS 原生 Phone 图 8 对齐：
/// 导航栏 编辑 / 应答语，大标题 34pt，运营商语音信箱行 + 呼叫胶囊，
/// 「其他」分组与「已删除的留言」行，分隔线 #333333。
class VoicemailView extends StatelessWidget {
  const VoicemailView({super.key});

  static const Color _line = Color(0xFF333333);

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: <Widget>[
        // 顶部导航行（高 44，中心 y=70）
        const Positioned(
          left: 20,
          top: 0,
          height: 44,
          child: Center(
            child: Text('编辑', style: IosTheme.navBlue),
          ),
        ),
        const Positioned(
          right: 20,
          top: 0,
          height: 44,
          child: Center(
            child: Text('应答语', style: IosTheme.navBlue),
          ),
        ),

        // 大标题「语音信箱」
        const Positioned(
          left: 20,
          top: 44,
          child: Text('语音信箱', style: IosTheme.largeTitle),
        ),

        // 标题下分隔线：x 34 → 右边缘，y 144
        Positioned(
          left: 34,
          right: 0,
          top: 96,
          height: 0.5,
          child: Container(color: _line),
        ),

        // 运营商语音信箱 / 副号
        Positioned(
          left: 35,
          top: 107,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              const Text(
                '运营商语音信箱',
                style: TextStyle(
                  color: Colors.white,
                  fontFamily: AppFonts.family,
                  fontFamilyFallback: AppFonts.fallback,
                  fontSize: 17,
                  fontWeight: FontWeight.w400,
                  height: 1.0,
                  letterSpacing: 0,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                Globals.currentPort,
                style: const TextStyle(
                  color: IosTheme.grey,
                  fontFamily: AppFonts.family,
                  fontFamilyFallback: AppFonts.fallback,
                  fontSize: 15,
                  fontWeight: FontWeight.w400,
                  height: 1.0,
                  letterSpacing: 0,
                ),
              ),
            ],
          ),
        ),

        // 呼叫胶囊：66×36.5，底色 #1C1C1E，白字 17pt
        Positioned(
          right: 22.0,
          top: 108.5,
          width: 66,
          height: 36.5,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {},
            child: Container(
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: IosTheme.field,
                borderRadius: BorderRadius.circular(18.25),
              ),
              child: const Text(
                '呼叫',
                style: TextStyle(
                  color: Colors.white,
                  fontFamily: AppFonts.family,
                  fontFamilyFallback: AppFonts.fallback,
                  fontSize: 17,
                  fontWeight: FontWeight.w400,
                  height: 1.0,
                  letterSpacing: 0,
                ),
              ),
            ),
          ),
        ),

        // 「其他」分组标题
        const Positioned(
          left: 34,
          top: 182,
          child: Text(
            '其他',
            style: TextStyle(
              color: IosTheme.grey,
              fontFamily: AppFonts.family,
              fontFamilyFallback: AppFonts.fallback,
              fontSize: 15,
              fontWeight: FontWeight.w600,
              height: 1.0,
              letterSpacing: 0,
            ),
          ),
        ),

        // 其他分组下分隔线：x 20 → 右边缘，y 255
        Positioned(
          left: 20,
          right: 0,
          top: 207,
          height: 0.5,
          child: Container(color: const Color(0xFF343434)),
        ),

        // 已删除的留言行（高 45，中心 y≈277.5）
        Positioned(
          left: 35,
          right: 15.5,
          top: 207,
          height: 45,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {},
            child: Row(
              children: <Widget>[
                const Expanded(
                  child: Text(
                    '已删除的留言',
                    style: TextStyle(
                      color: Colors.white,
                      fontFamily: AppFonts.family,
                      fontFamilyFallback: AppFonts.fallback,
                      fontSize: 15,
                      fontWeight: FontWeight.w400,
                      height: 1.0,
                      letterSpacing: 0,
                    ),
                  ),
                ),
                Transform.translate(
                  offset: const Offset(0, -0.75),
                  child: const Icon(
                    CupertinoIcons.chevron_forward,
                    color: IosTheme.grey,
                    size: 18,
                  ),
                ),
              ],
            ),
          ),
        ),

        // 行下分隔线：x 34 → 右边缘，y 300
        Positioned(
          left: 34,
          right: 0,
          top: 252,
          height: 0.5,
          child: Container(color: _line),
        ),
      ],
    );
  }
}