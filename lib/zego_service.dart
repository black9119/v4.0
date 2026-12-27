import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:rb_voice/rb_voice.dart';
import 'package:zego_express_engine/zego_express_engine.dart';

import 'globals.dart';
import 'zego_endpoint_store.dart';

/// Zego 语音房 + A/B 端信令
///
/// 信令统一走房间附加信息（key = call_signal）。
/// 语音走真实的「推流 + 拉流」：只 loginRoom 是不会有声音的，
/// 必须 startPublishingStream 发自己的麦克风，并 startPlayingStream 拉对方的流。
class ZegoService {
  static final ZegoService _instance = ZegoService._internal();
  factory ZegoService() => _instance;
  ZegoService._internal();

  static const String _signalKey = 'call_signal';

  /// v19 自检用：接听后先跑这么多秒「原声」（完全不启本机引擎），到点再切变声链路。
  /// 目的：在同一通电话里做 A/B 对照，一次就能证明「本机引擎在跑 → 收不到对方」。
  /// 改回 0 即恢复「接听即变声」的正常行为。
  static const int voiceDeferSeconds = 0;

  /// 当前所处阶段，会打进声浪日志，方便事后按时间切片对照
  static String diagStage = '未开始';

  bool _initialized = false;
  String _userId = '';
  String _streamId = '';
  bool _publishing = false;

  /// 每次 startPublish/stopPublish 自增。挂断发生在推流启动窗口（_publishing
  /// 还没置 true）时，旧的 startPublish 协程恢复后凭它识别"这通已作废"。
  int _publishGen = 0;

  /// 2.0 原生变声是否已接管采集
  bool _customCapture = false;

  /// v20：变声挂在 Zego 自身的采集回调上（本机不再自建音频 IO）
  bool _inlineCapture = false;
  int _nativeSampleRate = 48000;
  int _pcmCount = 0;

  /// 当前变声设置（只在推流时才会真正生效，所以要先记住，推流后补设）
  ZegoVoiceChangerPreset? _voicePreset;
  double? _voicePitch;

  /// 正在拉取的远端流，避免重复开拉
  final Set<String> _playingStreams = <String>{};

  /// 当前房间内已知的远端流（onRoomStreamUpdate 维护）。清理残留拉流登记时，
  /// 靠它把「本通刚登记的远端流」立刻补拉回来，不让对端声音干等 3 秒兜底。
  final Set<String> _roomStreams = <String>{};

  /// 拉流代次。清理残留登记时自增，作废仍在 200ms 延迟里、尚未真正开拉的旧 _play；
  /// 避免旧 _play 延迟结束后又对同一个流重复 startPlayingStream（咔咔/爆音的根源）。
  int _playGen = 0;

  bool _roomJoined = false; // 是否真的在房间里，loginRoom 幂等判断用

  /// 收到 B 端发来的指令（忙音 / 空号）
  void Function(String action)? onCommandReceived;

  /// 收到任意信令：invite / accept / start_timer / hangup / command
  void Function(Map<String, dynamic> data)? onSignalReceived;

  /// 推流状态（调试用：state=2 且 errorCode=0 才算真正推上去了）
  void Function(String streamId, ZegoPublisherState state, int errorCode)?
      onPublishState;

  /// 拉流状态（调试用）
  void Function(String streamId, ZegoPlayerState state, int errorCode)?
      onPlayState;

  bool get isPublishing => _publishing;

  /// 这一通是否已经在跑原生采集（WSOLA 变声链路）。
  /// 界面据此判断：通话中手动切预设时，能不能当场生效。
  bool get isNativeCaptureOn => _customCapture;

  /// 变声链路没起来时的原因（非空表示这一通实际是原声）。
  /// 以前只在 debugPrint 里打，界面上完全看不出来，用户会以为「变声没效果」。
  String? voiceFallbackReason;


  // ==================== 线路（Zego AppID）切换 ====================

  /// idle / preparing（等对端确认）/ switching（重建引擎）/ verifying（等对端握手）/ done / failed
  String switchPhase = 'idle';

  /// 切换过程的状态变化，B 端面板据此显示「对端已同步 / 失败原因」
  void Function(String phase, String text)? onSwitchStatus;

  Timer? _switchTimer;
  Timer? _verifyTimer;
  Timer? _helloTimer;
  Completer<bool>? _ackCompleter;
  String _switchNonce = '';
  int _switchTarget = -1;

  bool get switchBusy =>
      switchPhase == 'preparing' ||
      switchPhase == 'switching' ||
      switchPhase == 'verifying';

  /// 通话中不许切：切线路必须销毁引擎重建，会把两端流全掐断
  bool get canSwitchEndpoint => !_publishing && !switchBusy;

  /// 当前线路（界面显示用）
  ZegoEndpoint get currentEndpoint => ZegoEndpointStore.active;

  /// MeanVC2 模型加载失败：不再降级原声，由 B 端直接挂断本通。
  bool voiceModelLoadFailed = false;

  Future<void> init() async {
    if (_initialized) return;
    // 线路池：默认内置线路，切过就在本地下次直接用，不用重装 App
    await ZegoEndpointStore.ensureLoaded();
    final ZegoEndpoint ep = ZegoEndpointStore.active;
    final ZegoEngineProfile profile = ZegoEngineProfile(
      ep.appId,
      ZegoScenario.Communication,
      appSign: ep.appSign,
    );
    RbVoice.instance.logf('Zego 建引擎：线路=${ep.name} appId=${ep.appId}');
    await ZegoExpressEngine.createEngineWithProfile(profile);

    // 静态回调必须紧跟着 createEngine 注册，并且绝对不能排在"调音频参数"后面：
    // _tuneAudio() 里全是各平台/版本支持度不一的 Zego API，任何一个抛异常，
    // 原来的写法会带着 _initialized=true 半途退出——回调再也不会注册，
    // 于是 onRoomStreamUpdate 永远不来，两端都拉不到流，表现为
    // 「整个 App 一次都没声音，只有重启才能恢复」，而且日志里看不出原因。
    ZegoExpressEngine.onRoomExtraInfoUpdate = _onRoomExtraInfoUpdate;
    ZegoExpressEngine.onRoomStreamUpdate = _onRoomStreamUpdate;
    ZegoExpressEngine.onPublisherStateUpdate = _onPublisherStateUpdate;
    ZegoExpressEngine.onPlayerStateUpdate = _onPlayerStateUpdate;
    ZegoExpressEngine.onPlayerRecvAudioFirstFrame = _onPlayerRecvAudioFirstFrame;

    // 音频参数调优失败不该拦住房登录/通话，只记录
    try {
      await _tuneAudio();
    } catch (e) {
      debugPrint('[Zego] 音频参数调优失败（继续）: $e');
      RbVoice.instance.logf('Zego 音频参数调优失败（继续）: $e');
    }
    // 放在最后：中途任何一步抛异常，下次进来还能重新走完整个初始化
    _initialized = true;
  }

  /// 真正收到对方第一帧音频才会回调。
  /// 「拉流 Playing 但一句话都没有」时，这一行有没有，直接决定问题在发端还是收端。
  static void _onPlayerRecvAudioFirstFrame(String streamID) {
    RbVoice.instance.logf('Zego 收到对方第一帧音频 stream=$streamID');
    RbVoice.instance.logSession('收到对方音频');
  }

