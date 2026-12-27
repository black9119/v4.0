import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:rb_voice/rb_voice.dart';

import 'app_fonts.dart';
import 'audio_manager.dart';
import 'dialer_screen.dart';
import 'glass.dart';
import 'globals.dart';
import 'phone_attribution.dart';
import 'pressable.dart';
import 'ui_b_panels.dart';
import 'zego_endpoint_store.dart';
import 'third_party_call.dart';
import 'zego_service.dart';

/// B 端：图11 接听页（常驻等待来电）
class BCallScreen extends StatefulWidget {
  const BCallScreen({super.key});

  @override
  State<BCallScreen> createState() => _BCallScreenState();
}

class _BCallScreenState extends State<BCallScreen> {
  static const Color _chip = Color(0xFF3A3A3C);
  static const Color _chipActive = Color(0xFF46415C);
  static const Color _grey = Color(0xFF8E8E93);
  static const Color _green = Color(0xFF34C759);
  static const Color _red = Color(0xFFFF3B30);

  final ZegoService _zego = ZegoService();

  // idle 等待来电 / ringing 来电中 / in_call 通话中 / mirror 10086/10010 仅展示
  String _status = 'idle';
  String _number = '';
  String _attribution = '';
  String _recordId = '';
  bool _hotline = false;
  int _seconds = 0;
  Timer? _timer;
  Timer? _mirrorTimer;
  int _callToken = 0;
  bool _accepting = false;
  bool _finishing = false;
  Map<String, dynamic>? _pendingInvite;
  // v4.0.61：对端因第三方来电把本通置为「保持」
  bool _peerHeld = false;

