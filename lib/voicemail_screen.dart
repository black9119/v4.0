import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'app_fonts.dart';
import 'ios_ui.dart';

/// 语音信箱 —— 按 iOS 18 原生 Phone「语音信箱」截图对齐：
/// 顶部导航「编辑」+ 居中分段控件「语音信箱 | 应答语」；
/// 大标题「语音信箱」34pt 与右侧「呼叫」胶囊同排；
/// 「其他」分组与「已删除的留言」行，分隔线 #333333 / #343434。
class VoicemailView extends StatelessWidget {
  const VoicemailView({super.key});

  static const Color _line = Color(0xFF333333);

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: <Widget>[
        // 顶部导航：编辑（左）
        Positioned(
          left: 20,
          top: 6,
          height: 32,
          child: Center(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {},
              child: const Text('编辑', style: IosTheme.navBlue),
            ),
          ),
        ),

        // 居中分段控件：151.5×31.5pt，语音信箱（选中）/ 应答语
        Positioned(
          top: 6,
          left: 0,
          right: 0,
          height: 31.5,
          child: Center(child: _buildSegmented()),
        ),

        // 大标题「语音信箱」34pt
        const Positioned(
          left: 20,
          top: 57,
          child: Text('语音信箱', style: IosTheme.largeTitle),
        ),

        // 呼叫胶囊：66×36.5，与大标题同排靠右，底色 #1C1C1E，白字 17pt
        Positioned(
          right: 20,
          top: 59,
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

        // 大标题 / 呼叫胶囊下分隔线：x 34 → 右边缘
        Positioned(
          left: 34,
          right: 0,
          top: 100,
          height: 0.5,
          child: Container(color: _line),
        ),

        // 「其他」分组标题（iOS 18 section header：13pt 灰）
        const Positioned(
          left: 34,
          top: 115.5,
          child: Text(
            '其他',
            style: TextStyle(
              color: IosTheme.grey,
              fontFamily: AppFonts.family,
              fontFamilyFallback: AppFonts.fallback,
              fontSize: 13,
              fontWeight: FontWeight.w400,
              height: 1.0,
              letterSpacing: 0,
            ),
          ),
        ),

        // 其他分组下分隔线（分组首行上边框）：x 20 → 右边缘
        Positioned(
          left: 20,
          right: 0,
          top: 141,
          height: 0.5,
          child: Container(color: const Color(0xFF343434)),
        ),

        // 已删除的留言行（高 44，17pt 白）
        Positioned(
          left: 35,
          right: 15.5,
          top: 141,
          height: 44,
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
                      fontSize: 17,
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

        // 行下分隔线：x 34 → 右边缘
        Positioned(
          left: 34,
          right: 0,
          top: 185,
          height: 0.5,
          child: Container(color: _line),
        ),
      ],
    );
  }

  /// 原生居中分段控件：外底 #1C1C1E、选中块 #5B5A5F、白字 13pt。
  Widget _buildSegmented() {
    return Container(
      width: 151.5,
      height: 31.5,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: IosTheme.field,
        borderRadius: BorderRadius.circular(9),
      ),
      child: Row(
        children: <Widget>[
          _segItem('语音信箱', true),
          _segItem('应答语', false),
        ],
      ),
    );
  }

  Widget _segItem(String text, bool active) {
    return SizedBox(
      width: 73.75,
      height: 27.5,
      child: Stack(
        alignment: Alignment.center,
        children: <Widget>[
          if (active)
            Align(
              alignment: Alignment.centerLeft,
              child: Container(
                width: 71,
                height: 27.5,
                decoration: BoxDecoration(
                  color: const Color(0xFF5B5A5F),
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
            ),
          Text(
            text,
            style: TextStyle(
              color: Colors.white,
              fontFamily: AppFonts.family,
              fontFamilyFallback: AppFonts.fallback,
              fontSize: 13,
              fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              height: 1.0,
              letterSpacing: 0,
            ),
          ),
        ],
      ),
    );
  }
}
