import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 提示音播放：来电铃声 / 回铃音 / 忙音 / 空号
/// 资源文件：assets/audio/ring.wav、ringback.wav、busy.wav、empty_number.wav
/// 若资源缺失，自动降级为系统提示音，保证不会静默无反馈
class AudioManager {
  static final AudioManager _instance = AudioManager._internal();
  factory AudioManager() => _instance;
  AudioManager._internal();

  final AudioPlayer _player = AudioPlayer();
  StreamSubscription<void>? _completeSub;
  String _playing = '';
  int _gen = 0; // 防止 play() 尚未完成时 stop() 被旧一代播放覆盖

  static const Map<String, String> _assets = <String, String>{
    'ring': 'audio/ring.wav',
    'ringback': 'audio/ringback.wav',
    'busy': 'audio/busy.wav',
    'empty': 'audio/empty_number.wav',
    'power_off': 'audio/power_off.wav',
    'in_call': 'audio/in_call.wav',
    'unreachable': 'audio/unreachable.wav',
  };

  /// 10086 / 10010 本地回放语音（各只播放一遍）
  static const Map<String, String> _hotlineAssets = <String, String>{
    '10086': 'audio/hotline_10086.wav',
    '10010': 'audio/hotline_10010.wav',
  };

  /// 是否是 10086 / 10010 特服语音拨打
  static bool isHotline(String number) =>
      _hotlineAssets.containsKey(number.trim());

  /// 播放指定提示音；ring / ringback / busy 循环，empty 只播一遍
  Future<void> playSound(String soundName) async {
    if (soundName == 'stop') {
      await stop();
      return;
    }
    final String? asset = _assets[soundName];
    if (asset == null) return;
    final int gen = ++_gen;
    _completeSub?.cancel();
    _completeSub = null;
    try {
      await _player.stop();
      if (gen != _gen) return;
      // ring / ringback / busy 循环播放；其余（empty、关机、正忙、无法接通）播一遍
      final bool loop = soundName == 'ring' ||
          soundName == 'ringback' ||
          soundName == 'busy';
      await _player.setReleaseMode(loop ? ReleaseMode.loop : ReleaseMode.release);
      if (gen != _gen) return;
      await _player.setVolume(1.0);
      if (gen != _gen) return;
      await _player.play(AssetSource(asset));
      if (gen != _gen) {
        // 播放刚启动就被 stop() 取消（如 A 端秒接听），补一刀避免铃声串到通话里
        try {
          await _player.stop();
        } catch (_) {}
        return;
      }
      _playing = soundName;
    } catch (e) {
      if (gen != _gen) return;
      debugPrint('播放音频失败($asset): $e');
      _playing = '';
      // 资源缺失兜底
      SystemSound.play(SystemSoundType.alert);
    }
  }

  /// A 端拨打 10086 / 10010：播放对应的本地客服语音，播完回调 onComplete。
  /// 返回 false 表示本地资源不可用，由调用方决定降级方式。
  Future<bool> playHotlineVoice(String number, {void Function()? onComplete}) async {
    final String? asset = _hotlineAssets[number.trim()];
    if (asset == null) return false;
    final int gen = ++_gen;
    _completeSub?.cancel();
    _completeSub = null;
    try {
      await _player.stop();
      if (gen != _gen) return true;
      await _player.setReleaseMode(ReleaseMode.release);
      if (gen != _gen) return true;
      await _player.setVolume(1.0);
      if (gen != _gen) return true;
      _completeSub = _player.onPlayerComplete.listen((_) {
        if (gen != _gen) return;
        _completeSub?.cancel();
        _completeSub = null;
        _playing = '';
        onComplete?.call();
      });
      await _player.play(AssetSource(asset));
      if (gen != _gen) {
        try {
          await _player.stop();
        } catch (_) {}
        return true;
      }
      _playing = 'hotline';
      return true;
    } catch (e) {
      if (gen != _gen) return true;
      _completeSub?.cancel();
      _completeSub = null;
      debugPrint('播放音频失败($asset): $e');
      _playing = '';
      SystemSound.play(SystemSoundType.alert);
      return false;
    }
  }

  /// B 端来电时循环播放铃声
  Future<void> startRing() => playSound('ring');

  /// A 端拨出、等待 B 端接听时循环播放回铃音（1.5s 嘟 + 3.5s 静，5s 一循环）
  Future<void> startRingback() => playSound('ringback');

  Future<void> stop() async {
    _gen++;
    _completeSub?.cancel();
    _completeSub = null;
    _playing = '';
    try {
      await _player.stop();
    } catch (_) {}
  }

  bool get isPlaying => _playing.isNotEmpty;

  void dispose() {
    _gen++;
    _completeSub?.cancel();
    _completeSub = null;
    _playing = '';
    _player.dispose();
  }
}
