import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:ios_voice_controller/globals.dart';
import 'package:rb_voice/rb_voice.dart';

/// web1.0：用自建 SFU/WebRTC 取代 Zego 的通话服务门面。
///
/// 对外方法和 [ZegoService] 保持一致，界面（a_call_screen / b_call_screen）
/// 只需把 `ZegoService` 换成 `SfuService`，其余调用代码不用改。
///
/// 音频链路：
///   rb_voice 采集 + MeanVC2 变声（inline:false，PCM 不走 Zego 回调）
///     → onPcm（48k 单声道 16bit）
///     → MethodChannel pushPcm
///     → 原生 RbAudioDevice 环形缓冲 → WebRTC ADM 上行
class SfuService {
  // ---------------- 配置 ----------------

  /// 信令地址。正式环境换成有公网 IP 的服务器。
  static String signalUrl = 'ws://127.0.0.1:3443';

  /// 房间号。1:1 通话用「双方约定的固定房间」即可，不必动态建房。
  static String roomId = 'rb-room-1';

  /// 可选 TURN（移动网络对称 NAT 下 P2P 打不通时需要）
  static List<String> iceServers = const <String>[
    'stun:stun.l.google.com:19302',
  ];

  // ---------------- 回调（与 ZegoService 同名） ----------------

  void Function(String action)? onCommandReceived;
  void Function(Map<String, dynamic> data)? onSignalReceived;

  // ---------------- 状态 ----------------

  bool get isPublishing => _publishing;
  bool get isNativeCaptureOn => _publishing && _captureOn;
  String? voiceFallbackReason;
  bool voiceModelLoadFailed = false;

  /// WebRTC 连接状态：new/connecting/connected/disconnected/failed/closed
  String connectionState = 'new';

  static const MethodChannel _channel = MethodChannel('rb_sfu');

  String _userId = '';
  bool _publishing = false;
  bool _captureOn = false;
  int _sampleRate = 48000;
  bool _handlerInstalled = false;

  // ---------------- 生命周期 ----------------

  Future<void> init() async {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler(_onNativeEvent);
    await _channel.invokeMethod<String>('version').catchError((Object _) => null);
    RbVoice.instance.logf('SfuService: 初始化完成（web1.0 自建 SFU）');
  }

  Future<void> _onNativeEvent(MethodCall call) async {
    final Map<String, dynamic> args = call.arguments is Map
        ? Map<String, dynamic>.from(call.arguments as Map)
        : <String, dynamic>{};

    switch (call.method) {
      case 'open':
        RbVoice.instance.logf('SFU: 信令已连接');
        break;
      case 'joined':
        final List peers = (args['peers'] as List?) ?? const <dynamic>[];
        RbVoice.instance.logf('SFU: 已入房，房内已有 ${peers.length} 人');
        if (peers.isEmpty) {
          // 房内没别人时会话还没建立，等 should-offer / peer-joined 再动
        }
        break;
      case 'state':
        connectionState = (args['state'] as String?) ?? 'unknown';
        RbVoice.instance.logf('SFU: 连接状态 $connectionState');
        if (connectionState == 'connected') {
          RbVoice.instance.reassertSession();
        }
        if (connectionState == 'failed') {
          _channel.invokeMethod<void>('restartIce').catchError((Object _) {});
        }
        break;
      case 'peer-left':
        RbVoice.instance.logf('SFU: 对端离开');
        onCommandReceived?.call('peer_left');
        break;
      case 'closed':
        RbVoice.instance.logf('SFU: 信令断开 code=${args['code']}');
        onCommandReceived?.call('signal_closed');
        break;
      case 'signal':
        final Object? data = args['data'];
        if (data is Map) {
          final Map<String, dynamic> m = Map<String, dynamic>.from(data);
          onSignalReceived?.call(m);
          final Object? cmd = m['action'];
          if (cmd is String) onCommandReceived?.call(cmd);
        }
        break;
    }
    return null;
  }

  // ---------------- 通话（对标 ZegoService） ----------------

  /// 入房前的用户标识，等价于 Zego 的 loginRoom(userId)
  Future<void> loginRoom(String userId) async {
    _userId = userId;
    await init();
  }

