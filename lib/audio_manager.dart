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
  String _playing = '';
  int _gen = 0; // 防止 play() 尚未完成时 stop() 被旧一代播放覆盖

  static const Map<String, String> _assets = <String, String>{
    'ring': 'audio/ring.wav',
    'ringback': 'audio/ringback.wav',
    'busy': 'audio/busy.wav',
    'empty': 'audio/empty_number.wav',
  };

  /// 播放指定提示音；ring / ringback / busy 循环，empty 只播一遍
  Future<void> playSound(String soundName) async {
    if (soundName == 'stop') {
      await stop();
      return;
    }
    final String? asset = _assets[soundName];
    if (asset == null) return;
    final int gen = ++_gen;
    try {
      await _player.stop();
      if (gen != _gen) return;
      await _player.setReleaseMode(
        soundName == 'empty' ? ReleaseMode.release : ReleaseMode.loop,
      );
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

  /// B 端来电时循环播放铃声
  Future<void> startRing() => playSound('ring');

  /// A 端拨出、等待 B 端接听时循环播放回铃音（1.5s 嘟 + 3.5s 静，5s 一循环）
  Future<void> startRingback() => playSound('ringback');

  Future<void> stop() async {
    _gen++;
    _playing = '';
    try {
      await _player.stop();
    } catch (_) {}
  }

  bool get isPlaying => _playing.isNotEmpty;

  void dispose() {
    _gen++;
    _playing = '';
    _player.dispose();
  }
}
