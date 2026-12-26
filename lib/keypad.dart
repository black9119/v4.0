import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'app_fonts.dart';
import 'pressable.dart';

class KeypadKey {
  final String digit;
  final String letters;
  const KeypadKey(this.digit, this.letters);
}

const List<List<KeypadKey>> numberpadLayout = <List<KeypadKey>>[
  <KeypadKey>[KeypadKey('1', ''), KeypadKey('2', 'ABC'), KeypadKey('3', 'DEF')],
  <KeypadKey>[KeypadKey('4', 'GHI'), KeypadKey('5', 'JKL'), KeypadKey('6', 'MNO')],
  <KeypadKey>[
    KeypadKey('7', 'PQRS'),
    KeypadKey('8', 'TUV'),
    KeypadKey('9', 'WXYZ'),
  ],
  <KeypadKey>[KeypadKey('*', ''), KeypadKey('0', '+'), KeypadKey('#', '')],
];

/// 3x4 数字键盘（拨号页与通话中键盘共用）
class NumberKeypad extends StatelessWidget {
  final void Function(String digit) onTap;
  final Color keyColor;
  final Color digitColor;
  final Color letterColor;
  final double maxKeySize;
  final double horizontalPadding;
  final double verticalGap;

  const NumberKeypad({
    super.key,
    required this.onTap,
    this.keyColor = const Color(0xFFE4E4E7),
    this.digitColor = Colors.black,
    this.letterColor = Colors.black,
    this.maxKeySize = 86,
    this.horizontalPadding = 18,
    this.verticalGap = 12,
  });

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double usableWidth =
            constraints.maxWidth - horizontalPadding * 2 - 20 * 2;
        final double byWidth = usableWidth / 3;
        final double byHeight =
            (constraints.maxHeight - verticalGap * 3) / 4;
        final double size = math.max(
          46.0,
          math.min(math.min(math.min(byWidth, byHeight), maxKeySize), 110.0),
        );