  // ---- ID 控制面板（输入框等控件在 IdControlPanel 内部）----
  String _switchPhase = 'idle';
  String _switchText = '';
  // v4.0.45：把"本通实际在用的音色"和"偏好（下一通用什么）"分开。
  // 热切失败时界面不能再显示成一个已经生效的新音色。
  String _voiceActual = '';
  bool _voiceSwitching = false;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    Globals.speakerOn = false; // v40：每次进来默认听筒
    Globals.speakerOnNotifier.value = false;
    // B 端已去掉「免提」「耳返」按钮：免提只在 A 端操作；耳返常关避免外放啸叫。
    Globals.sidetoneEnabled = false;
    _zego.onSignalReceived = _onSignal;
    // 线路切换的进度/结果（服务层推进，界面只负责显示）
    _zego.onSwitchStatus = (String phase, String text) {
      if (!mounted) return;
      setState(() {
        _switchPhase = phase;
        _switchText = text;
      });
    };
    await ZegoEndpointStore.ensureLoaded();
    await _zego.loginRoom('B_User');
    // v4.0.61：B 端自己也可能被运营商来电打断，同样收尾并告知 A 端
    RbVoice.instance.onCallEvent = _onCallEvent;
    // 上次选过音色进页面就预热，接听那一刻直接是变声后的声音
    if (Globals.voiceModel.isNotEmpty) {
      RbVoice.instance.preload(Globals.voiceModel);
    }
    // 降噪参数下发到原生侧（通话开始时还会再下发一次）
    await RbVoice.instance.setDenoise(
      on: Globals.denoiseOn,
      level: Globals.denoiseLevel,
    );
    if (!mounted) return;
    setState(() {});
  }

  void _onSignal(Map<String, dynamic> data) {
    final String type = (data['type'] ?? '').toString();
    if (type == 'invite') {
      // 正在真实通话中不接新来电；呼入/特服展示阶段收到新的 invite 视为对方重新拨打，
      // 直接覆盖旧来电（真实使用中 A 端超时/重拨时常见）。收尾中则排队，收完再响。
      if (_status == 'in_call') return;
      if (_finishing) {
        _pendingInvite = Map<String, dynamic>.from(data);
        RbVoice.instance.logf('来电：上一通收尾中，先挂起新来电 $_number');
        return;
      }
      _applyInvite(data);
    } else if (type == 'hangup' || type == 'reject') {
      if (_status == 'idle') return;
      _pendingInvite = null;
      _finishTalk();
    } else if (type == 'zego_carrier_end') {
      // A 端遇到运营商来电，本通由 A 端结束
      if (_status == 'idle') return;
      _pendingInvite = null;
      RbVoice.instance.logf('【第三方通话】A 端因来电结束本通：${data['reason'] ?? ''}');
      _showSnack(ThirdPartyCall.peerEndedText((data['reason'] ?? '').toString()));
      _finishTalk();
    } else if (type == 'zego_carrier_hold') {
      // 预留：越狱版 A 端把本通置为「保持」时用（现在 App 版不发这条）
      if (_status == 'idle') return;
      RbVoice.instance.logf('【第三方通话】A 端保持本通：${data['reason'] ?? ''}');
      _peerHeld = true;
      if (mounted) setState(() {});
      _showSnack('对方有来电，通话已保持');
    } else if (type == 'zego_carrier_resume') {
      if (_status == 'idle') return;
      _peerHeld = false;
      if (mounted) setState(() {});
      _showSnack('对方已恢复通话');
    }
  }

  /// B 端侧第三方通话事件：自己手机上来了真实电话，或音频会话被系统收走。
  void _onCallEvent(Map<String, dynamic> ev) {
    final String kind = (ev['kind'] ?? '').toString();
    if (!ThirdPartyCall.mustEndOurCall(kind)) return;
    if (_status == 'idle') return;
    RbVoice.instance.logf('【第三方通话】B 端收到 $ev，结束本通（状态=$_status）');
    unawaited(_finishByThirdParty(kind: kind));
  }

  Future<void> _finishByThirdParty({required String kind}) async {
    if (_status == 'idle' || _finishing) return;
    try {
      await _zego.send(<String, dynamic>{
        'type': 'zego_carrier_end',
        'reason': ThirdPartyCall.endReason(kind),
        'kind': kind,
      });
    } catch (_) {}
    _showSnack(ThirdPartyCall.isCarrierKind(kind) ? '有来电，通话已结束' : '音频被打断，通话已结束');
    await _finishTalk();
  }

  void _applyInvite(Map<String, dynamic> data) {
    // 如果旧状态还在响铃/特服展示，先清掉旧铃声和旧计时器
    if (_status != 'idle') {
      AudioManager().stop();
      _timer?.cancel();
      _timer = null;
      _mirrorTimer?.cancel();
      _mirrorTimer = null;
      _seconds = 0;
    }
    _callToken++;
    _accepting = false;
    _peerHeld = false;
    _number = (data['number'] ?? '').toString();
    _attribution = (data['attribution'] ?? '').toString();
    _hotline = data['hotline'] == true;
    _status = _hotline ? 'mirror' : 'ringing';
    // 用户可能正停在拨号盘/联系人这些二级页面（B 端首页才是通话页），
    // 来电界面会被盖住，只听到铃声却找不到接听按钮。先把上层路由全部收回。
    if (mounted) {
      final NavigatorState nav = Navigator.of(context);
      if (nav.canPop()) {
        nav.popUntil((Route<dynamic> r) => r.isFirst);
      }
    }
    if (mounted) setState(() {});
    if (_attribution.isEmpty) _resolveAttribution(_number);
    if (_hotline) {
      // 10086 / 10010：B 端只展示 A 端拨打的号码和归属地，不响铃、不需要接听。
      RbVoice.instance.logf('特服展示 $_number · $_attribution（无需接听）');
      _mirrorTimer?.cancel();
      _mirrorTimer = Timer(const Duration(seconds: 90), () {
        if (!mounted || _status != 'mirror') return;
        _finishTalk();
      });
      return;
    }
    RbVoice.instance.logf('来电 $_number · $_attribution');
    // 振铃阶段不再预热麦克风引擎。真机 B 端日志：来电时预热，会话还停在铃声的
    // Playback/44100，引擎就按 44100 建好了；接听时会话切成 48000，引擎被停、
    // 拉起报 -10868，只能重搭——那一下正好把 Zego 的输出单元拆掉，右侧声浪整段 0.0。
    // 现在改成：接听时先停铃声、把会话锁到 48k，再预热（见 _accept）。
    RbVoice.instance.logf('来电：振铃阶段不预热引擎（等接听、会话锁 48k 后再起）');
    _createRecord();
    unawaited(AudioManager().startRing()); // B 端振铃
  }

  /// 兼容旧版 A 端：invite 没带 attribution 时，B 端本地补查一次。
  Future<void> _resolveAttribution(String number) async {
    final String attr = await PhoneAttribution.lookup(number);
    if (!mounted || _status == 'idle' || _number != number) return;
    if (attr.isEmpty || attr == _attribution) return;
    setState(() => _attribution = attr);
  }

  Future<void> _createRecord() async {
    _recordId = await Globals.addCallRecord(_number, direction: 'in');
  }

  void _startTimer() {
    _timer?.cancel();
    _seconds = 0;
    _timer = Timer.periodic(const Duration(seconds: 1), (Timer t) {
      if (!mounted) return;
      setState(() => _seconds++);
    });
  }

  Future<void> _openDialer() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext c) => const DialerScreen(),
      ),
    );
    if (!mounted) return;
    setState(() {});
  }

  bool _acceptStillValid(int token) =>
      mounted &&
      token == _callToken &&
      !_finishing &&
      (_status == 'ringing' || _status == 'in_call');

  void _showSnack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(text),
        duration: const Duration(seconds: 5),
        backgroundColor: const Color(0xFFB3261E),
      ),
    );
  }

  Future<void> _accept() async {
    if (_status == 'idle') {
      _snack('当前没有来电');
      return;
    }
    if (_status != 'ringing') return;
    if (_accepting || _finishing) {
      RbVoice.instance.logf('接听：忽略重复点击（accepting=$_accepting finishing=$_finishing）');
      return;
    }
    final int token = ++_callToken;
    _accepting = true;
    RbVoice.instance.logf('接听：点击接听 号码=$_number 音色=${Globals.voiceModel}');
    // 先切 UI：原生 iPhone 点接听后立即进入通话计时，不让用户等音频链路
    // 初始化完才有反馈（以前 setState 在几次 await 之后，任何一步异常都会
    // 表现成「点接听没反应」）。
    setState(() => _status = 'in_call');
    _startTimer();
    // v4.0.56：B 端进入通话态就开近距离熄屏（贴脸黑屏、抬手亮屏，同原生电话）
    unawaited(RbVoice.instance.setProximity(on: true));
    try {
      // 自动轮换：接听前推进到序列下一个音色（手动切回原声时已关闭，不切）。
      // 必须在预热之前完成，保证本通预热/推流用的就是新音色。
      if (Globals.autoVoiceEnabled) {
        final String autoId = await Globals.advanceAutoVoice();
        RbVoice.instance.logf(
            '接听：自动轮换音色 -> ${Globals.voiceLabel(autoId)}($autoId)');
        if (mounted) setState(() {});
      }
      // v4.0.45：记下"本通实际在用的音色"，和"偏好"分开显示。
      // 以前界面上只有 Globals.voiceModel（偏好），热切失败时标签照样是新音色，
      // 用户看到的就是"切了没变"。
      _voiceActual = Globals.voiceModel;
      _voiceSwitching = false;
      RbVoice.instance.logf('接听：停铃声');
      await AudioManager().stop(); // 先停铃声，再开麦
      if (!_acceptStillValid(token)) return;
      // audioplayers 停铃声会把音频会话一起关掉，App 掉回 SoloAmbient，
      // 对方的声音和耳返就全没了。停完立刻抢回来，稍后再补一次。
      await Future<void>.delayed(const Duration(milliseconds: 120));
      if (!_acceptStillValid(token)) return;
      // 只在推流前抢一次会话（此时 Zego 还没开始播远端流，不会和它抢）。
      // 之前 900ms 那次落在通话中，会把 Zego 的输出单元拆掉，远端彻底没声。
      await RbVoice.instance.reassertSession();
      if (!_acceptStillValid(token)) return;
      // 仅在启用原生变声时预热引擎；原声模式不起 VPIO，避免与 Zego 抢锁。
      // v20：预热只装模型（inline），绝不建 AVAudioEngine。
      if (Globals.useNativeVoice && ZegoService.voiceDeferSeconds == 0) {
        // 等麦克风引擎先就绪，最多等 1.5 秒；没就绪也继续，
        // 原生侧还有 3 秒兜底，绝不会把接听流程卡死
        final int warm = await RbVoice.instance
            .prewarm(
                pitch: Globals.nativeVoicePitch,
                vpio: Globals.vpioEnabled,
                inline: true,
                voice: Globals.voiceModel)
            .timeout(const Duration(milliseconds: 1500), onTimeout: () => 0);
        if (!_acceptStillValid(token)) return;
        RbVoice.instance.logf('接听：预热结果 rate=$warm（inline：只装模型）');
      } else if (Globals.useNativeVoice) {
        RbVoice.instance.logf(
            '接听：自检包，前 ${ZegoService.voiceDeferSeconds} 秒不起引擎，到点再切变声');
      }
      if (!_acceptStillValid(token)) return;
      // 放一声 880Hz 自检音：听到=本机输出链路正常，听不到=问题在本机，别再去查对方。
      // v23：开了变声（inline）就不放了 —— 它会从喇叭出来被麦克风收进去，
      // 经过变声变成一声怪叫传给对方，A 那边听到的是"啾"。
      if (!(Globals.useNativeVoice && ZegoService.voiceDeferSeconds == 0)) {
        RbVoice.instance.playProbe();
      }
      RbVoice.instance.logFootprint('接听前');
      if (!_acceptStillValid(token)) return;
      // 确保仍在房间（App 从后台回来/首次登录抖动后，直接 send 会失败）
      try {
        await _zego.loginRoom('B_User');
      } catch (e) {
        RbVoice.instance.logf('接听：补登录房间失败 $e');
      }
      if (!_acceptStillValid(token)) return;
      // accept 信令最多重发 3 次：Zego setRoomExtraInfo 偶发失败时不能让 A 一直振铃
      Object? sendErr;
      for (int attempt = 1; attempt <= 3; attempt++) {
        try {
          await _zego.send(<String, dynamic>{'type': 'accept'});
          sendErr = null;
          break;
        } catch (e) {
          sendErr = e;
          RbVoice.instance.logf('接听：发送 accept 第 $attempt 次失败 $e');
          await Future<void>.delayed(Duration(milliseconds: 250 * attempt));
          if (!_acceptStillValid(token)) return;
        }
      }
      if (sendErr != null) {
        RbVoice.instance.logf('接听：accept 信令发送失败，结束本通 $sendErr');
        _showSnack('接听失败：信令发送失败，请重试');
        await _hangUp();
        return;
      }
      if (!_acceptStillValid(token)) return;
      RbVoice.instance.logf('接听：已发出 accept，开始推流');
      await _zego.startPublish(); // 推自己的麦克风流
      if (!_acceptStillValid(token)) return;
      if (_zego.voiceModelLoadFailed) {
        RbVoice.instance.logf('接听：MeanVC2 模型加载失败，B 端直接挂断');
        await _hangUp();
        _showSnack('MeanVC2 模型加载失败，已挂断');
        return;
      }
      RbVoice.instance.logf('接听：推流流程结束');
      // 变声链路没起来时明确提示，避免「对象说完全没变声」而这边毫不知情
      final String? fallback = _zego.voiceFallbackReason;
      if (fallback != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(fallback),
            duration: const Duration(seconds: 5),
            backgroundColor: const Color(0xFFB3261E),
          ),
        );
      }
      // 变声未生效的红字提示依赖 _zego 状态，推流结束后立刻刷新一次面板
      if (mounted) setState(() {});
      final String recordId = _recordId;
      if (recordId.isNotEmpty) {
        await Globals.updateCallRecord(recordId, answered: true);
      }
    } catch (e) {
      // 任何一步异常都要给用户明确提示，并且恢复到可再次接听的状态，
      // 不能停在静默的 in_call/ringing 卡死。
      RbVoice.instance.logf('接听异常：$e');
      if (!mounted || token != _callToken) return;
      _showSnack('接听失败：$e');
      try {
        await _zego.stopPublish();
      } catch (_) {}
      if (!mounted || token != _callToken) return;
      _timer?.cancel();
      _seconds = 0;
      if (_status != 'idle' && !_finishing) {
        // v4.0.56：接听失败退回响铃态，熄屏也要跟着退（振铃时贴脸不能黑屏）
        unawaited(RbVoice.instance.setProximity(on: false));
        setState(() => _status = 'ringing');
        // 恢复振铃，允许用户再点一次接听
        unawaited(AudioManager().startRing());
      }
    } finally {
      if (token == _callToken) _accepting = false;
    }
  }

  Future<void> _hangUp() async {
    if (_status == 'idle' || _finishing) return;
    _finishing = true;
    _callToken++;
    _accepting = false;
    _peerHeld = false;
    try {
      await _zego.send(<String, dynamic>{'type': 'hangup'});
    } catch (_) {
      // 发送失败也继续本地收尾，避免界面卡在通话中
    }
    await _finishTalk(alreadyFinishing: true);
  }

  Future<void> _finishTalk({bool alreadyFinishing = false}) async {
    if (!alreadyFinishing && (_finishing || _status == 'idle')) return;
    _finishing = true;
    _callToken++;
    _accepting = false;
    _peerHeld = false;
    _timer?.cancel();
    _mirrorTimer?.cancel();
    _mirrorTimer = null;
    final int duration = _seconds;
    final bool answered = _status == 'in_call';
    final bool wasHotline = _hotline;
    final String recordId = _recordId;
    try {
      await AudioManager().stop();
      await _zego.stopPublish();
      // 通话中选的新音色：MeanVC2 之间走 1KB 声纹热切，本通立即生效；
      // 原声或热切失败则下一通生效。挂断后把原生侧模型对齐到 Globals.voiceModel：
      // 原声则释放模型，换角则预装。模型加载失败直接挂断时不再重复装坏模型。
      if (!wasHotline && !_zego.voiceModelLoadFailed) {
        RbVoice.instance.preload(Globals.voiceModel);
      }
      if (recordId.isNotEmpty) {
        await Globals.updateCallRecord(
          recordId,
          duration: duration,
          answered: answered,
        );
      }
    } catch (_) {
      // 收尾异常不应把界面卡在通话中
    } finally {
      _recordId = '';
      _number = '';
      _attribution = '';
      _hotline = false;
      _seconds = 0;
      _status = 'idle';
      _finishing = false;
      _voiceSwitching = false; // v4.0.45：换声状态不跨通话残留
      // v4.0.56：挂断必须成对关掉近距离熄屏，否则之后普通页面也会贴脸黑屏
      unawaited(RbVoice.instance.setProximity(on: false));
      if (mounted) setState(() {});
      final Map<String, dynamic>? pending = _pendingInvite;
      _pendingInvite = null;
      if (pending != null) {
        // 收尾期间挂起的新来电，现在立即响铃
        _applyInvite(pending);
      }
    }
  }

  Future<void> _sendCommand(String action) async {
    await _zego.send(<String, dynamic>{'type': 'command', 'action': action});
    if (!mounted) return;
    const Map<String, String> labels = <String, String>{
      'busy': '播放忙音',
      'empty': '播放空号',
      'power_off': '播放关机',
      'in_call': '播放正忙',
      'unreachable': '播放无法接通',
      'mute': '静音',
    };
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已发送：${labels[action] ?? action}'),
        duration: const Duration(milliseconds: 800),
      ),
    );
  }

  // ---------------- 变声预设（下拉选择） ----------------

  /// 音色行显示：通话中显示"本通实际在用的"，非通话显示偏好；切换中显示"切换中…"。
  String get _voiceRowValue {
    if (_voiceSwitching) return '切换中…';
    if (_status == 'in_call') {
      return _voiceActual.isEmpty
          ? '原声（本通）'
          : '${Globals.voiceLabel(_voiceActual)}（本通）';
    }
    return Globals.voiceModel.isEmpty
        ? '原声'
        : Globals.voiceLabel(Globals.voiceModel);
  }

  /// 音色行下面的小字：把"本通"和"下一通"说清楚。
  String get _voiceSubText {
    final String actual = _voiceActual.isEmpty ? '原声' : Globals.voiceLabel(_voiceActual);
    if (_status == 'in_call') {
      if (Globals.voiceModel != _voiceActual) {
        return '端侧音色：本通 $actual；下一通 ${Globals.voiceLabel(Globals.voiceModel)}';
      }
      return '端侧音色：$actual（通话中可实时切换）';
    }
    return Globals.voiceModel.isEmpty
        ? '不变声，系统直采原声'
        : '端侧音色：${Globals.voiceLabel(Globals.voiceModel)}（接听时启用）';
  }

  String get _denoiseText {
    if (!Globals.denoiseOn) return '关';
    if (Globals.denoiseLevel <= 0) return '轻';
    if (Globals.denoiseLevel >= 2) return '强';
    return '标准';
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), duration: const Duration(seconds: 2)),
    );
  }

  Future<void> _applyVoiceModel(String id) async {
    final String prevPref = Globals.voiceModel;
    final String prevActual = _voiceActual;
    setState(() {
      Globals.voiceModel = id;
      _voiceSwitching = true;
    });
    await Globals.saveVoiceModel(id);
    // 手动切换后对齐自动轮换：序列音色从该位置继续，原声关闭自动轮换。
    await Globals.syncAutoVoiceFromManual(id);
    // 只在非通话时预编译/释放模型（id 为空串=原声，原生据此释放已装载模型）。
    // 通话中永远不要触发模型装载：那会占住原生锁并重装 103MB。
    final bool publishing = _zego.isPublishing;
    if (!publishing) {
      RbVoice.instance.preload(id);
    }

    String timing;
    if (!publishing) {
      timing = '（接听后生效）';
      _voiceActual = id; // 不在通话中，本通口径跟着偏好走
    } else if (!_zego.isNativeCaptureOn) {
      timing = '（本通从原声开始，下一通生效）';
    } else {
      // 通话中：真的下发一次，并按原生的结果码如实反映
      final int code = await _zego.setVoiceModelCode(id);
      if (code == 1) {
        _voiceActual = id;
        timing = '（通话中已生效）';
      } else if (code == 2) {
        _voiceActual = id;
        timing = '（已写入，音频恢复后立即生效）';
      } else {
        // 没切成功：偏好保留（下一通仍用新音色），但本通的事实必须说清楚，
        // 界面标签不能继续假装已经切过去了。
        final String why =
            _zego.lastVoiceSwitchError.isNotEmpty ? _zego.lastVoiceSwitchError : '原因见 voice.log';
        if (mounted) setState(() => _voiceSwitching = false);
        _snack('本通未能切换到「${Globals.voiceLabel(id)}」：$why'
            '；本通仍为「${prevActual.isEmpty ? '原声' : Globals.voiceLabel(prevActual)}」，下一通按新音色接听');
        RbVoice.instance.logf('通话中切音色未生效 id=$id why=$why 本通=$prevActual 偏好=${Globals.voiceModel}');
        if (mounted) setState(() {});
        return;
      }
    }
    if (mounted) setState(() => _voiceSwitching = false);
    RbVoice.instance.logf('切音色 id=$id code_pref=$prevPref 本通=$_voiceActual $timing');
    _snack(id.isEmpty ? '已切回原声$timing' : '已切换：${Globals.voiceLabel(id)}$timing');
  }

  Future<void> _openPresetPicker() async {
    await showCupertinoModalPopup<void>(
      context: context,
      builder: (BuildContext c) => VoicePickerSheet(
        onPick: (String id) => _applyVoiceModel(id),
        onAutoChanged: (bool v) => Globals.saveAutoVoiceEnabled(v),
      ),
    );
  }

  /// 变声未生效时的红字提示（仅通话中显示）。
  /// 用户选了端侧音色（非原声），但这一通没跑上变声链路时给出原因，
  /// 避免「对方说完全没变声」而这边毫不知情。
  String? get _voiceWarnText {
    if (_status != 'in_call') return null;
    if (Globals.voiceModel.isEmpty) return null; // 原声：用户主动关闭变声
    final String? reason = _zego.voiceFallbackReason;
    if (reason != null && reason.isNotEmpty) return '变声未生效：$reason';
    if (!_zego.isNativeCaptureOn) return '变声未生效：变声引擎没启动，本通是原声';
    return null;
  }

  Future<void> _toggleDenoise() async {
    bool on;
    int level;
    if (!Globals.denoiseOn) {
      on = true;
      level = 1;
    } else if (Globals.denoiseLevel < 2) {
      on = true;
      level = Globals.denoiseLevel + 1;
    } else {
      on = false;
      level = 2;
    }
    setState(() {
      Globals.denoiseOn = on;
      Globals.denoiseLevel = level;
    });
    await Globals.saveDenoise(on, level);
    await RbVoice.instance.setDenoise(on: on, level: level);
    _snack(on ? '降噪已开（$_denoiseText）' : '降噪已关闭');
  }

  Future<void> _openFineTune() async {
    // MeanVC2 是端到端模型：半音滑块改的是 WSOLA 的 _shifter，对 MeanVC2
    // 完全无效，却会让用户以为改了音高。MeanVC2 下只保留真正生效的输出增益。
    final bool meanvc2 = Globals.isMeanvc2(Globals.voiceModel);
    double value = Globals.presetOffset;
    // 增益：没调过就用模型默认 1.0，调过就用上次的值（并收敛到 UI 有效范围）
    double gain = Globals.meanvc2Gain >= Globals.meanvc2GainMin
        ? Globals.meanvc2Gain
            .clamp(Globals.meanvc2GainMin, Globals.meanvc2GainMax)
            .toDouble()
        : 1.0;
    final double? result = await showCupertinoModalPopup<double>(
      context: context,
      builder: (BuildContext c) => Container(
        height: meanvc2 ? 236 : 320,
        decoration: const BoxDecoration(
          color: Color(0xF21C1C1E),
          borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
        ),
        child: StatefulBuilder(
          builder: (BuildContext ctx, StateSetter setLocal) {
            return Column(
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 14, 18, 0),
                  child: Row(
                    children: <Widget>[
                      Text(
                        meanvc2
                            ? '输出音量微调'
                            : '微调 ${Globals.currentPreset.name}',
                        style: const TextStyle(color: Colors.white, fontSize: 16),
                      ),
                      const Spacer(),
                      Pressable(
                        onTap: () => Navigator.of(ctx).pop(value),
                        child: const Text('完成',
                            style:
                                TextStyle(color: Color(0xFF0A84FF), fontSize: 15)),
                      ),
                    ],
                  ),
                ),
                if (!meanvc2) ...<Widget>[
                  const SizedBox(height: 4),
                  Text(
                    '${value >= 0 ? '+' : ''}${value.toStringAsFixed(1)} 半音',
                    style: const TextStyle(color: Colors.white, fontSize: 20),
                  ),
                  Slider(
                    value: value,
                    min: -3.0,
                    max: 3.0,
                    divisions: 12,
                    activeColor: const Color(0xFF0A84FF),
                    onChanged: (double v) => setLocal(() => value = v),
                  ),
                  const Text(
                    '在当前预设上整体压低沉或抬尖一点，范围 ±3 半音',
                    style: TextStyle(color: _grey, fontSize: 12),
                  ),
                  const SizedBox(height: 8),
                ] else
                  const SizedBox(height: 14),
                Text(
                  '输出增益 ${gain.toStringAsFixed(2)}×',
                  style: const TextStyle(color: Colors.white, fontSize: 15),
                ),
                Slider(
                  value: gain,
                  min: Globals.meanvc2GainMin,
                  max: Globals.meanvc2GainMax,
                  divisions: 36,
                  activeColor: const Color(0xFF0A84FF),
                  // 只动 MeanVC2 的输出电平，立刻生效，不用挂断重连
                  onChanged: (double v) {
                    setLocal(() => gain = v);
                    _zego.setNativeVoiceGain(v);
                  },
                ),
                const Text(
                  '变声输出音量。觉得比原声小就往上推，发炸就往下减',
                  style: TextStyle(color: _grey, fontSize: 12),
                ),
              ],
            );
          },
        ),
      ),
    );
    // 增益 Slider 是实时生效的，点空白关闭弹窗也要把当前值落盘
    await Globals.saveMeanvc2Gain(Globals.meanvc2Gain);
    if (!meanvc2 && result != null) {
      await Globals.savePresetOffset(result);
      await _zego.setNativeVoicePitch(Globals.nativeVoicePitch);
    }
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _saveAll() async {
    await Globals.savePreset(Globals.presetId);
    await Globals.savePresetOffset(Globals.presetOffset);
    await Globals.saveMeanvc2Gain(Globals.meanvc2Gain);
    await Globals.saveDenoise(Globals.denoiseOn, Globals.denoiseLevel);
    _snack('已保存：${Globals.currentPreset.name} · 降噪$_denoiseText');
  }

  @override
  void dispose() {
    unawaited(RbVoice.instance.setProximity(on: false)); // v4.0.56：退出页面兜底还原屏幕
    _timer?.cancel();
    _mirrorTimer?.cancel();
    AudioManager().stop();
    _zego.stopPublish();
    _zego.onSignalReceived = null;
    _zego.onSwitchStatus = null;
    RbVoice.instance.onCallEvent = null;
    _zego.logoutRoom();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: CallBackground(
        child: SafeArea(
          child: _status == 'mirror'
              ? _buildHotlineMirror()
              : _buildResponsiveControlBody(),
        ),
      ),
    );
  }

  /// 10086 / 10010：B 端只显示 A 端拨打的号码与归属地，不响铃、不显示接听键。
  Widget _buildHotlineMirror() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                _number,
                maxLines: 1,
                style: const TextStyle(
                  color: Colors.white,
                  fontFamily: AppFonts.displayFamily,
                  fontSize: 46,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 1,
                  fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                ),
              ),
            ),
            if (_attribution.isNotEmpty) ...<Widget>[
              const SizedBox(height: 12),
              Text(
                _attribution,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Color(0xFFB0B0B5),
                  fontSize: 17,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// B 端控制页按 iPhone XR（414×818 安全区）原生尺寸设计；
  /// 小屏（375×667 等 iOS 12 机型）整体等比缩到屏幕内，避免底部接听键被顶出屏幕。
  Widget _buildResponsiveControlBody() {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints c) {
        const double dw = 414;
        const double dh = 818;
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
              child: SizedBox(width: dw, height: dh, child: _buildControlBody()),
            ),
          ),
        );
      },
    );
  }

  Widget _buildControlBody() {
    return Column(
      children: <Widget>[
        const SizedBox(height: 12),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: <Widget>[
              Pressable(
                onTap: _openDialer,
                pressedScale: 0.92,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: const Color(0xFF3A3A3C),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(CupertinoIcons.chevron_left,
                          color: Color(0xFF0A84FF), size: 16),
                      SizedBox(width: 2),
                      Text(
                        '拨号键盘',
                        style: TextStyle(
                          color: Color(0xFF0A84FF),
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const Spacer(),
              const Text(
                'B 端（控制）',
                style: TextStyle(color: Color(0x8AFFFFFF), fontSize: 14),
              ),
              const Spacer(),
              const SizedBox(width: 82),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              _number.isEmpty ? '等待来电' : _number,
              maxLines: 1,
              style: TextStyle(
                color: _number.isEmpty
                    ? const Color(0xFF6E6E73)
                    : Colors.white,
                fontFamily: AppFonts.displayFamily,
                fontSize: 34,
                fontWeight: FontWeight.w300,
                fontFeatures: const <FontFeature>[
                  FontFeature.tabularFigures(),
                ],
              ),
            ),
          ),
        ),
        if (_attribution.isNotEmpty) ...<Widget>[
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Text(
              _attribution,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Color(0xFFB0B0B5),
                fontSize: 15,
              ),
            ),
          ),
        ],
        const SizedBox(height: 8),
        Text(
          _status == 'ringing'
              ? '来电中...'
              : (_peerHeld ? '对方有来电 · 通话保持中' : Globals.formatDuration(_seconds)),
          style: TextStyle(
            color: _peerHeld ? const Color(0xFFFF9F0A) : _grey,
            fontSize: 20,
            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(height: 18),
        Expanded(
          child: SingleChildScrollView(
            child: _buildPanel(),
          ),
        ),
        _buildMuteRow(),
        const SizedBox(height: 10),
        _buildCommandRow(),
        const SizedBox(height: 18),
        _buildAnswerRow(),
        const SizedBox(height: 24),
      ],
    );
  }

  Widget _buildPanel() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildVoiceCommandPanel(),
        _buildIdPanel(),
      ],
    );
  }

  /// 当前音色的配色（下拉入口左侧的小圆点，与弹层序号颜色一致）
  Color get _voiceAccent => voiceAccentFor(Globals.voiceModel);

  Widget _buildIdPanel() {
    final bool onCall = _status == 'in_call' || _status == 'mirror';
    final String busyText = onCall
        ? '通话中不可切换'
        : (_zego.switchBusy ? '切换中…' : '双端在线才可切换');
    return IdControlPanel(
      canSwitch: !onCall && _zego.canSwitchEndpoint,
      busyText: busyText,
      statusPhase: _switchPhase,
      statusText: _switchText,
      onSelect: _switchEndpoint,
      onSave: _saveEndpointFromInput,
    );
  }

  /// 选择线路：必须先跟对端确认，两端同时重建引擎才切得过去
  Future<void> _switchEndpoint(int index) async {
    await ZegoEndpointStore.ensureLoaded();
    if (index < 0 || index >= ZegoEndpointStore.endpoints.length) return;
    if (index == ZegoEndpointStore.current) {
      _snack('这条线路已经在用');
      return;
    }
    if (_status == 'in_call' || _status == 'mirror') {
      _snack('通话中不能切换线路，先挂断');
      return;
    }
    if (!_zego.canSwitchEndpoint) {
      _snack('正在切换中，稍等');
      return;
    }
    final ZegoEndpoint ep = ZegoEndpointStore.endpoints[index];
    if (!ep.isValid) {
      _snack('这条线路缺 AppSign，点开下面折叠行补上再切');
      return;
    }
    setState(() {
      _switchPhase = 'preparing';
      _switchText = '等待对端确认…';
    });
    await _zego.requestSwitch(index);
  }

  /// 保存输入框里的 AppID(+AppSign)，然后立刻尝试切过去
  Future<void> _saveEndpointFromInput(int appId, String appSign) async {
    if (_status == 'in_call' || _status == 'mirror') {
      _snack('通话中不能改线路，先挂断');
      return;
    }
    await ZegoEndpointStore.ensureLoaded();
    String sign = appSign;
    if (sign.isEmpty) {
      final int i = ZegoEndpointStore.endpoints
          .indexWhere((ZegoEndpoint e) => e.appId == appId);
      if (i >= 0) sign = ZegoEndpointStore.endpoints[i].appSign;
    }
    if (sign.isEmpty) {
      _snack('新 AppID 必须同时填 AppSign（点开下面的折叠行）');
      return;
    }
    final int index = await ZegoEndpointStore.upsert('线路', appId, sign);
    if (!mounted) return;
    final String tag =
        (index == ZegoEndpointStore.current) ? '（当前线路）' : '';
    _snack('已保存 AppID $appId$tag');
    await _switchEndpoint(index);
  }

  Widget _buildVoiceCommandPanel() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: GlassPanel(
        tint: const Color(0x16FFFFFF),
        blur: 28,
        radius: const BorderRadius.all(Radius.circular(14)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const Text(
                '变声与指令面板',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white, fontSize: 15),
              ),
              if (_voiceWarnText != null) ...<Widget>[
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: <Widget>[
                    const Icon(CupertinoIcons.exclamationmark_triangle_fill,
                        color: _red, size: 14),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        _voiceWarnText!,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: _red,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 10),
              _pickerRow(
                  label: '端侧音色',
                  value: _voiceRowValue,
                  accent: _voiceAccent,
                  onTap: _openPresetPicker),
              const SizedBox(height: 6),
              Text(
                _voiceSubText,
                style: const TextStyle(color: Color(0x99FFFFFF), fontSize: 11),
              ),
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  _chipBox('降噪·$_denoiseText', Globals.denoiseOn, _toggleDenoise),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: <Widget>[
                  _panelButton('微调', CupertinoIcons.slider_horizontal_3, _openFineTune),
                  _panelButton('保存', CupertinoIcons.arrow_down_to_line, _saveAll),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 胶囊款下拉：整行 999 圆角，右侧 chevron
  Widget _pickerRow({
    required String label,
    required String value,
    required VoidCallback onTap,
    Color? accent,
  }) {
    return Pressable(
      onTap: onTap,
      pressedScale: 0.97,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
        decoration: BoxDecoration(
          color: _chip,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: const Color(0x1FFFFFFF), width: 1),
        ),
        child: Row(
          children: <Widget>[
            if (accent != null) ...<Widget>[
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
              ),
              const SizedBox(width: 8),
            ],
            Text(
              label,
              style: const TextStyle(color: Color(0x99FFFFFF), fontSize: 13),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                value,
                textAlign: TextAlign.right,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 14),
              ),
            ),
            const SizedBox(width: 4),
            const Icon(CupertinoIcons.chevron_down,
                color: Color(0xFF0A84FF), size: 14),
          ],
        ),
      ),
    );
  }

  Widget _chipBox(String label, bool selected, VoidCallback onTap) {
    return Pressable(
      onTap: onTap,
      pressedScale: 0.93,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: selected ? _chipActive : _chip,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (selected)
              const Padding(
                padding: EdgeInsets.only(right: 4),
                child: Icon(CupertinoIcons.checkmark, color: Colors.white, size: 12),
              ),
            Text(
              label,
              style: const TextStyle(color: Colors.white, fontSize: 13),
            ),
          ],
        ),
      ),
    );
  }

  Widget _panelButton(String label, IconData icon, VoidCallback onTap) {
    return Pressable(
      onTap: onTap,
      pressedScale: 0.93,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
          color: const Color(0xFF3A3A3C),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, color: const Color(0xFF0A84FF), size: 16),
            const SizedBox(width: 6),
            Text(label,
                style: const TextStyle(color: Colors.white, fontSize: 13)),
          ],
        ),
      ),
    );
  }

  /// 静音：A 端拨号后、未接听前，点此让 A 端停掉所有声音并进入接通计时。
  Widget _buildMuteRow() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Center(
        child: Pressable(
          onTap: () => _sendCommand('mute'),
          pressedScale: 0.95,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 26, vertical: 11),
            decoration: BoxDecoration(
              color: _chipActive,
              borderRadius: BorderRadius.circular(20),
            ),
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(CupertinoIcons.mic_slash, color: Colors.white, size: 14),
                SizedBox(width: 6),
                Text('静音',
                    style: TextStyle(color: Colors.white, fontSize: 13)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCommandRow() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Wrap(
        alignment: WrapAlignment.center,
        spacing: 10,
        runSpacing: 8,
        children: <Widget>[
          _commandButton('播放忙音', () => _sendCommand('busy')),
          _commandButton('播放关机', () => _sendCommand('power_off')),
          _commandButton('播放正忙', () => _sendCommand('in_call')),
          _commandButton('播放无法接通', () => _sendCommand('unreachable')),
          _commandButton('播放空号', () => _sendCommand('empty')),
        ],
      ),
    );
  }

  Widget _commandButton(String label, VoidCallback onTap) {
    return Pressable(
      onTap: onTap,
      pressedScale: 0.95,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
        decoration: BoxDecoration(
          color: _chip,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Text(label,
            style: const TextStyle(color: Colors.white, fontSize: 13)),
      ),
    );
  }

  Widget _buildAnswerRow() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        if (_status != 'in_call') ...<Widget>[
          _circleButton(
            CupertinoIcons.phone_fill,
            _green,
            _accept,
          ),
          const SizedBox(width: 64),
        ],
        _circleButton(
          CupertinoIcons.phone_down_fill,
          _red,
          _hangUp,
        ),
      ],
    );
  }

  Widget _circleButton(IconData icon, Color color, VoidCallback onTap) {
    return Pressable(
      onTap: onTap,
      pressedScale: 0.93,
      child: Container(
        width: 70,
        height: 70,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        child: Icon(icon, color: Colors.white, size: 32),
      ),
    );
  }
}