  /// 通话音频参数：3A + 语音码率 + 听筒路由
  ///
  /// 杂音/回音的根子通常在这几处：没走系统回声消除的通话模式、
  /// 码率给太高（把底噪一起送出去）、走扬声器让对方声音又被自己的麦克风收回去。
  Future<void> _tuneAudio() async {
    final ZegoExpressEngine engine = ZegoExpressEngine.instance;
    try {
      // 通话模式：开启系统级回声消除，音量走通话音量
      await engine.setAudioDeviceMode(ZegoAudioDeviceMode.Communication);

      // 4.0.38：按 ZEGO 官方推荐，iOS 不调用 enableAEC（软件回声消除默认关闭、
      // 系统 VPIO 硬件 AEC 更好），也不调用 enableAGC（避免把 AEC 残留回声当小声语音抬上去）。
      // 之前强开 enableAEC(Aggressive) + enableAGC 叠加系统 AEC 且抬残留，是免提啸叫主因之一。
      // 噪声抑制（ANS）保留：抑制 A 端周围环境音。
      await engine.enableANS(true);
      await engine.setANSMode(ZegoANSMode.Medium);
      await engine.enableTransientANS(true);

      // 语音流：128kbps 单声道。
      // 48kbps 那档会把 4kHz 以上几乎全砍掉，变声后的女声一听就"闷、像对讲机"，
      // 这是上一版"变声极差"的一半原因（另一半是双端外放的回声）。
      await engine.setAudioConfig(
        ZegoAudioConfig.preset(ZegoAudioConfigPreset.HighQuality),
      );
      debugPrint('[Zego] 音频参数已调优（通话模式 + 系统AEC + ANS + 128kbps）');
    } catch (e) {
      debugPrint('[Zego] 音频参数设置失败: $e');
    }
  }
  /// 房间附加信息变更（信令）
  ///
  /// 不能在 Zego 的原生回调里同步再调 Zego API（重入原生 SDK 会闪退），
  /// 所以先把数据抄成纯 Dart 值，退出回调栈后再处理。
  static void _onRoomExtraInfoUpdate(
    String roomID,
    List<ZegoRoomExtraInfo> infoList,
  ) {
    final List<Map<String, String>> items = <Map<String, String>>[];
    for (final ZegoRoomExtraInfo info in infoList) {
      if (info.key != _signalKey) continue;
      items.add(<String, String>{'value': info.value});
    }
    if (items.isEmpty) return;
    Future<void>.microtask(() {
      for (final Map<String, String> item in items) {
        final Map<String, dynamic>? data =
            _instance._decode(item['value'] ?? '');
        if (data == null) continue;
        // 忽略自己发的信令
        if ((data['from'] ?? '').toString() == _instance._userId) continue;
        // 线路切换相关信令在服务层内部消化，不打扰界面
        if (_instance._handleSwitchSignal(data)) continue;
        if (data['type'] == 'command') {
          _instance.onCommandReceived?.call((data['action'] ?? '').toString());
        }
        _instance.onSignalReceived?.call(data);
      }
    });
  }

  /// 房间内有人开始 / 停止发流
  ///
  /// 同样要退出回调栈再拉流，不能在上游回调里同步调用 startPlayingStream。
  static void _onRoomStreamUpdate(
    String roomID,
    ZegoUpdateType updateType,
    List<ZegoStream> streamList,
    Map<String, dynamic> extendedData,
  ) {
    final List<Map<String, String>> items = <Map<String, String>>[];
    for (final ZegoStream stream in streamList) {
      items.add(<String, String>{
        'streamID': stream.streamID,
        'userID': stream.user.userID,
      });
    }
    if (items.isEmpty) return;
    final bool isAdd = updateType == ZegoUpdateType.Add;
    // 真机上 debugPrint 只进控制台，拉不到；这条是判断「B 到底有没有收到 A 的流」的唯一凭据
    final String desc = items
        .map((Map<String, String> e) => '${e['userID']}:${e['streamID']}')
        .join(', ');
    RbVoice.instance.logf(
        'Zego 房间流变更 room=$roomID add=$isAdd 共${items.length}条 [$desc] 我=${_instance._userId}');
    Future<void>.microtask(() {
      for (final Map<String, String> item in items) {
        final String streamId = item['streamID'] ?? '';
        if (streamId.isEmpty) continue;
        // 不拉自己的流
        if ((item['userID'] ?? '') == _instance._userId) continue;
        if (isAdd) {
          _instance._roomStreams.add(streamId);
          _instance._play(streamId);
        } else {
          _instance._roomStreams.remove(streamId);
          _instance._stopPlay(streamId);
        }
      }
    });
  }

  static void _onPublisherStateUpdate(
    String streamID,
    ZegoPublisherState state,
    int errorCode,
    Map<String, dynamic> extendedData,
  ) {
    debugPrint('[Zego] 推流状态 stream=$streamID state=$state error=$errorCode');
    RbVoice.instance.logf('Zego 推流状态 stream=$streamID state=$state error=$errorCode');
    _instance.onPublishState?.call(streamID, state, errorCode);
  }

  /// 远端声浪：0 = 收到的是静音，>0 = 对方真的在说话。
  /// 「听不到对方」到底是链路没数据还是播放没出声，这条能直接分开。
  static void _startLevelMonitor() {
    if (_levelOn) return;
    _levelOn = true;
    try {
      ZegoExpressEngine.onRemoteSoundLevelUpdate = (Map<String, double> levels) {
        if (levels.isEmpty) return;
        final MapEntry<String, double> kv = levels.entries.first;
        final int now = DateTime.now().millisecondsSinceEpoch;
        // 全程 0 就说明对方根本没在发声音，别在自己这边白折腾
        if (kv.value <= 0.01) {
          if (_silentSince == 0) _silentSince = now;
          if (now - _silentSince > 8000 && now - _lastSilentWarn > 15000) {
            _lastSilentWarn = now;
            RbVoice.instance.logf(
                '[阶段=$diagStage] 对方流持续静音 ${((now - _silentSince) / 1000).toStringAsFixed(0)}s：'
                '问题在对方发送端（麦克风权限/静音键/对方 App 采集没起来），不是本机播放');
          }
        } else {
          _silentSince = 0;
        }
        if (now - _lastLevelLog < 2000) return;
        _lastLevelLog = now;
        RbVoice.instance.logf(
            '[阶段=$diagStage] 右侧声浪 ${kv.key}=${kv.value.toStringAsFixed(1)}（0 表示收到的是静音）');
      };
      // 上行声浪：本机采集/推出去的能量。这一条是判断"到底谁没出声"的关键：
      // 右侧=0 且自己上行也=0 → 两边都没发；右侧=0 但自己上行>0 → 对方接收侧的问题。
      ZegoExpressEngine.onCapturedSoundLevelUpdate = (double level) {
        final int now = DateTime.now().millisecondsSinceEpoch;
        if (now - _lastCapLog < 2000) return;
        _lastCapLog = now;
        RbVoice.instance.logf(
            '[阶段=$diagStage] 上行声浪 ${level.toStringAsFixed(1)}（0 表示本机没采集到声音/没推出去）');
      };
      ZegoExpressEngine.instance
          .startSoundLevelMonitor(config: ZegoSoundLevelConfig(200, false));
      RbVoice.instance.logf('Zego 声浪监测已开启');
    } catch (e) {
      RbVoice.instance.logf('声浪监测启动失败: $e');
    }
  }

  static void _onPlayerStateUpdate(
    String streamID,
    ZegoPlayerState state,
    int errorCode,
    Map<String, dynamic> extendedData,
  ) {
    debugPrint('[Zego] 拉流状态 stream=$streamID state=$state error=$errorCode');
    RbVoice.instance.logf('Zego 拉流状态 stream=$streamID state=$state error=$errorCode');
    _instance.onPlayState?.call(streamID, state, errorCode);
  }

  static bool _levelOn = false;
  static int _lastLevelLog = 0;
  static int _lastCapLog = 0;
  static int _silentSince = 0;
  static int _lastSilentWarn = 0;

  Future<void> _play(String streamId) async {
    if (streamId.isEmpty) return;
    final int g = _playGen;
    if (_playingStreams.contains(streamId)) return;
    _playingStreams.add(streamId);
    try {
      // 让上游回调彻底返回，再拉流
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // 延迟期间若清理残留重开了一通（_playGen 变了），这次拉流作废，交给新一轮。
      // 注意：这里不 remove 登记——它可能已被清理 clear，或已被新一轮 _play 重新登记。
      if (g != _playGen) return;
      // 不传 canvas：只放音频，不建视频视图
      await ZegoExpressEngine.instance.startPlayingStream(streamId);
      _startLevelMonitor();
      // 走听筒了，音量给满（听筒比扬声器轻 10dB 以上，80 会嫌小）
      // Zego 拉流音量范围 0~200（100 只是默认值，不是上限）。
      // 4.0.38：A 端 200→140，给喇叭留线性区，避免满幅失真使系统 AEC 失效而免提啸叫。
      // 4.0.58：B 端 100→200。B 端已经去掉免提键、恒走听筒（日志里 路由=Receiver），
      // 听筒比扬声器轻 10dB 以上，100 就是"能听见但很小"；听筒外放不存在啸叫回路，
      // 所以这里可以给满。Zego 拉流音量 0~200，200 = 2 倍（+6dB）。
      final int playVolume = _userId == 'A_User' ? 140 : 200;
      await ZegoExpressEngine.instance.setPlayVolume(streamId, playVolume);
      RbVoice.instance.logf('Zego 开始拉流 $streamId（播放音量=$playVolume）');
      // B 端听筒音量还受系统音量键限制，程序改不了；如果 200 仍然偏小，
      // 下一步只能把 B 端也放出一个"音量加强"开关，而不是继续抬这个值。
    } catch (e) {
      _playingStreams.remove(streamId);
      debugPrint('[Zego] 拉流失败 $streamId: $e');
      RbVoice.instance.logf('Zego 拉流失败 $streamId: $e');
    }
  }

