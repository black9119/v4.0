import 'dart:async';
import 'dart:ui' show FontFeature;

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
  // 深色彩色渐变背景上的禁用灰（半透明白，叠加背景后呈灰）
  static const Color _dim = Color(0x66FFFFFF);
  static const Color _red = Color(0xFFFF3B30);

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
    _zego.onSignalReceived = _onSignal;
    _zego.onCommandReceived = _onCommand;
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
    }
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
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 22),
          child: Row(
            children: const <Widget>[
              Spacer(),
              // 原生右上角：信息图标（i）
              Icon(CupertinoIcons.info_circle, color: Colors.white, size: 24),
            ],
          ),
        ),
        const SizedBox(height: 24),
        _buildNumberHeader(),
        const Spacer(),
        _buildActionGrid(),
        const SizedBox(height: 34),
        _hangUpBtn(),
        const Spacer(),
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
                fontSize: 36,
                fontWeight: FontWeight.w600,
                letterSpacing: 1,
                fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
        const SizedBox(height: 6),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: const Color(0x26FFFFFF),
                borderRadius: BorderRadius.circular(3),
              ),
              child: Text(
                Globals.currentPort,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 10,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              _timeText,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 18,
                fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildActionGrid() {
    return Column(
      children: <Widget>[
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: <Widget>[
            _actionBtn(CupertinoIcons.mic_slash, '静音', _toggleMute, active: _muted),
            _actionBtn(CupertinoIcons.circle_grid_3x3, '拨号键盘', () {
              setState(() => _showKeypad = true);
            }),
            _actionBtn(CupertinoIcons.speaker_3, '免提', _toggleSpeaker,
                active: Globals.speakerOn),
          ],
        ),
        const SizedBox(height: 26),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: <Widget>[
            // 未接通时（正在呼叫...）添加通话/FaceTime 置灰不可用，接通后才可操作
            _actionBtn(CupertinoIcons.person_badge_plus, '添加通话',
                _connected ? _addCall : null),
            _actionBtn(
                CupertinoIcons.videocam, 'FaceTime', _connected ? _openFaceTime : null),
            _actionBtn(CupertinoIcons.person_solid, '通讯录', _addCall),
          ],
        ),
      ],
    );
  }

  Widget _actionBtn(
    IconData icon,
    String label,
    VoidCallback? onTap, {
    bool active = false,
  }) {
    final bool enabled = onTap != null;
    return Pressable(
      onTap: onTap,
      pressedScale: 0.93,
      child: Column(
        children: <Widget>[
          GlassCircle(
            size: 70,
            tint: const Color(0x2EFFFFFF),
            blur: 24,
            child: Icon(
              icon,
              color: !enabled
                  ? _dim
                  : (active ? const Color(0xFF34C759) : Colors.white),
              size: 30,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            label,
            style: TextStyle(
              color: enabled ? Colors.white : _dim,
              fontSize: 13,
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
        width: 78,
        height: 78,
        decoration: const BoxDecoration(
          color: _red,
          shape: BoxShape.circle,
        ),
        child: const Icon(CupertinoIcons.phone_down_fill, color: Colors.white, size: 34),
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
                  width: 80,
                  height: 80,
                  decoration: const BoxDecoration(
                    color: _red,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(CupertinoIcons.phone_down_fill, color: Colors.white, size: 36),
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