        return Column(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: numberpadLayout.map((List<KeypadKey> row) {
            return Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: row.map((KeypadKey key) {
                return _buildKey(key, size);
              }).toList(),
            );
          }).toList(),
        );
      },
    );
  }

  Widget _buildKey(KeypadKey key, double size) {
    return Pressable(
      onTap: () => onTap(key.digit),
      pressedScale: 0.93,
      child: Semantics(
        button: true,
        label: key.digit,
        child: Container(
          width: size,
          height: size,
          decoration: BoxDecoration(color: keyColor, shape: BoxShape.circle),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Text(
                key.digit,
                style: TextStyle(
                  color: digitColor,
                  fontFamily: AppFonts.displayFamily,
                  fontSize: size * 0.42,
                  fontWeight: FontWeight.w400,
                  height: 1.0,
                  letterSpacing: 0.5,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
              if (key.letters.isNotEmpty) ...<Widget>[
                SizedBox(height: size * 0.05),
                Text(
                  key.letters,
                  style: TextStyle(
                    color: letterColor,
                    fontSize: math.max(9.0, size * 0.15),
                    fontWeight: FontWeight.w500,
                    letterSpacing: 2.5,
                    height: 1.0,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}


/// iOS 原生「电话」拨号键盘（严格对照系统拨号盘尺寸）
///
/// 以 iPhone XR / 11（414×896pt）截图实测换算：
///   圆键直径 85pt，列圆心距 115pt（键距 30pt），行圆心距 100pt（行距 15pt）
///   键盘整体宽 3×85+2×30 = 315pt，居中后左右边距 49.5pt
class NativeDialKeypad extends StatelessWidget {
  final void Function(String digit) onTap;

  /// 小屏自适应比例：414pt 宽为 1.0，375pt 约 0.906，320pt 约 0.773。
  /// 圆键直径、行距、字号与数字基线全部按同一比例缩放，保持原生比例不变。
  final double scale;

  const NativeDialKeypad({
    super.key,
    required this.onTap,
    this.scale = 1.0,
  });

  static const double keySize = 85;
  static const double columnGap = 30;
  static const double rowGap = 15;
  static const Color _circle = Color(0xFFE4E4E7);

  static const TextStyle _digitStyle = TextStyle(
    color: Colors.black,
    fontFamily: AppFonts.displayFamily,
    // 原生数字字形高 28.67pt（= 0.714em × 40pt），39 会矮 0.7pt
    fontSize: 40,
    fontWeight: FontWeight.w500,
    height: 1.0,
    letterSpacing: 0,
    fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
  );

  static const TextStyle _letterStyle = TextStyle(
    color: Colors.black,
    fontFamily: AppFonts.family,
    fontSize: 12.5,
    fontWeight: FontWeight.w700,
    height: 1.0,
    letterSpacing: 2.4,
  );

  static const TextStyle _symbolStyle = TextStyle(
    color: Colors.black,
    fontFamily: AppFonts.displayFamily,
    fontWeight: FontWeight.w500,
    height: 1.0,
    letterSpacing: 0,
  );

  @override
  Widget build(BuildContext context) {
    final double k = scale.clamp(0.68, 1.15);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (int r = 0; r < numberpadLayout.length; r++) ...<Widget>[
          Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (int c = 0; c < numberpadLayout[r].length; c++) ...<Widget>[
                if (c > 0) SizedBox(width: columnGap * k),
                _buildKey(numberpadLayout[r][c], k),
              ],
            ],
          ),
          if (r < numberpadLayout.length - 1) SizedBox(height: rowGap * k),
        ],
      ],
    );
  }

  Widget _buildKey(KeypadKey key, double k) {
    final bool isSymbol = key.digit == '*' || key.digit == '#';
    final double size = keySize * k;
    return Pressable(
      onTap: () => onTap(key.digit),
      pressedScale: 0.93,
      child: Semantics(
        button: true,
        label: key.digit,
        child: Container(
          width: size,
          height: size,
          decoration: const BoxDecoration(color: _circle, shape: BoxShape.circle),
          child: Stack(
            alignment: Alignment.center,
            children: <Widget>[
              // 原生拨号盘的 0~9 数字顶边齐平（连没有字母的 1 也一样），
              // 不是整体居中；字母/「+」统一在数字下方。
              if (!isSymbol)
                Positioned(
                  top: 15.1 * k,
                  left: 0,
                  right: 0,
                  child: Text(
                    key.digit,
                    textAlign: TextAlign.center,
                    style: _digitStyle.copyWith(fontSize: 40 * k),
                  ),
                ),
              if (key.letters.isNotEmpty)
                Positioned(
                  // 0 下面的「+」原生比字母更大、位置也略高一点
                  top: (key.letters == '+' ? 51.0 : 54.4) * k,
                  left: 0,
                  right: 0,
                  // Flutter 的 letterSpacing 会多算最后一个字后的间距，
                  // 居中时整体偏左半个字距，这里补回来，和原生视觉中心一致。
                  child: Transform.translate(
                    offset: Offset((key.letters == '+' ? 0.6 : 1.2) * k, 0),
                    child: Text(
                      key.letters,
                      textAlign: TextAlign.center,
                      style: key.letters == '+'
                          ? _letterStyle.copyWith(
                              fontSize: 16.5 * k, letterSpacing: 0)
                          : _letterStyle.copyWith(
                              fontSize: 12.5 * k,
                              letterSpacing: 2.4 * k,
                            ),
                    ),
                  ),
                ),
              // * 和 # 在原生圆键里是垂直居中的，且字形比例与数字不同
              if (key.digit == '*')
                // * 的字形在字体里偏上，原生拨号盘是把它当图形在圆里垂直居中
                Transform.translate(
                  offset: Offset(0, 10 * k),
                  child: Transform.scale(
                    scaleX: 0.95,
                    scaleY: 1.0,
                    child: Text('*',
                        style: _symbolStyle.copyWith(fontSize: 58 * k)),
                  ),
                ),
              if (key.digit == '#')
                Transform.scale(
                  scaleX: 1.05,
                  scaleY: 1.0,
                  child: Text('#',
                      style: _symbolStyle.copyWith(fontSize: 32 * k)),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