  Future<void> _stopPlay(String streamId) async {
    if (!_playingStreams.remove(streamId)) return;
    try {
      await ZegoExpressEngine.instance.stopPlayingStream(streamId);
      debugPrint('[Zego] 停止拉流 $streamId');
      RbVoice.instance.logf('Zego 停止拉流 $streamId');
    } catch (e) {
      debugPrint('[Zego] 停止拉流失败 $streamId: $e');
    }
  }

  Future<void> loginRoom(String userId) async {
    await init();
    // 幂等：同一房间重复 loginRoom 会被 SDK 当成"先退再登"，正在推/拉的流
    // 会被掐断。页面重建、二次进入通话页都会走到这里，所以在这里挡住。
    if (_userId == userId && _roomJoined) {
      debugPrint('[Zego] 已在房间 $_userId，跳过重复登录');
      return;
    }
    if (_roomJoined) {
      // 换身份（同一台机切 A/B）时先干净退出，避免两套身份互相踢
      await logoutRoom();
    }
    _userId = userId;
    final ZegoUser user = ZegoUser.id(userId);
    final ZegoRoomConfig config = ZegoRoomConfig.defaultConfig();
    await ZegoExpressEngine.instance.loginRoom(
      Globals.zegoRoomId,
      user,
      config: config,
    );
    _roomJoined = true;
    RbVoice.instance
        .logf('Zego 已登录房间=${Globals.zegoRoomId} 我=$userId 我的流=${Globals.zegoRoomId}_$userId');
  }

  /// 接听后调用：开始推本地麦克风流
  ///
  /// 麦克风采集放到推流这一刻才开，避开登录房间阶段就抢占音频会话；
  /// 并先等上游回调彻底返回，避免在 Zego 回调里重入原生 SDK。
  Future<void> startPublish() async {
    if (_publishing || _userId.isEmpty) return;
    final int pubGen = ++_publishGen;
    voiceModelLoadFailed = false;
    final String streamId = '${Globals.zegoRoomId}_$_userId';
    _streamId = streamId;
    try {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      if (_publishing || _userId.isEmpty || pubGen != _publishGen) return;
      // 铃声用 audioplayers 播过，音频会话可能停在「播放」态，
      // 这里重新锁回听筒 + 通话模式，保证硬件回声消除生效
      // v21：改回听筒。双端外放时，各自喇叭放出来的声音被自己的麦克风收回去，
      // A 听到的是「B 的变声 + 变声的回声」，听起来就是"极差"。
      // 听筒 + VoiceChat 自带硬件 AEC，是通话的正确形态；要外放由界面按钮手动切。
      // v22：蓝牙耳机连着的时候不要调这个 —— 一调就把路由从蓝牙抢回听筒，
      // 用户明明插着耳机却从手机听筒出声。
      bool bt = false;
      try {
        final Map<String, dynamic> info =
            await RbVoice.instance.audioInfo();
        final String route = (info['route'] ?? '').toString();
        bt = route.toLowerCase().contains('bluetooth');
        RbVoice.instance.logf('Zego: 当前路由=$route 蓝牙=$bt');
      } catch (_) {}
      if (bt) {
        RbVoice.instance.logf('Zego: 蓝牙耳机在，保持系统路由不干预');
      } else {
        await setSpeaker(Globals.speakerOn);
        RbVoice.instance.logf(
            'Zego: 通话路由=${Globals.speakerOn ? "免提(扬声器)" : "听筒"}（按界面按钮状态）');
      }
      // 4.0.39：软件 AEC 已整体关闭（enableAEC 不再调用），这里原来按路由设
      // setAECMode(Soft/Aggressive) 的两段调用一并删除——enableAEC 没开时它不生效，
      // 留着只会让人误以为还在走 Zego 软件回声消除。回声只交给系统 AEC（Communication）。
      RbVoice.instance.logf('Zego: 软件 AEC/AGC 已关闭，回声消除交给系统（Communication 模式）');
      await ZegoExpressEngine.instance
          .setAudioDeviceMode(ZegoAudioDeviceMode.Communication);
      RbVoice.instance.logf('Zego: 已设 Communication 模式');
      try {
        final Map<String, dynamic> info = await RbVoice.instance.audioInfo();
        final bool muted = await ZegoExpressEngine.instance.isMicrophoneMuted();
        RbVoice.instance.logf(
            '音频快照 权限=${info['perm']}(0未决 1拒绝 2允许) 会话=${info['category']}/${info['mode']} '
            '会话率=${info['sessionRate']} 路由=${info['route']} 音量=${info['volume']} '
            '引擎=${info['engineRunning']} 引擎率=${info['engineRate']} '
            '模型=${info['voiceReady']} 麦克风静音=$muted');
      } catch (e) {
        RbVoice.instance.logf('音频快照失败: $e');
      }
      _startLevelMonitor();
      // v19 自检：开了变声开关也先按住，前 N 秒走原声，到点再切（见下面的延时任务）
      final bool deferVoice = Globals.useNativeVoice && voiceDeferSeconds > 0;
      if (Globals.useNativeVoice && !deferVoice) {
        // 2.0：自定义采集。enableCustomAudioIO 必须在 startPublishingStream 之前
        await _startNativeCapture();
        if (pubGen != _publishGen) {
          RbVoice.instance.logf('Zego: 推流启动期间已挂断，放弃本通（清理采集）');
          if (_customCapture || _inlineCapture) await _stopNativeCapture();
          return;
        }
        if (voiceModelLoadFailed) {
          RbVoice.instance.logf('Zego: MeanVC2 模型加载失败，放弃推流（B 端直接挂断）');
          diagStage = '变声失败';
          if (_customCapture || _inlineCapture) await _stopNativeCapture();
          try {
            await ZegoExpressEngine.instance.muteMicrophone(true);
            await ZegoExpressEngine.instance.enableAudioCaptureDevice(false);
          } catch (_) {}
          return;
        }
      } else {
        // 关掉变声开关的分支：必须把采集源显式切回系统麦克风。
        // 上一通如果是自定义采集，这里不切回来就会一直停在 Custom，
        // 但已经没人往 Zego 送 PCM 了 —— 结果就是两端都听不到。
        await ZegoExpressEngine.instance
            .setAudioSource(ZegoAudioSourceType.Microphone);
        await ZegoExpressEngine.instance.enableAudioCaptureDevice(true);
        await ZegoExpressEngine.instance.muteMicrophone(false);
        diagStage = '原声(引擎关)';
        if (!Globals.useNativeVoice) {
          RbVoice.instance.logf('Zego: 采集源=Microphone（系统麦），静音=false');
        }
      }
      // 关键：新一通电话一定重新拉流。流 id 是固定的 <room>_<user>，
      // 上一通若异常收尾（对端杀进程、断网、来电直接挂断）没走到 logoutRoom，
      // _playingStreams 里还留着同一个 id，_play 的幂等判断就会直接 return，
      // 表现为「第二通电话 B 完全听不到 A」，而日志里却是一切正常。
      // 这里在推流前把登记和 SDK 侧会话一起清干净。
      if (_playingStreams.isNotEmpty) {
        RbVoice.instance
            .logf('Zego: 清掉上一通残留的拉流登记 [${_playingStreams.join(',')}]');
        for (final String stale in _playingStreams.toList()) {
          try {
            await ZegoExpressEngine.instance.stopPlayingStream(stale);
          } catch (_) {}
        }
        _playingStreams.clear();
      }
      // 竞态修复：onRoomStreamUpdate 可能在上面清理之前就触发了 _play(B_User)，
      // 而 _play 要先等 200ms 才真正 startPlayingStream。上面 clear 会把本通刚
      // 登记的流也一并清掉，200ms 后旧 _play 照拉 → 登记里没有、3 秒兜底再拉一次，
      // 同一路流被 startPlayingStream 两遍 = 不定时咔咔/爆音。
      // 这里自增代次作废还在延迟里的旧 _play，再按房间流列表立刻补拉本通的远端流。
      _playGen++;
      for (final String s in _roomStreams.toList()) {
        if (s.isEmpty) continue;
        if (!_playingStreams.contains(s)) _play(s);
      }
      if (pubGen != _publishGen) {
        RbVoice.instance.logf('Zego: 推流前已挂断，放弃本通');
        if (_customCapture || _inlineCapture) await _stopNativeCapture();
        return;
      }
      RbVoice.instance.logf('Zego: 准备 startPublishingStream $streamId');
      await ZegoExpressEngine.instance.startPublishingStream(streamId);
      _publishing = true;
      if (pubGen != _publishGen) {
        RbVoice.instance.logf('Zego: 推流刚启动但通话已挂断，立即停止');
        await stopPublish();
        return;
      }
      RbVoice.instance.logf('Zego: 推流已开始 $streamId');
      // v4.0.58：A 端上行增益。用户报" A 传 B 声音很小"，B 端已经给满播放音量，
      // 剩下的就在发端：A 端（iPhone 7）默认采集音量 100，开口说话只有 -30dBFS 左右。
      // 听筒场景（不贴耳说话）给 175（+4.9dB）；免提时给 130（+2.3dB），
      // 抬太多会把喇叭串回来的回声一起抬上去 → 啸叫。B 端自定义采集不吃这个参数。
      if (_userId == 'A_User') {
        final int capVol = Globals.speakerOn ? 130 : 175;
        try {
          await ZegoExpressEngine.instance.setCaptureVolume(capVol);
          RbVoice.instance.logf('Zego 采集音量=$capVol（A 端 免提=${Globals.speakerOn ? "开" : "关"}）');
        } catch (e) {
          RbVoice.instance.logf('Zego 采集音量设置失败：$e');
        }
      }
      // Zego 在起播放/推流那一瞬间会自己配一次音频会话，很容易把我们刚设好的
      // PlayAndRecord 顶成 SoloAmbient（A 端 iOS 12 就是这样，接起后 1 秒整个
      // 变成 SoloAmbient，采集和输出同时死）。这里在几个关键节点各校正一次，
      // 次数少、间隔开，不会和 Zego 形成互拆。
      if (_customCapture && !_inlineCapture) {
        for (final int ms in <int>[600, 1500, 3000]) {
          Future<void>.delayed(Duration(milliseconds: ms), () {
            if (!_publishing || _userId.isEmpty || !_customCapture) return;
            RbVoice.instance.reassertSession();
          });
        }
      }
      debugPrint('[Zego] 开始推流 $streamId');
      await _reapplyVoice();

      // v19 自检：同一通电话里做 A/B 对照。
      // 0~N 秒：完全不启本机引擎（纯 Zego 链路）；N 秒后：启引擎 + 切自定义采集。
      // 如果 B 的「右侧声浪」在前一段非零、后一段掉回 0，就等于在真机上证明了
      // 「本机 AVAudioEngine 一跑，Zego 就收不到对方」这条相关性。
      if (deferVoice) {
        voiceFallbackReason = '自检包：前 $voiceDeferSeconds 秒原声，之后自动切变声';
        RbVoice.instance.logf(
            '自检：前 $voiceDeferSeconds 秒走原声（本机引擎不启），到点再切变声链路');
        Future<void>.delayed(Duration(seconds: voiceDeferSeconds), () async {
          if (!_publishing) return;
          diagStage = '变声(引擎开)';
          RbVoice.instance.logf('自检：$voiceDeferSeconds 秒到，启引擎并切自定义采集');
          await _startNativeCapture();
          RbVoice.instance.logf(
              '自检：切换完成 自定义采集=$_customCapture 引擎率=$_nativeSampleRate '
              '回退原因=${voiceFallbackReason ?? '无'}');
        });
      }

      // 接听侧自检：拉流是靠 onRoomStreamUpdate 回调触发的，一旦这个回调没来
      // （时序/重入问题），B 就会一句都听不到 A，而界面上完全看不出异常。
      for (final int ms in <int>[2000, 6000]) {
        Future<void>.delayed(Duration(milliseconds: ms), () {
          RbVoice.instance.logf(
              'Zego 拉流快照(+${ms}ms) 已拉=[${_playingStreams.join(',')}] 推流=$_publishing');
          RbVoice.instance.logSession('拉流快照+${ms}ms');
        });
      }
      // 兜底：3 秒还没拉到任何流，就按固定对端 id 主动拉一次
      Future<void>.delayed(const Duration(seconds: 3), () {
        if (!_publishing || _playingStreams.isNotEmpty) return;
        final String peer = _userId == 'A_User' ? 'B_User' : 'A_User';
        final String peerStream = '${Globals.zegoRoomId}_$peer';
        RbVoice.instance.logf('Zego 兜底：3秒没拉到任何流，主动拉 $peerStream');
        _play(peerStream);
      });
    } catch (e) {
      _publishing = false;
      _publishGen++;
      // 推流启动中途抛错时原生采集可能已经挂上，按 generation 失效并收干净
      if (_customCapture || _inlineCapture) {
        try {
          await _stopNativeCapture();
        } catch (_) {}
      }
      RbVoice.instance.logf('Zego: 推流失败 $e');
      debugPrint('[Zego] 推流失败: $e');
    }
  }

