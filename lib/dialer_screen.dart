import 'dart:math' as math;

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
  static const Color _bg = Color(0xFFFFFFFF);
  static const Color _blue = Color(0xFF007AFF);
  static const Color _grey = Color(0xFF8A8A8E); // 原生底栏未选中灰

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
    // 最近通话 / 通讯录是滚动列表，原生底栏为半透明浅灰材质 + 顶部分隔线；
    // 其余页面（收藏、拨号、语音留言）为纯白底。
    final List<Color>? barColors = (_tab == 1 || _tab == 2)
        ? const <Color>[Color(0xFFF9F9F9), Color(0xFFF2F2F7)]
        : null;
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
                    top: BorderSide(color: Color(0xFFE5E5EA), width: 0.5),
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

  /// 其余四个 Tab 按 iOS 原生固定 pt 尺寸渲染，不做等比缩放：
  /// 字体、图标、间距在任何屏幕（含 375×667 的 iPhone 7 / iOS 12）上都保持
  /// 与 414×896pt 原生截图一致的点尺寸；宽度方向由 left/right 自适应。
  Widget _fitDesignCanvas(Widget child) => child;

  // ================= 拨号页（严格对照 iOS 原生 Phone 图2） =================
  //
  // 全部尺寸按用户原生截图（1242×2208 @3x = 414×736pt）逐像素实测换算：
  //   号码字形顶距 body 顶 47pt，字形高 25.7pt（字号 36、tabular）
  //   「添加号码」字形顶 92pt，字高 16.3pt（字号 22），居中系统蓝
  //   键盘首排圆顶 173.7pt；四排圆 + 三行距合计 385pt
  //   拨出键 82pt 圆，圆心 (206.8, 616.5)pt；删除键圆心 (321.7, 616.3)pt（同一中线）
  //   底部分隔线 695pt → 拨出键底 657pt，留白 38pt（旧版只有 11pt，是整块偏下的病灶）
  //
  // 布局用「顶部固定留白 + Spacer + 底部固定留白」：号码区严格钉在顶端，
  // 剩余高度全部给中间空隙，所以大屏空隙变大、小屏变小，键盘块永远不会顶到底。
  static const double _numberGlyphTop = 47.0; // 号码字形顶（距 body 顶）
  static const double _numberLineH = 36.0; // Text(height:1.0) 行高 = 字号
  static const double _glyphInset = 5.2; // 行顶 → 数字字形顶（36pt SF Display 实测）
  static const double _matchGap = 12.0; // 号码 Text 底 → 「添加号码」Text 顶
  static const double _matchH = 20.0; // 「添加号码」行高（原生字形高 16.3pt）
  // 拨出键底 → 可见分隔线是 38pt，但分隔线画在 TabBar 内部约 6.7pt 处，
  // 所以 Column 里实际留白取 31pt（旧版这里是 4pt，把键盘整块顶下去 27pt）。
  static const double _bottomGap = 31.0;

  Widget _buildDialerBody() {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints c) {
        final double w = c.maxWidth;
        final double h = c.maxHeight;
        // 以 iPhone XR 414pt 宽为设计基准：375pt→0.906，320pt→0.773。
        final double s = (w / 414.0).clamp(0.72, 1.0);

        final double keypadH =
            (NativeDialKeypad.keySize * 4 + NativeDialKeypad.rowGap * 3) * s;
        final double gapAfterKeys = 16.0 * s;
        final double callH = 82.0 * s;

        double topPad = (_numberGlyphTop - _glyphInset) * s;
        double botPad = _bottomGap * s;
        final double base = (_numberLineH + _matchGap + _matchH) * s +
            keypadH +
            gapAfterKeys +
            callH;
        final double free = h - base;
        if (free < topPad + botPad + 6) {
          // 小屏（375×667 / 320×568）：只压缩上下留白，键盘与拨出键尺寸不动
          final double k = math.max(0.3, free / (topPad + botPad + 6));
          topPad *= k;
          botPad *= k;
        }

        return Column(
          children: <Widget>[
            SizedBox(height: topPad),
            SizedBox(
              height: _numberLineH * s,
              child: _buildNumberLine(s),
            ),
            SizedBox(height: _matchGap * s),
            SizedBox(height: _matchH * s, child: _buildMatchRow(s)),
            const Spacer(),
            NativeDialKeypad(onTap: _pressKey, scale: s),
            SizedBox(height: gapAfterKeys),
            SizedBox(height: callH, child: _buildCallRow(s)),
            SizedBox(height: botPad),
          ],
        );
      },
    );
  }

  /// 号码显示：按中国大陆 3-4-4 分组加空格，与原生 iOS 电话一致
  /// （输入第 4 位就出现第一处空格：1870 → 「187 0」，11 位时「187 0123 4567」）。
  /// 含 * / # 的 USSD 号码原生不分组，这里同样原样显示。
  String _displayNumber() {
    if (_input.isEmpty) return _input;
    if (_input.contains('*') || _input.contains('#')) return _input;
    const List<int> groups = <int>[3, 4, 4];
    final StringBuffer b = StringBuffer();
    int i = 0;
    int g = 0;
    while (i < _input.length) {
      final int take = g < groups.length ? groups[g] : 4;
      if (i > 0) b.write(' ');
      final int end = math.min(i + take, _input.length);
      b.write(_input.substring(i, end));
      i = end;
      g++;
    }
    return b.toString();
  }

  /// 号码行：顶部固定 47pt 起排（原生实测），字号 36、tabular、w300，
  /// 数字宽了会自动缩，不换行、不加字距。
  Widget _buildNumberLine(double s) {
    if (_input.isEmpty) return const SizedBox.shrink();
    return Center(
      child: Pressable(
        haptic: false,
        onLongPress: _clearAll,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 366 * s),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            // 负字距会连带把居中标定挪右 1.7pt，这里补回来（实测 208.3 → 206.6）
            child: Transform.translate(
              offset: Offset(-1.7 * s, 0),
              child: Text(
              _displayNumber(),
              maxLines: 1,
              style: TextStyle(
                color: Colors.black,
                fontFamily: AppFonts.displayFamily,
                // 原图号码字形高 78px = 26pt；SF Display 数字高 0.714em → 字号 36pt。
                // （40pt 会渲出 87px，比原图大 11.5%）
                fontSize: _numberLineH * s,
                // 原生是 SF Display Regular（真机上 w300 会落到 Light，比原生窄 1pt）
                fontWeight: FontWeight.w400,
                // iOS 对 36pt 的 SF Display 会自动加约 -0.6pt/字 的 tracking，
                // Flutter 不会自动应用，这里显式补上，否则整串会宽 3pt（88 vs 85）。
                letterSpacing: -0.6,
                height: 1.0,
                fontFeatures: const <FontFeature>[
                  FontFeature.tabularFigures(),
                ],
              ),
            ),
            ),
          ),
        ),
      ),
    );
  }

  /// 号码联想行：与原生一致，居中一行系统蓝「添加号码」。
  /// 「添加号码」是固定文案，原生字形已逐像素抠成位图（70.67×14.67pt，带 2x/3x），
  /// 这样既不受 Linux 无苹方导致的偏宽影响，真机也与截图逐像素一致。
  Widget _buildMatchRow(double s) {
    if (_input.isEmpty) return const SizedBox.shrink();
    return Center(
      child: Transform.translate(
        // 位图裁到字形外沿上下各 1px，Center 落下来比原生低 0.5pt，补回去
        offset: Offset(0, 0.5 * s),
        child: Image.asset(
          key: const ValueKey<String>('addNumber'),
          'assets/ui/text/add_number.png',
          width: 72 * s,
          height: 18 * s,
          color: _blue,
          colorBlendMode: BlendMode.srcIn,
          filterQuality: FilterQuality.high,
        ),
      ),
    );
  }

  /// 拨出键行：绿色 82pt 圆居中；删除键与它同一水平中线，
  /// 圆心横向对齐键盘第三列（原生 321.7pt / 414pt）。
  Widget _buildCallRow(double s) {
    const double delW = 33.0;
    const double delH = 24.5;
    const double delCx = 319.8;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints c) {
        final double cx = (delCx / 414.0) * c.maxWidth;
        // Column 的 crossAxisAlignment 是 center，会给松宽度约束：
        // Stack 若按内容取尺寸就只有绿圆那 82pt 宽，右边 Positioned 的删除键会被裁掉。
        // 所以这里显式撑满整行宽度。
        return SizedBox(
          width: c.maxWidth,
          child: Stack(
            alignment: Alignment.center,
            clipBehavior: Clip.none,
            children: <Widget>[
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
              if (_input.isNotEmpty)
                Positioned(
                  left: cx - delW * s / 2,
                  top: (82 * s - delH * s) / 2,
                  child: Pressable(
                    onTap: _backspace,
                    pressedScale: 0.93,
                    child: CustomPaint(
                      size: Size(delW * s, delH * s),
                      painter: const _DeleteKeyPainter(),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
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
          _navItem(0, CupertinoIcons.star_fill, 29, '个人收藏'),
          _navItem(1, CupertinoIcons.clock_fill, 29.4, '最近通话'),
          // 原生「通讯录」是双人像，不是单人圆头像
          _navItem(2, null, 0, '通讯录'),
          _navItem(3, null, 0, '拨号键盘'),
          _navItem(4, null, 0, '语音留言'),
        ],
      ),
    );
  }

  Widget _navItem(int index, IconData? icon, double iconSize, String label,
      {int badge = 0}) {
    final bool active = _tab == index;
    final Color color = active ? _blue : _grey;
    // 通讯录：iOS12 原生是「短发男 + 长发女」两人像剪影，Cupertino/SF 都没有同款图形，
    // 这里用原生截图逐像素抠出的 alpha 位图（33.7×22pt，含 1x/2x/3x），再按主题色着色。
    Widget iconWidget = index == 2
        ? Image.asset(
            'assets/ui/icons/tab_contacts.png',
            width: 33.7,
            height: 22,
            color: color,
            colorBlendMode: BlendMode.srcIn,
            filterQuality: FilterQuality.high,
          )
        : index == 3
        // 九宫格：Cupertino 的点偏大、行距偏小（点 7 / 行距 8，原生是 6.67 / 8.67），
        // 放大看缝隙差一倍，这里按原生实测自绘。
        ? Transform.translate(
            offset: const Offset(0, 2.4),
            child: SizedBox(
              width: 24,
              height: 24,
              child: CustomPaint(painter: _GridIconPainter(color)),
            ),
          )
        : icon != null
        ? Transform.translate(
            // 时钟在原图上比 Cupertino 字形小一号、略高
            offset: Offset(0, index == 1 ? -1.1 : 0),
            child: Icon(icon, color: color, size: iconSize),
          )
        : Transform.translate(
            offset: const Offset(0, 1.5),
            child: SizedBox(
              width: 37,
              height: 16.5,
              child: CustomPaint(painter: _VoicemailIconPainter(color)),
            ),
          );
    if (badge > 0) {
      // 原生未接红点：直径 18pt，压在图标的右上角外侧
      iconWidget = Stack(
        clipBehavior: Clip.none,
        children: <Widget>[
          iconWidget,
          Positioned(
            right: -11,
            top: 0,
            child: Container(
              constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
              padding: const EdgeInsets.symmetric(horizontal: 5),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: const Color(0xFFFF3B30),
                borderRadius: BorderRadius.circular(9),
              ),
              child: Text(
                '$badge',
                style: const TextStyle(
                  color: Colors.white,
                  fontFamily: AppFonts.family,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  height: 1.0,
                  letterSpacing: 0,
                ),
              ),
            ),
          ),
        ],
      );
    }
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

/// 原生 iOS 删除键：左侧尖角 + 右侧圆角矩形的浅灰实心块，中间黑色 ✕。
/// 实测 31×22pt，灰底 #EBEBED，✕ 笔画约 2pt、半边长 5.5pt。
class _DeleteKeyPainter extends CustomPainter {
  const _DeleteKeyPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final double w = size.width;
    final double h = size.height;
    final double tip = w * 0.26; // 左尖角进深 8/31
    final double r = h * 0.27; // 右侧圆角 6/22
    final Path p = Path()
      ..moveTo(tip, 0)
      ..lineTo(w - r, 0)
      ..quadraticBezierTo(w, 0, w, r)
      ..lineTo(w, h - r)
      ..quadraticBezierTo(w, h, w - r, h)
      ..lineTo(tip, h)
      ..lineTo(0, h / 2)
      ..close();
    canvas.drawPath(p, Paint()..color = const Color(0xFFEBEBED));

    final Paint stroke = Paint()
      ..color = Colors.black
      ..style = PaintingStyle.stroke
      ..strokeWidth = h * 0.082
      ..strokeCap = StrokeCap.round;
    final Offset mid = Offset(tip + (w - tip) / 2 + w * 0.015, h / 2);
    final double e = w * 0.167;
    canvas.drawLine(mid + Offset(-e, -e), mid + Offset(e, e), stroke);
    canvas.drawLine(mid + Offset(e, -e), mid + Offset(-e, e), stroke);
  }

  @override
  bool shouldRepaint(covariant _DeleteKeyPainter oldDelegate) => false;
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
    // 原生实测 37.3×17pt：环外径 17（半径 8.5）、线宽 2、两环圆心距 20.3
    const double cy = 8.5;
    const double radius = 7.5; // 外径 17：半径 8.5 减去半个线宽 1
    canvas.drawCircle(const Offset(8.5, cy), radius, paint);
    canvas.drawCircle(const Offset(28.8, cy), radius, paint);
    // 底部连线：与两环外底相切（cy + 外半径 8.5 - 半线宽 1 = 16）
    canvas.drawLine(const Offset(8.5, 16.0), const Offset(28.8, 16.0), paint);
  }

  @override
  bool shouldRepaint(covariant _VoicemailIconPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// Tab「拨号键盘」九宫格：按原生截图实测自绘。
/// 原生点径 6.67pt、行列中心距均 8.67pt（总 24×24），
/// 而 CupertinoIcons.circle_grid_3x3_fill 的点更大、行距只有 8，放大看缝隙差一倍。
class _GridIconPainter extends CustomPainter {
  final Color color;
  const _GridIconPainter(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final Paint paint = Paint()
      ..color = color
      ..isAntiAlias = true;
    const double d = 6.67; // 点径
    const double gap = 8.67; // 行列中心距
    final double ox = (size.width - (d + 2 * gap)) / 2 + d / 2;
    final double oy = (size.height - (d + 2 * gap)) / 2 + d / 2;
    for (int r = 0; r < 3; r++) {
      for (int c = 0; c < 3; c++) {
        canvas.drawCircle(
            Offset(ox + c * gap, oy + r * gap), d / 2, paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _GridIconPainter oldDelegate) =>
      oldDelegate.color != color;
}
