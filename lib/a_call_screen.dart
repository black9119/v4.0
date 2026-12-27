import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:rb_voice/rb_voice.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:zego_express_engine/zego_express_engine.dart';

import 'audio_manager.dart';
import 'app_fonts.dart';
import 'contacts_screen.dart';
import 'glass.dart';
import 'globals.dart';
import 'keypad.dart';
import 'phone_attribution.dart';
import 'pressable.dart';
import 'third_party_call.dart';
import 'zego_service.dart';

/// A 端：图7 去电中 / 图10 通话中 / 图8 通话中拨号键盘
class ACallScreen extends StatefulWidget {
  final String number;
  final String recordId;

  const ACallScreen({
    super.key,
    required this.number,
    required this.recordId,
  });

  @override
  State<ACallScreen> createState() => _ACallScreenState();
}

class _ACallScreenState extends State<ACallScreen> {
  static const Color _red = Color(0xFFFF3B30);
  // 禁用态（正在呼叫…时「添加通话 / FaceTime」）：按原图实测透明度，文字约 20% 白、图标约 5% 白
  static const Color _dimText = Color(0x33FFFFFF);
  static const Color _dimIcon = Color(0x0EFFFFFF);
  // 激活态（静音 / 免提已开）：v4.0.54 按用户提供的 iOS 12 原生通话页截图改。
  // 原生里激活不是"绿图标"，而是「纯白实心圆 + 黑色图标」（截图实测：白圆 253×252px
  // @3x = 84.33pt，喇叭图标 109×88px = 36.33×29.33pt，图标中心比圆心偏 (-1,-1)px）。
  static const Color _activeIcon = Color(0xFF000000);

  // ===== A 端通话页图标：全部从 iOS 12 原生截图（1242×2208 @3x）逐像素抠出，形状/大小/位置 100% 一致 =====
  // 按钮圆底图（255×255px → 85pt，已把原位置图标抹掉，直接叠在 call_bg.png 上）
  static const String _bgR1C1 = 'assets/ui/icons/btnbg_r1c1.png';
  static const String _bgR1C2 = 'assets/ui/icons/btnbg_r1c2.png';
  static const String _bgR1C3 = 'assets/ui/icons/btnbg_r1c3.png';
  static const String _bgR2C1 = 'assets/ui/icons/btnbg_r2c1.png';
  static const String _bgR2C2 = 'assets/ui/icons/btnbg_r2c2.png';
  static const String _bgR2C3 = 'assets/ui/icons/btnbg_r2c3.png';
  // 未接听时置灰的两个圆（原图里这两个圆的底色也跟着变暗）
  static const String _bgR2C1Dim = 'assets/ui/icons/btnbg_r2c1_dim.png';
  static const String _bgR2C2Dim = 'assets/ui/icons/btnbg_r2c2_dim.png';
  // 图标（透明底白色图形，逻辑尺寸 = 原图像素 / 3）
  static const String _icMute = 'assets/ui/icons/ic_mute.png'; // 静音（实心麦克风+斜杠）
  static const String _icKeypad = 'assets/ui/icons/ic_keypad.png'; // 拨号键盘（3×3 圆点）
  static const String _icSpeaker = 'assets/ui/icons/ic_speaker.png'; // 免提（实心喇叭+三道弧）
  static const String _icAdd = 'assets/ui/icons/ic_add.png'; // 添加通话（细十字）
  static const String _icFacetime = 'assets/ui/icons/ic_facetime.png'; // FaceTime（带问号摄像机）
  static const String _icContacts = 'assets/ui/icons/ic_contacts.png'; // 通讯录（双人剪影）
  static const String _icHandset = 'assets/ui/icons/ic_handset.png'; // 挂断（实心听筒）

  static const double _btnCircle = 85; // 原图按钮圆 255px / 3
  static const double _btnActiveCircle = 253 / 3.0; // 激活态白圆 253px / 3 = 84.33pt
  static const double _hangUpCircle = 82.2; // 原图挂断圆 246.5px / 3
  static const double _btnLabelSize = 16; // 原图按钮文字字高 45px → 16pt
  static const double _btnLabelGap = 4.6; // 圆底到文字框

  final ZegoService _zego = ZegoService();

  bool _connected = false;
  bool _muted = false;
  bool _showKeypad = false;
  bool _ended = false;
  bool _hotline = false; // 10086 / 10010：本机直接播放客服语音，不等 B 接听
  String _attribution = '';