  Future<void> stopPublish() async {
    _publishGen++;
    if (!_publishing) {
      // 启动窗口内挂断：_publishing 还没置 true，但原生引擎可能已经启起来。
      // 只收采集，不碰 Zego 的推流状态（startPublish 恢复后凭 generation 中止）。
      if (_customCapture || _inlineCapture) {
        diagStage = '空闲';
        await _stopNativeCapture();
      }
      return;
    }
    _publishing = false;
    // 复位电平监测的"静音计时"，否则上一通的静音会带到下一通，
    // 新通话一开始就误报「对方流持续静音 23s」。
    _silentSince = 0;
    _lastSilentWarn = 0;
    _lastLevelLog = 0;
    _lastCapLog = 0;
    // v32：挂断后必须关掉声浪监测。真机日志里 09:47:52 已 NoPublish，
    // 声浪回调还每 2 秒往 voice.log 写一条「上行声浪 0.0」，一直写到 10:02，
    // 10 分钟纯垃圾日志把 627KB 的现场证据淹掉，排查时全是噪声。
    try {
      await ZegoExpressEngine.instance.stopSoundLevelMonitor();
    } catch (_) {}
    diagStage = '空闲';
    try {
      await _stopNativeCapture();
      // 挂断时收起耳返监听；Globals.sidetoneEnabled 保留，下一通启动会按它重开。
      try {
        await ZegoExpressEngine.instance.enableHeadphoneMonitor(false);
      } catch (_) {}
      await ZegoExpressEngine.instance.stopPublishingStream();
      // v40：每一通结束都把免提复位到听筒，免得下一通无声外放
      Globals.speakerOn = false;
      Globals.speakerOnNotifier.value = false;
      try {
        await ZegoExpressEngine.instance.setAudioRouteToSpeaker(false);
      } catch (_) {}
      try {
        await RbVoice.instance.setSpeaker(false);
      } catch (_) {}
      debugPrint('[Zego] 停止推流 $_streamId');
    } catch (e) {
      debugPrint('[Zego] 停止推流失败: $e');
    }
  }

  /// 选择变声预设（None = 原声）。未推流时先记住，接听推流后自动补上。
  Future<void> applyVoicePreset(ZegoVoiceChangerPreset preset) async {
    _voicePreset = preset;
    _voicePitch = null;
    if (!_publishing) return;
    try {
      // 预设和音调参数互斥，切回预设前先把音调清零，避免上一次的 pitch 盖掉预设
      await ZegoExpressEngine.instance
          .setVoiceChangerParam(ZegoVoiceChangerParam(0.0));
      await ZegoExpressEngine.instance.setVoiceChangerPreset(preset);
      debugPrint('[Zego] 变声预设 -> ${preset.name}');
    } catch (e) {
      debugPrint('[Zego] 变声预设设置失败: $e');
    }
  }

  /// 用音调参数变声，pitch 取值 -12.0 ~ 12.0，0 为原声。
  Future<void> applyVoicePitch(double pitch) async {
    final double p = pitch.clamp(-12.0, 12.0).toDouble();
    _voicePitch = p;
    _voicePreset = null;
    if (!_publishing) return;
    try {
      await ZegoExpressEngine.instance
          .setVoiceChangerPreset(ZegoVoiceChangerPreset.None);
      await ZegoExpressEngine.instance
          .setVoiceChangerParam(ZegoVoiceChangerParam(p));
      debugPrint('[Zego] 变声音调 -> $p');
    } catch (e) {
      debugPrint('[Zego] 变声音调设置失败: $e');
    }
  }

