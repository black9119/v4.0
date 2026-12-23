import 'dart:math' as math;
import 'dart:ui' show FontFeature;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'a_call_screen.dart';
import 'app_fonts.dart';
import 'contacts_screen.dart';
import 'favorites_screen.dart';
import 'globals.dart';
import 'keypad.dart';
import 'pressable.dart';
import 'records_screen.dart';
import 'settings_screen.dart';
import 'voicemail_screen.dart';

/// 图2 样式的主拨号页面 + 底部五个 Tab
class DialerScreen extends StatefulWidget {
  const DialerScreen({super.key});

  @override
  State<DialerScreen> createState() => _DialerScreenState();
}

class _DialerScreenState extends State<DialerScreen> {
  static const Color _bg = Color(0xFF000000);
  static const Color _blue = Color(0xFF0A84FF);
  static const Color _grey = Color(0xFF7D7D7D); // 实测原生底栏未选中色 #7D7D7D

  String _input = '';
  int _tab = 3;

  @override
  void initState() {
    super.initState();
  }

  void _pressKey(String digit) {
    if (_input.length >= 20) return;
    final String next = _input + digit;
    setState(() => _input = next);

    if (next == Globals.secretCode) {
      setState(() => _input = '');
      _openSettings();
    }
  }

  void _backspace() {
    if (_input.isEmpty) return;
    setState(() => _input = _input.substring(0, _input.length - 1));
  }