  /// 开始通话：起变声 → 挂 PCM 泵 → 连信令入房 → 等对端协商
  Future<void> startPublish() async {
    if (_publishing) return;
    voiceFallbackReason = null;
    voiceModelLoadFailed = false;

    bool osSupportsVoice = false;
    try {
      osSupportsVoice = await RbVoice.instance.meanvcAvailable();
    } catch (_) {}
    if (!osSupportsVoice) {
      voiceFallbackReason = '本机系统不支持端侧变声（需要 iOS 18），这一通是原声';
      RbVoice.instance.logf('SFU: 本机不支持端侧变声，直接原声直通');
    }

    // 1) 挂 PCM 泵：rb_voice 处理完的 PCM 原生侧直接喂给 WebRTC
    RbVoice.instance.onPcm = _onPcm;

    // 2) 起引擎。inline:false —— 不走「挂在 SDK 采集回调」那套，PCM 交回 Dart
    _sampleRate = await RbVoice.instance.enable(
      pitch: 0.0,
      voice: osSupportsVoice ? Globals.voiceModel : '',
      inline: false,
    );

    if (_sampleRate <= 0) {
      voiceFallbackReason = '变声引擎没启动（采集启动失败），这一通是原声';
      voiceModelLoadFailed = false;
      RbVoice.instance.logf('SFU: 采集没起来，改走原声（WebRTC 仍可收发）');
      RbVoice.instance.onPcm = null;
      _captureOn = false;
    } else {
      _captureOn = true;
      RbVoice.instance.logf('SFU: 变声引擎已起，rate=$_sampleRate');
    }

    // 3) 增益 / 耳返沿用全局设置
    if (Globals.meanvc2Gain >= Globals.meanvc2GainMin) {
      await RbVoice.instance.setGain(Globals.meanvc2Gain);
    }
    await RbVoice.instance.setSidetone(
      on: Globals.sidetoneEnabled,
      volume: Globals.sidetoneVolume,
    );

    // 4) 连信令入房（原生侧建 PeerConnection，主叫由服务端 should-offer 决定）
    await _channel.invokeMethod<dynamic>('join', <String, dynamic>{
      'url': signalUrl,
      'room': roomId,
      'uid': _userId.isEmpty ? 'me' : _userId,
      'iceServers': iceServers,
    });

    _publishing = true;
    RbVoice.instance.logf('SFU: 已入房 $roomId，等待对端');
  }

  /// 结束通话
  Future<void> stopPublish() async {
    if (!_publishing) return;
    _publishing = false;
    _captureOn = false;

    RbVoice.instance.onPcm = null;
    try {
      await _channel.invokeMethod<dynamic>('hangup');
    } catch (_) {}
    try {
      await RbVoice.instance.stop();
    } catch (_) {}
    RbVoice.instance.logf('SFU: 通话已结束');
  }

  /// 16bit 单声道 48k PCM → 原生
  void _onPcm(Uint8List data) {
    if (!_publishing || data.isEmpty) return;
    _channel.invokeMethod<dynamic>('pushPcm', <String, dynamic>{
      'data': data,
      'rate': _sampleRate > 0 ? _sampleRate : 48000,
      'channels': 1,
    }).catchError((Object _) => null);
  }

  // ---------------- 业务信号（对标 ZegoService.send） ----------------

  Future<void> send(Map<String, dynamic> data) async {
    final Map<String, dynamic> payload = Map<String, dynamic>.from(data);
    payload['id'] = DateTime.now().microsecondsSinceEpoch.toString();
    payload['from'] = _userId;
    await _channel.invokeMethod<dynamic>('signal', <String, dynamic>{
      'data': payload,
    });
  }

  Future<void> sendCommand(String action) async {
    await send(<String, dynamic>{'type': 'command', 'action': action});
  }

  // ---------------- 设备 / 语音控制 ----------------

  Future<void> setSpeaker(bool on) async {
    try {
      await _channel.invokeMethod<bool>('setSpeaker', <String, dynamic>{'on': on});
    } catch (_) {}
  }

  /// 切换音色。MeanVC2 支持热切（只换 256 维声纹，不重建会话）
  Future<bool> setVoiceModel(String id) async {
    final bool ok = await RbVoice.instance.setVoice(id);
    RbVoice.instance.logf('SFU: 切音色 $id -> ${ok ? "成功" : "失败"}');
    return ok;
  }

  Future<void> setNativeVoicePitch(double semitones) async {
    await RbVoice.instance.setPitch(semitones);
  }

  Future<void> setNativeVoiceGain(double gain) async {
    await RbVoice.instance.setGain(gain);
  }

  Future<void> setSidetone(bool on, {double? volume}) async {
    await RbVoice.instance.setSidetone(
      on: on,
      volume: volume ?? Globals.sidetoneVolume,
    );
  }

  /// 网络切换（WiFi ↔ 蜂窝）后重连
  Future<void> restartIce() async {
    await _channel.invokeMethod<void>('restartIce').catchError((Object _) {});
  }

  /// 排查用：上行样本数 / 丢弃数 / 下行回调次数 / 信令 RTT
  Future<Map<String, dynamic>> stats() async {
    try {
      final Map<String, dynamic>? m =
          await _channel.invokeMapMethod<String, dynamic>('stats');
      return m ?? <String, dynamic>{};
    } catch (_) {
      return <String, dynamic>{};
    }
  }

  Future<void> logoutRoom() async {
    await stopPublish();
    _userId = '';
    connectionState = 'closed';
  }
}