  /// 推流成功后补设一次变声，避免采集启动把之前设置的变声冲掉
  Future<void> _reapplyVoice() async {
    // 自定义采集链路里的变声由原生 RbVoice（WSOLA/MeanVC2）负责，
    // Zego 自带的变声器不能再叠一遍，否则音调会被抬两次
    if (_customCapture) return;
    try {
      if (_voicePreset != null) {
        await ZegoExpressEngine.instance.setVoiceChangerPreset(_voicePreset!);
        debugPrint('[Zego] 补设变声预设 ${_voicePreset!.name}');
      } else if (_voicePitch != null) {
        await ZegoExpressEngine.instance
            .setVoiceChangerPreset(ZegoVoiceChangerPreset.None);
        await ZegoExpressEngine.instance
            .setVoiceChangerParam(ZegoVoiceChangerParam(_voicePitch!));
        debugPrint('[Zego] 补设变声音调 $_voicePitch');
      }
    } catch (e) {
      debugPrint('[Zego] 补设变声失败: $e');
    }
  }

  // ==================== 2.0 原生变声（自定义采集 + WSOLA） ====================

  /// 当前 Globals.voiceModel 指定的 MeanVC2 模型是否已真正装载成功。
  Future<bool> _isVoiceModelReady() async {
    if (Globals.voiceModel.isEmpty) return true;
    try {
      final Map<String, dynamic> info = await RbVoice.instance.audioInfo();
      final dynamic ready = info['voiceReady'];
      return ready is num && ready.toInt() == 1;
    } catch (_) {
      return false;
    }
  }

  /// 准备回退：停掉残留原生采集，并在模型加载失败时直接把麦克风关干净。
  Future<void> _stopCaptureForModelFailure() async {
    try {
      await RbVoice.instance.stop();
    } catch (_) {}
    try {
      await ZegoExpressEngine.instance.muteMicrophone(true);
      await ZegoExpressEngine.instance.enableAudioCaptureDevice(false);
    } catch (_) {}
  }

  /// 起原生采集并把处理后的 PCM 喂回 Zego
  Future<void> _startNativeCapture() async {
    final int gen = _publishGen;
    voiceFallbackReason = null;
    voiceModelLoadFailed = false;
    // 端侧变声（MeanVC2，跑在 ONNX Runtime 上）只面向 iOS 18 及以上；
    // 不支持的系统直接走 Zego 自带麦克风，少一层采集引擎。
    bool osSupportsVoice = false;
    try {
      osSupportsVoice = await RbVoice.instance.meanvcAvailable();
    } catch (_) {}
    if (!osSupportsVoice) {
      // 不支持端侧变声的系统交回 Zego 自带麦克风 + Zego 会话管理。
      voiceFallbackReason = '本机系统不支持端侧变声（需要 iOS 18），这一通是原声';
      diagStage = '原声(引擎关)';
      RbVoice.instance.logf('本机不支持 iOS 18 端侧变声，直接走 Zego 自带麦克风');
      _customCapture = false;
      try {
        await ZegoExpressEngine.instance
            .setAudioSource(ZegoAudioSourceType.Microphone);
        await ZegoExpressEngine.instance.enableAudioCaptureDevice(true);
        await ZegoExpressEngine.instance.muteMicrophone(false);
        RbVoice.instance.logf('已切到 Zego 自带麦克风（采集源 Microphone）');
      } catch (e) {
        debugPrint('[RbVoice] 切回 Zego 自带麦克风失败: $e');
      }
      // A 端锁定的需求是「一律原声」。Zego 自带的变声器是单例状态，
      // 只要历史上有过一次 setVoiceChangerPresetParam，_reapplyVoice 就会在
      // 每通电话把它重新叠到上行人声上 —— A 端就会莫名其妙被抬了音调。
      // 走这条分支时（A 端 / 本机采集没起来）显式关干净。
      _voicePreset = null;
      _voicePitch = null;
      try {
        await ZegoExpressEngine.instance
            .setVoiceChangerPreset(ZegoVoiceChangerPreset.None);
        await ZegoExpressEngine.instance
            .setVoiceChangerParam(ZegoVoiceChangerParam(0.0));
        RbVoice.instance.logf('已关闭 Zego 内置变声（本机走原声链路）');
      } catch (e) {
        debugPrint('[Zego] 关闭内置变声失败: $e');
      }
      return;
    }
    // 兜底：实时通话只支持 MeanVC2 音色；仅把「非空但非法」的旧音色 id
    // 收敛到默认音色。空串是用户明确选择的原声，不能强行改成默认明星音色。
    if (Globals.voiceModel.isNotEmpty && !Globals.isMeanvc2(Globals.voiceModel)) {
      final String forced = Globals.meanvc2VoiceModels.first[0];
      RbVoice.instance.logf(
          '音色「${Globals.voiceModel.isEmpty ? "未选" : Globals.voiceModel}」不适合实时通话，本通改用 $forced');
      await Globals.saveVoiceModel(forced);
    }
    try {
      RbVoice.instance.onPcm = _onNativePcm;
      // v20：先把采集源钉回系统麦克风，再让变声挂到 Zego 的采集回调上。
      // 上一通如果停在 Custom，这里不钉回来就没人往 SDK 送 PCM，等于哑掉。
      await ZegoExpressEngine.instance
          .setAudioSource(ZegoAudioSourceType.Microphone);
      await ZegoExpressEngine.instance.enableAudioCaptureDevice(true);
      await ZegoExpressEngine.instance.muteMicrophone(false);
      RbVoice.instance.logf('inline：采集源=Microphone（Zego 自己采，变声在 SDK 回调里做）');
      // 顺序很关键：先让模型/链路就绪，再接 SDK 的采集回调。
      // v32：inline 模式下音高一律传 0。MeanVC2 是端到端模型，音高参数根本不起作用，
      // 但真机日志里它一直是预设算出来的 9.9 半音（"prewarm 音调=9.9 半音"），
      // 一旦 MeanVC2 没装载成功、链路回落到 WSOLA 兜底，就会在原本的音高上再叠
      // +9.9 半音 —— 变成又尖又怪的卡通音，比原声还难听。兜底就该是干净的直通。
      _nativeSampleRate = await RbVoice.instance.enable(
        pitch: 0.0,
        voice: osSupportsVoice ? Globals.voiceModel : '',
        inline: true,
      );
      if (gen != _publishGen) {
        // 等 103MB 模型装载期间用户已经挂断：native enable 可能刚好把引擎
        // 起起来，这里必须立刻停掉并复位 Dart 侧标记，否则会残留下一次通话。
        RbVoice.instance.logf('采集启动返回时通话已结束，立即停引擎并放弃本通');
        _customCapture = false;
        _inlineCapture = false;
        _nativeSampleRate = 0;
        try {
          await RbVoice.instance.stop();
        } catch (_) {}
        return;
      }
      // 增益覆盖：上一通调过就续上，否则用模型自带默认
      if (Globals.meanvc2Gain >= Globals.meanvc2GainMin) {
        await RbVoice.instance.setGain(Globals.meanvc2Gain);
      }
      RbVoice.instance.logf(
          'MeanVC2 增益=${Globals.meanvc2Gain >= Globals.meanvc2GainMin ? Globals.meanvc2Gain.toStringAsFixed(2) : "模型默认"}');
      // 耳返状态跟着全局开关走：上一通开着的，这一通接着开
      await RbVoice.instance.setSidetone(
          on: Globals.sidetoneEnabled, volume: Globals.sidetoneVolume);
      if (_nativeSampleRate <= 0) {
        // 自己的采集没起来：MeanVC2 模型加载失败时不再降级原声，交给 B 端直接挂断；
        // 其余非模型故障才回退 Zego 自带麦克风，至少能通话。
        _customCapture = false;
        final bool modelFailed = Globals.useNativeVoice &&
            Globals.voiceModel.isNotEmpty &&
            !(await _isVoiceModelReady());
        if (modelFailed) {
          voiceModelLoadFailed = true;
          voiceFallbackReason = null;
          await _stopCaptureForModelFailure();
          RbVoice.instance.logf('MeanVC2 模型加载失败，不回退原声，由 B 端直接挂断');
          return;
        }
        voiceFallbackReason = '变声引擎没启动（采集启动失败），这一通是原声';
        debugPrint('[RbVoice] 采集没起来，回退 Zego 自带麦克风');
        RbVoice.instance.logf('采集没起来，回退 Zego 自带麦克风');
        // 原生采集没起来，先停掉残留引擎，避免和 Zego 自带麦抢音频会话
        await RbVoice.instance.stop();
        await ZegoExpressEngine.instance.enableAudioCaptureDevice(true);
        await ZegoExpressEngine.instance.muteMicrophone(false);
        return;
      }
      // v20：不再切自定义采集源。变声已经挂在 Zego 自己的采集回调上，
      // 采集源保持 Microphone —— 整机只有 Zego 一套音频 IO，
      // 远端播放不会再被我们自己的引擎拆掉（v16/v19 的哑都是这么来的）。
      _inlineCapture = true;
      _customCapture = true;
      diagStage = '变声(Zego采集回调)';
      RbVoice.instance.logf(
          'Zego 采集源保持 Microphone（inline：改的是 SDK 采集回调里的 PCM）');
      debugPrint('[RbVoice] 采集启动 rate=$_nativeSampleRate voice=${Globals.voiceModel} inline=true');
    } catch (e) {
      _customCapture = false;
      final bool modelFailed = Globals.useNativeVoice &&
          Globals.voiceModel.isNotEmpty &&
          !(await _isVoiceModelReady());
      if (modelFailed) {
        voiceModelLoadFailed = true;
        voiceFallbackReason = null;
        await _stopCaptureForModelFailure();
        debugPrint('[RbVoice] MeanVC2 模型加载异常: $e，B 端直接挂断');
        RbVoice.instance.logf('MeanVC2 模型加载异常: $e，不回退原声，由 B 端直接挂断');
        return;
      }
      voiceFallbackReason = '变声引擎启动异常（$e），这一通是原声';
      debugPrint('[RbVoice] 采集启动失败: $e');
      RbVoice.instance.logf('采集启动失败: $e，回退原声');
      try {
        await RbVoice.instance.stop();
        await ZegoExpressEngine.instance.enableAudioCaptureDevice(true);
        await ZegoExpressEngine.instance.muteMicrophone(false);
      } catch (_) {}
    }
  }