  int _seconds = 0;
  Timer? _timer;
  Timer? _ringTimer; // 振铃超时：对端不在线/没接听时必须自己收场

  @override
  void initState() {
    super.initState();
    // 通话页是深色彩色渐变背景，状态栏文字改浅色（与 iOS 原生通话界面一致）
    SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle.light);
    _startCall();
  }

  Future<void> _startCall() async {
    Globals.speakerOn = false; // 新一通默认听筒
    Globals.speakerOnNotifier.value = false;
    _zego.onSignalReceived = _onSignal;
    _zego.onCommandReceived = _onCommand;
    // v4.0.61：第三方通话（运营商来电）检测，来电即结束本通并告知 B 端
    RbVoice.instance.onCallEvent = _onCallEvent;
    _hotline = AudioManager.isHotline(widget.number);
    _attribution = await PhoneAttribution.lookup(widget.number);
    if (_ended) return;
    if (_hotline) {
      // 10086 / 10010：本地播放客服语音，不依赖 B 端在线/接听；
      // 先把号码+归属地发给 B 做纯展示（B 收到后不响铃、无需接听）。
      // 3 秒后再播放语音，通话计时从语音真正开始播放那一刻起（前 3 秒显示「正在呼叫...」）。
      unawaited(_inviteHotline());
      await Future<void>.delayed(const Duration(seconds: 3));
      if (_ended) return;
      _connected = true;
      if (mounted) setState(() {}); // 3 秒后先显示 00:00，等语音开始播放再计时
      final bool ok = await AudioManager().playHotlineVoice(
        widget.number,
        onComplete: () {
          if (_ended) return;
          unawaited(_finish(playBusy: false, notifyPeer: true));
        },
      );
      if (_ended) return;
      if (!ok) {
        debugPrint('[A] 特服语音资源不可用，按拨号失败收场');
        await _finish(playBusy: true, notifyPeer: true);
        return;
      }
      _startTimer(); // 语音已开始播放，从这一刻计时
      return;
    }
    try {
      await _zego.loginRoom('A_User');
      if (_ended) return;
      // 普通号码：Zego 音频会话初始化完成后再播回铃音，避免 init 的会话切换
      // 把铃声掐掉；B 接听、拒接、挂断或超时后停止
      unawaited(AudioManager().startRingback());
      await _zego.send(<String, dynamic>{
        'type': 'invite',
        'number': widget.number,
        'attribution': _attribution,
      });
    } catch (e) {
      // 登录/发信号失败以前会变成未捕获异常，界面永远停在「正在呼叫…」，
      // 除了杀 App 没有别的出路。这里直接收场并给一声忙音。
      debugPrint('[A] 拨打失败: $e');
      await _finish(playBusy: true, notifyPeer: true);
      return;
    }
    // 45 秒没人接就自己结束（真实电话 30~60 秒）。B 端没装、没网、
    // 或者人不在手机旁时，A 端否则会无限停在「正在呼叫…」。
    _ringTimer?.cancel();
    _ringTimer = Timer(const Duration(seconds: 45), () {
      if (_connected || _ended) return;
      debugPrint('[A] 振铃超时 45 秒无人接听，自动结束');
      _finish(playBusy: true, notifyPeer: true);
    });
  }

  /// 特服拨打时向 B 端发送纯展示 invite；即使 B 不在线/登录失败也不影响 A 端本地放音。
  Future<void> _inviteHotline() async {
    try {
      await _zego.loginRoom('A_User');
      if (_ended) return;
      await _zego.send(<String, dynamic>{
        'type': 'invite',
        'number': widget.number,
        'attribution': _attribution,
        'hotline': true,
      });
    } catch (e) {
      debugPrint('[A] 特服邀请 B 失败，仅本地播放: $e');
    }
  }

  void _onSignal(Map<String, dynamic> data) {
    if (_ended) return;
    final String type = (data['type'] ?? '').toString();
    if (type == 'accept') {
      if (_connected || _hotline) return;
      _connected = true;
      _ringTimer?.cancel();
      _startTimer();
      if (mounted) setState(() {});
      unawaited(_beginTalking());
    } else if (type == 'hangup' || type == 'reject') {
      _finish(playBusy: !_hotline);
    } else if (type == 'zego_carrier_end') {
      // 对端有第三方来电，这通被对端结束
      RbVoice.instance.logf('【第三方通话】对端因来电结束本通：${data['reason'] ?? ''}');
      _finish(playBusy: false);
    }
  }

  /// 本机侧第三方通话事件：运营商来电 / 自己拨出的蜂窝电话 / 会话被系统收走。
  /// 这一版没有 CallKit，被收走的麦克风拿不回来，只能立刻收尾并告知 B 端。
  void _onCallEvent(Map<String, dynamic> ev) {
    final String kind = (ev['kind'] ?? '').toString();
    if (!ThirdPartyCall.mustEndOurCall(kind)) return;
    if (_ended) return;
    RbVoice.instance.logf('【第三方通话】A 端收到 $ev，结束本通（已接通=$_connected）');
    unawaited(_finishByThirdParty(kind: kind));
  }

  Future<void> _finishByThirdParty({required String kind}) async {
    if (_ended) return;
    try {
      await _zego.send(<String, dynamic>{
        'type': 'zego_carrier_end',
        'reason': ThirdPartyCall.endReason(kind),
        'kind': kind,
      });
    } catch (_) {}
    await _finish(playBusy: false);
  }

  void _onCommand(String action) {
    if (action == 'busy' ||
        action == 'empty' ||
        action == 'power_off' ||
        action == 'in_call' ||
        action == 'unreachable') {
      AudioManager().playSound(action);
    } else if (action == 'stop') {
      AudioManager().stop();
    } else if (action == 'mute') {
      // B 端点「静音」：A 端停掉所有声音（回铃音等），进入接通计时（同真正接通）
      if (_connected || _hotline || _ended) return;
      _connected = true;
      _ringTimer?.cancel();
      AudioManager().stop();
      _startTimer();
      if (mounted) setState(() {});
      unawaited(Globals.updateCallRecord(widget.recordId, answered: true));
    }
  }

  /// B 端接听后：先停回铃音并把音频会话抢回通话模式，再开始推流。
  /// audioplayers 停铃声会把会话一起关掉，若不先 reassert，A 端会听不到 B。
  Future<void> _beginTalking() async {
    try {
      await AudioManager().stop();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      if (_ended) return;
      try {
        await RbVoice.instance.reassertSession();
      } catch (_) {}
      if (_ended) return;
      unawaited(_zego.startPublish()); // 对方接听：推自己的麦克风流
      unawaited(_zego.send(<String, dynamic>{'type': 'start_timer'}));
      unawaited(Globals.updateCallRecord(widget.recordId, answered: true));
    } catch (e) {
      debugPrint('[A] 接听后启动通话失败: $e');
    }
  }

  void _startTimer() {
    _timer?.cancel();
    _seconds = 0;
    _timer = Timer.periodic(const Duration(seconds: 1), (Timer t) {
      if (!mounted) return;
      setState(() => _seconds++);
    });
  }

  Future<void> _toggleSpeaker() async {
    final bool next = !Globals.speakerOn;
    setState(() {});
    await _zego.setSpeaker(next);
    if (mounted) setState(() {});
  }

  Future<void> _toggleMute() async {
    setState(() => _muted = !_muted);
    await ZegoExpressEngine.instance.muteMicrophone(_muted);
  }

  /// FaceTime 通话：唤起系统 FaceTime 视频通话（facetime:// 号码）。
  Future<void> _openFaceTime() async {
    final Uri uri = Uri.parse('facetime://${widget.number}');
    try {
      final bool ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok) throw Exception('launch failed');
    } catch (e) {
      debugPrint('[A] FaceTime 唤起失败: $e');
      if (!mounted) return;
      await showCupertinoDialog<void>(
        context: context,
        builder: (BuildContext c) => CupertinoAlertDialog(
          title: const Text('无法发起 FaceTime'),
          content: const Text('FaceTime 视频通话需在系统支持的环境中使用。'),
          actions: <Widget>[
            CupertinoDialogAction(
              onPressed: () => Navigator.of(c).pop(),
              child: const Text('好'),
            ),
          ],
        ),
      );
    }
  }

  /// 添加：打开通讯录（多方通话入口）。
  void _addCall() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext c) => const Scaffold(
          backgroundColor: Colors.white,
          body: SafeArea(child: ContactsView()),
        ),
      ),
    );
  }

  Future<void> _hangUp() async {
    await _zego.send(<String, dynamic>{'type': 'hangup'});
    // 自己挂断：直接回拨号页；对端挂断：_onSignal 里播 3 秒忙音后返回
    await _finish(playBusy: false);
  }

  Future<void> _finish({required bool playBusy, bool notifyPeer = false}) async {
    if (_ended) return;
    _ended = true;
    _timer?.cancel();
    _ringTimer?.cancel();
    if (notifyPeer) {
      try {
        await _zego.send(<String, dynamic>{'type': 'hangup'});
      } catch (_) {}
    }
    await AudioManager().stop(); // 先掐掉回铃音，再走挂断/忙音
    await Globals.updateCallRecord(
      widget.recordId,
      duration: _seconds,
      answered: _connected,
    );
    await _zego.stopPublish();
    await _zego.logoutRoom();

    if (playBusy) {
      await AudioManager().playSound('busy');
      await Future<void>.delayed(const Duration(seconds: 3));
      await AudioManager().stop();
    }
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _ringTimer?.cancel();
    AudioManager().stop();
    _zego.stopPublish();
    _zego.onSignalReceived = null;
    _zego.onCommandReceived = null;
    RbVoice.instance.onCallEvent = null;
    _zego.logoutRoom();
    // 离开通话页恢复深色状态栏（拨号页是浅色背景）
    SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle.dark);
    super.dispose();
  }

  String get _timeText {
    return _connected
        ? Globals.formatDuration(_seconds)
        : '正在呼叫...';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: CallBackground(
        colorful: true,
        child: SafeArea(
          child: _showKeypad ? _buildKeypadUI() : _buildCallUI(),
        ),
      ),
    );
  }

  // ================= 图7 / 图10 =================
  Widget _buildCallUI() {
    return Column(
      children: <Widget>[
        const SizedBox(height: 34),
        _buildNumberHeader(),
        const Spacer(),
        _buildActionGrid(),
        const SizedBox(height: 90),
        _hangUpBtn(),
        const SizedBox(height: 78.4),
      ],
    );
  }

  Widget _buildNumberHeader() {
    return Column(
      children: <Widget>[
        // 原生 iOS：号码大号在上，状态（正在呼叫.../计时）在下方
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              widget.number,
              maxLines: 1,
              style: const TextStyle(
                color: Colors.white,
                fontFamily: AppFonts.displayFamily,
                fontFamilyFallback: AppFonts.fallback,
                fontSize: 36,
                fontWeight: FontWeight.w400,
                letterSpacing: 0.3,
              ),
            ),
          ),
        ),
        const SizedBox(height: 1),
        Text(
          _timeText,
          style: const TextStyle(
            color: Colors.white,
            fontFamily: AppFonts.displayFamily,
            fontFamilyFallback: AppFonts.fallback,
            fontSize: 20,
          ),
        ),
      ],
    );
  }

  Widget _buildActionGrid() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 50.5),
      child: Column(
        children: <Widget>[
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              _actionBtn(_bgR1C1, _icMute, 22.33, 36.0, '静音', _toggleMute,
                  active: _muted, dx: 1.0, dy: -0.2),
              _actionBtn(_bgR1C2, _icKeypad, 30.67, 31.0, '拨号键盘', () {
                setState(() => _showKeypad = true);
              }, dx: 0.2, dy: -0.3),
              // v4.0.54：免提键跟随"真实路由"重建（点完后原生回读，见 ZegoService.setSpeaker），
              // 而不是只按点击意图画，杜绝"界面已变绿、实际还在听筒"的显示错位。
              ValueListenableBuilder<bool>(
                valueListenable: Globals.speakerOnNotifier,
                builder: (BuildContext ctx, bool speakerOn, Widget? _) => _actionBtn(
                    _bgR1C3, _icSpeaker, 38.67, 32.0, '免提', _toggleSpeaker,
                    active: speakerOn, dx: -0.5, dy: -0.5),
              ),
            ],
          ),
          const SizedBox(height: 19.5),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              // 未接通时（正在呼叫...）添加通话/FaceTime 置灰不可用，接通后才可操作
              _actionBtn(
                  _connected ? _bgR2C1 : _bgR2C1Dim, _icAdd, 26.67, 28.67, '添加通话',
                  _connected ? _addCall : null,
                  dx: 0.2, dy: -0.5),
              _actionBtn(
                  _connected ? _bgR2C2 : _bgR2C2Dim,
                  _icFacetime,
                  30.67,
                  18.67,
                  'FaceTime',
                  _connected ? _openFaceTime : null,
                  dx: 0.2,
                  dy: -0.5, letterSpacing: -0.35),
              _actionBtn(_bgR2C3, _icContacts, 39.67, 27.33, '通讯录', _addCall),
            ],
          ),
        ],
      ),
    );
  }

  Widget _actionBtn(
    String bg,
    String icon,
    double iconW,
    double iconH,
    String label,
    VoidCallback? onTap, {
    bool active = false,
    double dx = 0,
    double dy = 0,
    double letterSpacing = 0,
  }) {
    final bool enabled = onTap != null;
    return Pressable(
      onTap: onTap,
      pressedScale: 0.93,
      child: Column(
        children: <Widget>[
          SizedBox(
            width: _btnCircle,
            height: _btnCircle,
            child: Stack(
              alignment: Alignment.center,
              children: <Widget>[
                // v4.0.54：激活态换「纯白实心圆 + 黑图标」（对齐用户给的 iOS 12 原生截图），
                // 白圆按 253px/3=84.33pt 画，比 85pt 的按钮框每边内缩 0.33pt，正好落在原图像素上。
                if (active)
                  Positioned.fill(
                    child: Padding(
                      padding:
                          const EdgeInsets.all((_btnCircle - _btnActiveCircle) / 2),
                      child: const DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.white,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                  )
                else
                  Positioned.fill(
                    child: Image.asset(
                      bg,
                      fit: BoxFit.fill,
                      filterQuality: FilterQuality.high,
                    ),
                  ),
                Transform.translate(
                  offset: Offset(dx, dy),
                  child: Image.asset(
                    icon,
                    width: iconW,
                    height: iconH,
                    color: !enabled
                        ? _dimIcon
                        : (active ? _activeIcon : Colors.white),
                    colorBlendMode: BlendMode.srcIn,
                    filterQuality: FilterQuality.high,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: _btnLabelGap),
          Text(
            label,
            style: TextStyle(
              color: enabled ? Colors.white : _dimText,
              fontSize: _btnLabelSize,
              letterSpacing: letterSpacing,
            ),
          ),
        ],
      ),
    );
  }

  Widget _hangUpBtn() {
    return Pressable(
      onTap: _hangUp,
      pressedScale: 0.93,
      child: Container(
        width: _hangUpCircle,
        height: _hangUpCircle,
        alignment: Alignment.center,
        decoration: const BoxDecoration(
          color: _red,
          shape: BoxShape.circle,
        ),
        child: Transform.translate(
          offset: const Offset(0, -1.8),
          child: Image.asset(
            _icHandset,
            width: 40,
            height: 14,
            filterQuality: FilterQuality.high,
          ),
        ),
      ),
    );
  }

  // ================= 图8 通话中拨号键盘 =================
  Widget _buildKeypadUI() {
    return Column(
      children: <Widget>[
        const SizedBox(height: 8),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 22),
          child: Row(
            children: <Widget>[
              Spacer(),
              Icon(CupertinoIcons.info_circle, color: Colors.white, size: 24),
            ],
          ),
        ),
        const SizedBox(height: 26),
        _buildNumberHeader(),
        const SizedBox(height: 12),
        Expanded(
          child: NumberKeypad(
            onTap: (_) {},
            keyColor: const Color(0x2EFFFFFF),
            digitColor: Colors.white,
            letterColor: Colors.white,
            maxKeySize: 108,
            horizontalPadding: 22,
            verticalGap: 16,
          ),
        ),
        SizedBox(
          height: 96,
          child: Stack(
            alignment: Alignment.center,
            children: <Widget>[
              Pressable(
                onTap: _hangUp,
                pressedScale: 0.93,
                child: Container(
                  width: _hangUpCircle,
                  height: _hangUpCircle,
                  alignment: Alignment.center,
                  decoration: const BoxDecoration(
                    color: _red,
                    shape: BoxShape.circle,
                  ),
                  child: Transform.translate(
                    offset: const Offset(0, -1.8),
                    child: Image.asset(
                      _icHandset,
                      width: 40 * 1.06,
                      height: 14 * 1.06,
                      filterQuality: FilterQuality.high,
                    ),
                  ),
                ),
              ),
              Positioned(
                right: 40,
                child: Pressable(
                  onTap: () => setState(() => _showKeypad = false),
                  child: const Text(
                    '隐藏拨号键盘',
                    style: TextStyle(color: Colors.white, fontSize: 15),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
      ],
    );
  }
}