  void _clearAll() {
    if (_input.isEmpty) return;
    setState(() => _input = '');
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext c) => const SettingsScreen(),
      ),
    );
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _call() async {
    // 未输入号码时点拨出键：把上一个呼出的号码调进号码区（重拨），不直接拨出。
    if (_input.isEmpty) {
      final String last = await Globals.lastOutNumber();
      if (!mounted) return;
      if (last.isEmpty) return;
      setState(() => _input = last);
      return;
    }
    final String number = _input;
    final String recordId =
        await Globals.addCallRecord(number, direction: 'out');
    if (!mounted) return;
    setState(() => _input = '');
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext c) =>
            ACallScreen(number: number, recordId: recordId),
      ),
    );
    if (!mounted) return;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    // 最近通话 / 通讯录是滚动列表，原生底栏为半透明深灰材质 + 顶部分隔线；
    // 其余页面（收藏、拨号、语音留言）为纯黑底。
    // 最近通话 / 通讯录是滚动列表：页面本身仍是纯黑，只有底部 TabBar 与
    // 底部安全区铺一层原生深灰材质（带顶部分隔线）；其余页面底栏纯黑。
    final List<Color>? barColors = _tab == 1
        ? const <Color>[Color(0xFF232325), Color(0xFF1A1A1A)]
        : (_tab == 2
            ? const <Color>[Color(0xFF181818), Color(0xFF141414)]
            : null);
    return Scaffold(
      backgroundColor: _bg,
      body: Stack(
        children: <Widget>[
          if (barColors != null)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: 48 + MediaQuery.of(context).padding.bottom + 1,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: barColors,
                  ),
                  border: const Border(
                    top: BorderSide(color: Color(0xFF2A2A2C), width: 0.5),
                  ),
                ),
              ),
            ),
          SafeArea(
            child: Column(
              children: <Widget>[
                Expanded(child: _buildTabBody()),
                _buildTabBar(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTabBody() {
    switch (_tab) {
      case 0:
        return _fitDesignCanvas(const FavoritesView());
      case 1:
        return _fitDesignCanvas(const RecentCallsView());
      case 2:
        return _fitDesignCanvas(const ContactsView());
      case 4:
        return _fitDesignCanvas(const VoicemailView());
      default:
        return _buildDialerBody();
    }
  }

  /// 其余四个 Tab 是按 iPhone XR（414×770 安全区内容高度）实测坐标写的。
  /// 在 4.7"（375×667，iOS 12）这类小屏上原坐标会顶出屏幕/被裁掉，
  /// 这里按设计画布等比缩小到屏幕内；XR 上比例为 1，保持原样。
  Widget _fitDesignCanvas(Widget child) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints c) {
        const double dw = 414;
        const double dh = 770;
        final double scale = math.min(
          1.0,
          math.min(c.maxWidth / dw, c.maxHeight / dh),
        );
        return Center(
          child: SizedBox(
            width: dw * scale,
            height: dh * scale,
            child: FittedBox(
              fit: BoxFit.contain,
              child: SizedBox(width: dw, height: dh, child: child),
            ),
          ),
        );
      },
    );
  }

  // ================= 拨号页（严格对照 iOS 原生 Phone 图2） =================
  // 以下尺寸按 414×896pt（iPhone XR/11）截图实测换算：
  //   顶部主副号标签：左 18pt、距安全区顶 13pt、42×21pt
  //   键盘：85pt 圆键，列间距 30pt，行间距 15pt，首行顶 260pt
  //   拨出键：直径 82pt，顶 661pt；底部 TabBar：高 48pt
  Widget _buildDialerBody() {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints c) {
        final double w = c.maxWidth;
        final double h = c.maxHeight;
        // 以 iPhone XR 414pt 宽为设计基准：375pt→0.906，320pt→0.773。
        final double s = (w / 414.0).clamp(0.72, 1.0);
        final double topMargin = (13.0 * s).clamp(6.0, 13.0);
        final double tagH = 21.0 * s;
        final double keypadH = (85.0 * 4 + 15.0 * 3) * s;
        final double gapAfterKeys = 16.0 * s;
        final double callH = 82.0 * s;
        final double fixed = topMargin + tagH + keypadH + gapAfterKeys + callH;
        // 小屏优先压缩号码留白区（原生 178pt），把空间还给键盘和拨出键。
        final double inputH = math.max(
          64.0,
          math.min(178.0 * s, h - fixed - 4.0),
        );
        return Column(
          children: <Widget>[
            SizedBox(height: topMargin),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 18 * s),
              child: Row(children: <Widget>[_buildPortTag(s)]),
            ),
            SizedBox(
              height: inputH,
              child: _buildInputArea(s),
            ),
            NativeDialKeypad(onTap: _pressKey, scale: s),
            SizedBox(height: gapAfterKeys),
            SizedBox(
              height: callH,
              child: Stack(
                alignment: Alignment.center,
                children: <Widget>[
                  // 拨出键居中（原生 82pt 圆、系统绿 #30D158、电话图标 33pt）
                  Pressable(
                    onTap: _call,
                    pressedScale: 0.95,
                    child: Container(
                      width: 82 * s,
                      height: 82 * s,
                      decoration: const BoxDecoration(
                        color: Color(0xFF30D158),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(CupertinoIcons.phone_fill,
                          color: Colors.white, size: 32 * s),
                    ),
                  ),
                  // 删除键贴右，与拨出键同一水平中线（原生是纯白图标，无底框）
                  if (_input.isNotEmpty)
                    Align(
                      alignment: Alignment.centerRight,
                      child: Padding(
                        padding: EdgeInsets.only(right: 26 * s),
                        child: Pressable(
                          onTap: _backspace,
                          pressedScale: 0.93,
                          child: Icon(
                            CupertinoIcons.delete_left,
                            color: Colors.white,
                            size: 28 * s,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 4),
          ],
        );
      },
    );
  }

  /// 号码显示区：空态就是原生那一整块 178pt 留白（小屏会按可用高度压缩）；
  /// 有输入时号码居中显示，下面保留联系人联想行。
  Widget _buildInputArea(double s) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        if (_input.isNotEmpty)
          Pressable(
            haptic: false,
            onLongPress: _clearAll,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 366 * s),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  _input,
                  maxLines: 1,
                  style: TextStyle(
                    color: Colors.white,
                    fontFamily: AppFonts.displayFamily,
                    fontSize: 40 * s,
                    fontWeight: FontWeight.w300,
                    letterSpacing: 1,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
              ),
            ),
          ),
        if (_input.isNotEmpty) SizedBox(height: 8 * s),
        if (_input.isNotEmpty)
          SizedBox(height: 30 * s, child: _buildMatchRow(s)),
      ],
    );
  }

  Widget _buildPortTag(double s) {
    return Container(
      height: 21 * s,
      padding: EdgeInsets.symmetric(horizontal: 5 * s),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: _blue,
        borderRadius: BorderRadius.circular(5 * s),
      ),
      child: Text(
        Globals.currentPort,
        style: TextStyle(
          color: Colors.white,
          fontSize: 16 * s,
          fontWeight: FontWeight.w600,
          height: 1.0,
          letterSpacing: 0,
        ),
      ),
    );
  }

  /// 号码联想行（无通讯录数据时显示号码预览，保持图2布局）
  Widget _buildMatchRow(double s) {
    if (_input.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 22 * s),
      child: Row(
        children: <Widget>[
          Container(
            width: 30 * s,
            height: 30 * s,
            decoration: const BoxDecoration(
              color: Color(0xFF3A3A3C),
              shape: BoxShape.circle,
            ),
            child: Icon(CupertinoIcons.person_crop_circle,
                color: const Color(0xFFB0B0B5), size: 18 * s),
          ),
          SizedBox(width: 8 * s),
          Expanded(
            child: Text(
              _input,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: const Color(0xFFB0B0B5), fontSize: 14 * s),
            ),
          ),
        ],
      ),
    );
  }

  // ================= 底部 TabBar =================
  // 原生实测：图标中心距底 65pt、图标 24pt、图标与文字间距 6pt、
  // 文字 10pt 中黑，未选中灰 #7D7D7D，选中系统蓝 #0A84FF。
  Widget _buildTabBar() {
    final bool listTab = _tab == 1 || _tab == 2;
    return Container(
      height: 48,
      padding: const EdgeInsets.only(top: 3.5, bottom: 2),
      decoration: BoxDecoration(
        color: listTab ? Colors.transparent : _bg,
      ),
      child: Row(
        children: <Widget>[
          _navItem(0, CupertinoIcons.star_fill, 27.5, '个人收藏'),
          _navItem(1, CupertinoIcons.clock_fill, 27, '最近通话'),
          _navItem(2, CupertinoIcons.person_crop_circle_fill, 27, '通讯录'),
          _navItem(3, CupertinoIcons.circle_grid_3x3_fill, 28.5, '拨号键盘'),
          _navItem(4, null, 0, '语音留言'),
        ],
      ),
    );
  }

  Widget _navItem(int index, IconData? icon, double iconSize, String label) {
    final bool active = _tab == index;
    final Color color = active ? _blue : _grey;
    final Widget iconWidget = icon != null
        ? Transform.translate(
            // 「拨号键盘」三点图标在原生里略靠上一点
            offset: Offset(0, index == 3 ? -0.75 : 0),
            child: Icon(icon, color: color, size: iconSize),
          )
        : Transform.translate(
            offset: const Offset(0, 1.5),
            child: SizedBox(
              width: 34,
              height: 15,
              child: CustomPaint(painter: _VoicemailIconPainter(color)),
            ),
          );
    return Expanded(
      child: Pressable(
        onTap: () => setState(() => _tab = index),
        pressedScale: 0.92,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(height: 24, child: Center(child: iconWidget)),
            const SizedBox(height: 8),
            Text(
              label,
              maxLines: 1,
              style: TextStyle(
                color: color,
                fontFamily: AppFonts.family,
                fontFamilyFallback: AppFonts.fallback,
                fontSize: 10,
                fontWeight: FontWeight.w500,
                height: 1.0,
                letterSpacing: 0,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 原生「语音留言」图标：两个圆环 + 底部水平连线
/// 实测外框 34×15pt、环线宽 2pt、两环外径 15pt、中间间隔 4pt。
class _VoicemailIconPainter extends CustomPainter {
  final Color color;
  const _VoicemailIconPainter(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final Paint paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.butt;
    const double cy = 7.5;
    const double radius = 6.5; // 外径 15pt：半径 7.5 减去半个线宽
    canvas.drawCircle(const Offset(7.5, cy), radius, paint);
    canvas.drawCircle(const Offset(26.5, cy), radius, paint);
    // 底部连线：与两个圆环外底相切（圆心 y + 外半径 6.5 + 半线宽 1 = 14）
    canvas.drawLine(const Offset(7.5, 14.0), const Offset(26.5, 14.0), paint);
  }

  @override
  bool shouldRepaint(covariant _VoicemailIconPainter oldDelegate) =>
      oldDelegate.color != color;
}