  /// v4.0.45：最近一次通话中切音色的失败原因（给界面显示）。
  String lastVoiceSwitchError = '';

  /// 通话中切换音色（MeanVC2，iOS 18+），返回结果码：
  /// 1 = 本通已生效；2 = 声纹已写入、音频恢复后立即生效；0 = 失败。
  /// 两个 MeanVC2 音色之间走声纹热切、本通立即生效；切回原声仍下一通生效。
  Future<int> setVoiceModelCode(String id) async {
    await Globals.saveVoiceModel(id);
    voiceFallbackReason = null;
    lastVoiceSwitchError = '';
    if (id.isEmpty) {
      lastVoiceSwitchError = '切回原声要下一通生效';
      return 0;
    }
    if (!_customCapture) {
      lastVoiceSwitchError = '本通没跑变声链路（原生采集没起来）';
      return 0;
    }
    try {
      final int code = await RbVoice.instance.setVoiceCode(id);
      lastVoiceSwitchError = RbVoice.instance.lastVoiceSwitchError;
      return code;
    } catch (e) {
      debugPrint('[RbVoice] 切换音色失败: $e');
      lastVoiceSwitchError = '$e';
      return 0;
    }
  }

  Future<bool> setVoiceModel(String id) async =>
      (await setVoiceModelCode(id)) > 0;

  Future<void> _stopNativeCapture() async {
    // 这里原来有 if (!_customCapture) return。问题在于"启用过程中途失败"的情形：
    // 原生侧可能已经 _running=YES 并挂上了采集回调，而 Dart 侧 _customCapture
    // 已经被置 false —— 于是收尾不会调原生 stop，引擎带着上一通的 _zRing/_zCount
    // 活到下一通。startInlineEngine 开头 `if (_running && _inline) return YES`
    // 会直接复用这份脏状态，新一通开头就可能放上一通的残留音频。
    // 原生 stop 本身是幂等的，无条件调用最稳。
    _customCapture = false;
    final bool inline = _inlineCapture;
    _inlineCapture = false;
    try {
      await RbVoice.instance.stop();
      if (!inline) {
        await ZegoExpressEngine.instance
            .setAudioSource(ZegoAudioSourceType.Microphone);
      }
    } catch (e) {
      debugPrint('[RbVoice] 采集关闭失败: $e');
    }
  }

  /// v40：免提开关。Zego 的 setAudioRouteToSpeaker 和原生 AVAudioSession
  /// PortOverride 一起设：Zego 负责外放/听筒与自身音频设备同步，原生负责
  /// 压过插件自己会话里的 override=None（否则只调 Zego 在本 App 里不生效）。
  Future<void> setSpeaker(bool on) async {
    Globals.speakerOn = on;
    Globals.speakerOnNotifier.value = on;
    bool ok = false;
    String route = '';
    bool matches = true;
    // v4.0.54：点完免提必须"回读真实路由"，不能只按意图写界面。
    // A 端 4.0.53 真机日志（iPhone 7 / iOS 12.5.7）里，08:33:57 点开免提时
    // 原生返回 failed、界面已经变成"开"，实际还挂在听筒上；31ms 后系统自己
    // 才切到 Speaker。挂断瞬间也出现过一次界面(听筒)/实际(Speaker)错位。
    // 现在：设一次 → 读 currentRoute 判定 → 不符就再压一次 override（第一下
    // 常被音频会话切换吃掉）→ 仍不符就把 UI 拉回真实状态。
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        await ZegoExpressEngine.instance.setAudioRouteToSpeaker(on);
      } catch (e) {
        debugPrint('[Zego] setAudioRouteToSpeaker 失败: $e');
      }
      try {
        ok = await RbVoice.instance.setSpeaker(on);
      } catch (e) {
        debugPrint('[RbVoice] setSpeaker 失败: $e');
      }
      await Future<void>.delayed(const Duration(milliseconds: 120));
      try {
        final Map<String, dynamic> info = await RbVoice.instance.audioInfo();
        route = (info['route'] ?? '').toString();
      } catch (_) {}
      final String r = route.toLowerCase();
      final bool isReceiver = r.contains('receiver');
      final bool isLoud =
          r.contains('speaker') || r.contains('bluetooth') || r.contains('headphone') ||
              r.contains('headset') || r.contains('airplay') || r.contains('usbaudio');
      if (r.isEmpty) {
        matches = true; // 读不到就当它生效，不去和系统抢
      } else if (on) {
        matches = !isReceiver; // 免提意图：只要不在听筒就算成功（蓝牙/耳机也算外放侧）
      } else {
        matches = isReceiver || isLoud; // 关免提意图：回到听筒即可
      }
      if (matches) break;
      RbVoice.instance.logf(
          '免提回读不符（第 ${attempt + 1} 次）：意图=${on ? "开" : "关"} 原生=${ok ? "ok" : "failed"} 路由=$route，再压一次');
    }
    // 按真实路由回写界面状态（读不到路由时保留用户意图）
    if (!matches && route.isNotEmpty) {
      final bool actualOn = !route.toLowerCase().contains('receiver');
      Globals.speakerOn = actualOn;
      Globals.speakerOnNotifier.value = actualOn;
    } else {
      Globals.speakerOnNotifier.value = on;
    }
    // v4.0.58：A 端切免提时同步上调/回落采集音量（免提抬高会把喇叭串音一起抬上去）
    if (_userId == 'A_User' && _publishing) {
      final int capVol = Globals.speakerOn ? 130 : 175;
      try {
        await ZegoExpressEngine.instance.setCaptureVolume(capVol);
      } catch (_) {}
    }
    final String msg =
        '免提 ${on ? "开" : "关"} 原生=${ok ? "ok" : "failed"} 路由=$route '
        '回读=${matches ? "一致" : "不一致(界面已按真实路由回写)"}';
    RbVoice.instance.logf(msg);
    debugPrint('[Audio] $msg');
  }

  /// 开/关耳返：B 端一边听对方，一边听自己变声后的效果
  ///
  /// v4.0.1 修复：v4.0 起变声挂在 Zego 的自定义采集处理回调里（inline 模式，
  /// 本机不再自建 AVAudioEngine）。旧耳返把声音排给原生引擎的播放节点
  /// `_selfPlayer`，但 inline 模式没有这个引擎，`_selfPlayer` 永远是 nil，
  /// 所以耳返一直没声。
  /// 改为使用 Zego 自带的耳机监听：`enableCustomAudioCaptureProcessing`
  /// 的回调发生在「耳返之前」，Zego 监听的就是我们改写后的变声 PCM；
  /// 而且播放复用 Zego 自己的音频 IO，不会和远端播放抢输出通道。
  Future<void> setSidetone(bool on, {double? volume}) async {
    Globals.sidetoneEnabled = on;
    if (volume != null) Globals.sidetoneVolume = volume;
    // Globals 里是 0~1.5，Zego 耳机监听音量是 0~200（默认 60）。
    final int zVol = (Globals.sidetoneVolume * 100).round().clamp(0, 200).toInt();
    String route = '';
    try {
      final Map<String, dynamic> info = await RbVoice.instance.audioInfo();
      route = (info['route'] ?? '').toString();
    } catch (_) {}
    try {
      await ZegoExpressEngine.instance.setHeadphoneMonitorVolume(zVol);
      await ZegoExpressEngine.instance.enableHeadphoneMonitor(on);
      RbVoice.instance.logf(
          '耳返(Zego 耳机监听) ${on ? "开" : "关"} 音量=$zVol 路由=$route');
    } catch (e) {
      RbVoice.instance.logf('耳返(Zego 耳机监听) 设置失败: $e');
    }
    // 不再调用 RbVoice.setSidetone：v4.0 只有 inline 链路，原生没有
    // AVAudioEngine，旧的播放节点挂不上去；耳返完全由 Zego 耳机监听负责。
  }

  /// 实时改 MeanVC2 输出增益（0.6~2.4）。0 表示交回模型默认值 1.0。
  Future<void> setNativeVoiceGain(double gain) async {
    final double g = gain <= 0.0
        ? 0.0
        : gain
            .clamp(Globals.meanvc2GainMin, Globals.meanvc2GainMax)
            .toDouble();
    Globals.meanvc2Gain = g;
    // 0 是"模型默认"哨兵值，不向原生下发；有效区间内的值统一按 0.6~2.4 传递。
    if (g < Globals.meanvc2GainMin) return;
    try {
      await RbVoice.instance.setGain(g);
      RbVoice.instance.logf('增益改为 ${g.toStringAsFixed(2)}');
    } catch (e) {
      debugPrint('[RbVoice] 改增益失败: $e');
    }
  }

  /// 实时改音调：正值升调（偏女），负值降调（偏男），0 为原声
  Future<void> setNativeVoicePitch(double semitones) async {
    Globals.nativeVoicePitch = semitones.clamp(-12.0, 12.0).toDouble();
    if (!_customCapture) return;
    try {
      await RbVoice.instance.setPitch(Globals.nativeVoicePitch);
    } catch (e) {
      debugPrint('[RbVoice] 改音调失败: $e');
    }
  }

  ZegoAudioSampleRate _rateEnum(int sr) {
    switch (sr) {
      case 16000:
        return ZegoAudioSampleRate.SampleRate16K;
      case 22050:
        return ZegoAudioSampleRate.SampleRate22K;
      case 24000:
        return ZegoAudioSampleRate.SampleRate24K;
      case 32000:
        return ZegoAudioSampleRate.SampleRate32K;
      case 44100:
        return ZegoAudioSampleRate.SampleRate44K;
      default:
        return ZegoAudioSampleRate.SampleRate48K;
    }
  }

  /// 16bit 单声道 PCM → Zego 自定义采集通道
  void _onNativePcm(Uint8List data) {
    if (!_publishing || data.isEmpty) return;
    // inline 模式下原生不再回吐 PCM（数据直接在 Zego 采集回调里换掉了），
    // 这里只做兜底，防止误把采集源又顶成自定义。
    if (_inlineCapture) return;
    _pcmCount++;
    if (_pcmCount == 1 || _pcmCount % 500 == 0) {
      RbVoice.instance.logf('Zego: 第 $_pcmCount 帧 PCM 长度=${data.length} rate=$_nativeSampleRate');
      RbVoice.instance.logFootprint('PCM');
    }
    try {
      ZegoExpressEngine.instance.sendCustomAudioCapturePCMData(
        data,
        data.length,
        ZegoAudioFrameParam(
          _rateEnum(_nativeSampleRate),
          ZegoAudioChannel.Mono,
        ),
        channel: ZegoPublishChannel.Main,
      );
    } catch (e) {
      debugPrint('[RbVoice] 送帧失败: $e');
    }
  }
  Future<void> send(Map<String, dynamic> data) async {
    final Map<String, dynamic> payload = Map<String, dynamic>.from(data);
    payload['id'] = DateTime.now().microsecondsSinceEpoch.toString();
    payload['from'] = _userId;
    await ZegoExpressEngine.instance.setRoomExtraInfo(
      Globals.zegoRoomId,
      _signalKey,
      jsonEncode(payload),
    );
  }

  /// 兼容旧代码：只发 command
  Future<void> sendCommand(String action) async {
    await send(<String, dynamic>{'type': 'command', 'action': action});
  }

  Future<void> logoutRoom() async {
    if (_userId.isEmpty) return;
    await stopPublish();
    for (final String id in _playingStreams.toList()) {
      await _stopPlay(id);
    }
    _roomStreams.clear();
    _playGen++;
    _userId = '';
    _roomJoined = false;
    try {
      await ZegoExpressEngine.instance.logoutRoom(Globals.zegoRoomId);
    } catch (e) {
      debugPrint('[Zego] 退出房间失败: $e');
    }
  }

  // ==================== 线路（AppID）切换 ====================

  /// 用当前选中的线路重建引擎，并自动用原身份重新登录房间。
  ///
  /// 换 AppID 只能销毁引擎重建（appID 写在 profile 里，创建后改不了），
  /// 所以这条路径上必须先把推/拉流全停干净，否则旧引擎的流会挂在新引擎上。
  Future<bool> restartEngine() async {
    final String keepUser = _userId;
    try {
      await logoutRoom();
    } catch (e) {
      RbVoice.instance.logf('切换线路：退出房间失败（继续）$e');
    }
    try {
      await ZegoExpressEngine.destroyEngine();
    } catch (e) {
      RbVoice.instance.logf('切换线路：销毁引擎失败（继续）$e');
    }
    _initialized = false;
    _roomJoined = false;
    _publishing = false;
    _customCapture = false;
    _inlineCapture = false;
    _playingStreams.clear();
    _roomStreams.clear();
    _playGen++;
    _publishGen++;
    _userId = '';
    try {
      await init();
    } catch (e) {
      RbVoice.instance.logf('切换线路：新建引擎失败 $e');
      return false;
    }
    if (keepUser.isNotEmpty) {
      try {
        await loginRoom(keepUser);
      } catch (e) {
        RbVoice.instance.logf('切换线路：重新登录房间失败 $e');
        return false;
      }
    }
    return _initialized;
  }

  /// B 端发起：把线路切到 [index]。
  ///
  /// 必须双端同时切，否则两端 appID 不同 = 进不了同一个房间 = 打不通。
  /// 流程：请求 → 对端确认 → 约定时刻双方重建 → 新房间互发 hello → 确认成功；
  /// 任何一步失败都回滚到上一条可用线路，绝不把两端留在不同房间。
  Future<void> requestSwitch(int index) async {
    await ZegoEndpointStore.ensureLoaded();
    if (index < 0 || index >= ZegoEndpointStore.endpoints.length) return;
    if (_publishing) {
      onSwitchStatus?.call('failed', '通话中不能切换线路，先挂断');
      return;
    }
    if (switchBusy) return;

    final ZegoEndpoint target = ZegoEndpointStore.endpoints[index];
    if (!target.isValid) {
      onSwitchStatus?.call('failed', '这条线路没填 AppSign，先用不了');
      return;
    }
    final String nonce = DateTime.now().millisecondsSinceEpoch.toString();
    _switchNonce = nonce;
    _switchTarget = index;
    switchPhase = 'preparing';
    onSwitchStatus?.call('preparing', '等待对端确认…');
    RbVoice.instance
        .logf('切换线路：请求 ${target.name} appId=${target.appId} nonce=$nonce');

    // 先落盘 pending：App 在切换途中被杀，下次启动会自动回滚
    await ZegoEndpointStore.beginPending(index, nonce);

    // 用「相对延时」而不是绝对时间戳：两台手机的时钟可能差几秒，
    // 传时间戳会让一端早切很久，另一端还在等。传延时则各自按本地时钟算，
    // 实际误差只有信令往返的 100ms 量级。
    const int leadMs = 2500;
    _ackCompleter = Completer<bool>();
    try {
      await send(<String, dynamic>{
        'type': 'zego_switch_prepare',
        'nonce': nonce,
        'name': target.name,
        'appId': target.appId,
        'appSign': target.appSign,
        'D': leadMs,
      });
    } catch (e) {
      _ackCompleter = null;
      await _abortSwitch('信令发不出去（可能不在房间），已取消切换');
      return;
    }

    bool acked = false;
    try {
      acked = await _ackCompleter!.future
          .timeout(const Duration(seconds: 3), onTimeout: () => false);
    } catch (_) {
      acked = false;
    }
    _ackCompleter = null;
    if (!acked) {
      await _abortSwitch('对端未响应，已取消切换（两端必须同时在线）');
      return;
    }
    _scheduleSwitchAt(
        DateTime.now().millisecondsSinceEpoch + leadMs);
  }

  void _scheduleSwitchAt(int epochMs) {
    int delay = epochMs - DateTime.now().millisecondsSinceEpoch;
    if (delay < 300) delay = 300;
    _switchTimer?.cancel();
    _switchTimer = Timer(Duration(milliseconds: delay), _performSwitch);
  }

  Future<void> _performSwitch() async {
    if (_switchTarget < 0) return;
    switchPhase = 'switching';
    onSwitchStatus?.call('switching', '切换中，正在重建语音引擎…');
    await ZegoEndpointStore.select(_switchTarget);
    final bool ok = await restartEngine();
    if (!ok) {
      await _rollbackSwitch('重建引擎失败，已回滚');
      return;
    }
    switchPhase = 'verifying';
    onSwitchStatus?.call('verifying', '等待对端握手…');
    // 反复打招呼：两端重建耗时不同，一次可能擦肩而过
    _startHelloLoop();
    _verifyTimer?.cancel();
    _verifyTimer = Timer(const Duration(seconds: 15), () {
      if (switchPhase == 'verifying') {
        _rollbackSwitch('对端未同步，已回滚到上一条线路');
      }
    });
  }

  void _startHelloLoop() {
    Timer? loop;
    loop = Timer.periodic(const Duration(milliseconds: 1200), (Timer t) async {
      if (switchPhase != 'verifying' && switchPhase != 'done') {
        t.cancel();
        return;
      }
      try {
        await send(<String, dynamic>{
          'type': 'zego_hello',
          'nonce': _switchNonce,
        });
      } catch (_) {}
    });
    _helloTimer = loop;
  }

  Future<void> _commitSwitch() async {
    if (_switchTarget < 0) return;
    _verifyTimer?.cancel();
    await ZegoEndpointStore.markGood(_switchTarget);
    switchPhase = 'done';
    onSwitchStatus?.call('done', '线路已切换：${ZegoEndpointStore.active.name}');
    RbVoice.instance.logf('切换线路：已生效 ${ZegoEndpointStore.active.name}');
    _switchTarget = -1;
    _switchNonce = '';
    // hello 循环继续跑一小会儿，让对端也能确认（对端可能晚 1~2 秒才重建完）
    Timer(const Duration(seconds: 10), () {
      _helloTimer?.cancel();
      if (switchPhase == 'done') switchPhase = 'idle';
    });
  }

  Future<void> _abortSwitch(String reason) async {
    _switchTimer?.cancel();
    _verifyTimer?.cancel();
    _helloTimer?.cancel();
    switchPhase = 'failed';
    _switchTarget = -1;
    _switchNonce = '';
    await ZegoEndpointStore.clearPending();
    // 注意：这里不能 select(lastGood)。abort 表示还没重建引擎，实际仍在原线路上，
    // 如果改了选中项却不重启引擎，界面显示的线路和真实 appID 就对不上了。
    onSwitchStatus?.call('failed', reason);
  }

  Future<void> _rollbackSwitch(String reason) async {
    _switchTimer?.cancel();
    _verifyTimer?.cancel();
    _helloTimer?.cancel();
    _switchTarget = -1;
    _switchNonce = '';
    await ZegoEndpointStore.clearPending();
    await ZegoEndpointStore.select(ZegoEndpointStore.lastGood);
    switchPhase = 'failed';
    await restartEngine();
    switchPhase = 'idle';
    onSwitchStatus?.call('failed', reason);
    try {
      await send(<String, dynamic>{'type': 'zego_rollback'});
    } catch (_) {}
  }

  /// 返回 true 表示这条信令已被线路切换逻辑吃掉
  bool _handleSwitchSignal(Map<String, dynamic> data) {
    final String type = (data['type'] ?? '').toString();
    if (type != 'zego_switch_prepare' &&
        type != 'zego_switch_ack' &&
        type != 'zego_switch_nack' &&
        type != 'zego_hello' &&
        type != 'zego_rollback') {
      return false;
    }

    if (type == 'zego_switch_prepare') {
      final String nonce = (data['nonce'] ?? '').toString();
      final int appId = int.tryParse((data['appId'] ?? 0).toString()) ?? 0;
      final String sign = (data['appSign'] ?? '').toString();
      final String name = (data['name'] ?? '').toString();
      int leadMs = int.tryParse((data['D'] ?? 0).toString()) ?? 2500;
      if (leadMs < 600) leadMs = 600;
      if (leadMs > 6000) leadMs = 6000;
      if (nonce.isEmpty || appId <= 0 || sign.isEmpty) return true;
      if (_publishing) {
        unawaited(send(<String, dynamic>{
          'type': 'zego_switch_nack',
          'nonce': nonce,
          'reason': '对端正在通话',
        }));
        return true;
      }
      if (switchBusy) {
        unawaited(send(<String, dynamic>{
          'type': 'zego_switch_nack',
          'nonce': nonce,
          'reason': '对端正在切换中',
        }));
        return true;
      }
      unawaited(() async {
        // 对端的 index 是他自己列表里的，本机必须按 AppID 落到自己的池里
        final int localIndex =
            await ZegoEndpointStore.upsert(name, appId, sign);
        _switchNonce = nonce;
        _switchTarget = localIndex;
        switchPhase = 'preparing';
        onSwitchStatus?.call('preparing', '对端请求切换线路…');
        await ZegoEndpointStore.beginPending(localIndex, nonce);
        await send(<String, dynamic>{
          'type': 'zego_switch_ack',
          'nonce': nonce,
        });
        // 扣掉信令已经飞过来的时间，双方尽量同一时刻重建
        _scheduleSwitchAt(DateTime.now().millisecondsSinceEpoch + leadMs - 200);
      }());
      return true;
    }

    if (type == 'zego_switch_ack') {
      final String nonce = (data['nonce'] ?? '').toString();
      if (nonce == _switchNonce &&
          _ackCompleter != null &&
          !_ackCompleter!.isCompleted) {
        _ackCompleter!.complete(true);
      }
      return true;
    }

    if (type == 'zego_switch_nack') {
      final String nonce = (data['nonce'] ?? '').toString();
      final String reason = (data['reason'] ?? '对端拒绝').toString();
      if (nonce == _switchNonce &&
          _ackCompleter != null &&
          !_ackCompleter!.isCompleted) {
        _ackCompleter!.complete(false);
      }
      unawaited(_abortSwitch('切换被拒绝：$reason'));
      return true;
    }

    if (type == 'zego_hello') {
      final String nonce = (data['nonce'] ?? '').toString();
      if (switchPhase == 'verifying' && nonce == _switchNonce) {
        unawaited(() async {
          await _commitSwitch();
          // 回一个 hello，让对端也能确认（它可能正等着我们的招呼）
          try {
            await send(<String, dynamic>{
              'type': 'zego_hello',
              'nonce': nonce,
            });
          } catch (_) {}
        }());
      }
      // 注意：done 阶段绝不能回 hello。两端都 done 时互相回包会变成无限乒乓，
      // 每个 hello 都触发一次回复，信令量会以网络速度涨上去。
      // 靠各自 commit 后的 hello 循环（10 秒）覆盖对端可能更慢的重建窗口。
      return true;
    }

    // zego_rollback：对端回了旧线路，本机也跟上，避免两端分居两个房间
    if (type == 'zego_rollback') {
      if (switchBusy) {
        unawaited(_rollbackSwitch('对端已回滚，本机同步回滚'));
      } else if (ZegoEndpointStore.current != ZegoEndpointStore.lastGood) {
        unawaited(() async {
          await ZegoEndpointStore.select(ZegoEndpointStore.lastGood);
          switchPhase = 'switching';
          await restartEngine();
          switchPhase = 'idle';
          onSwitchStatus?.call('idle', '已跟随对端回滚');
        }());
      }
      return true;
    }
    return false;
  }

  Map<String, dynamic>? _decode(String value) {
    try {
      final dynamic decoded = jsonDecode(value);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return null;
    } catch (_) {
      return null;
    }
  }
}
