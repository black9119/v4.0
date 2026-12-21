import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 提示音播放：来电铃声 / 忙音 / 空号
/// 资源文件：assets/audio/ring.wav、busy.wav、empty_number.wav
/// 若资源缺失，自动降级为系统提示音，保证不会静默无反馈
class AudioManager {
  static final AudioManager _instance = AudioManager._internal();
  factory AudioManager() => _instance;
  AudioManager._internal();

  final AudioPlayer _player = AudioPlayer();
  String _playing = '';

  static const Map<String, String> _assets = <String, String>{
    'ring': 'audio/ring.wav',
    'busy': 'audio/busy.wav',
    'empty': 'audio/empty_number.wav',
  };

  /// 播放指定提示音；ring / busy 循环，empty 只播一遍
  Future<void> playSound(String soundName) async {
    if (soundName == 'stop') {
      await stop();
      return;
    }
    final String? asset = _assets[soundName];
    if (asset == null) return;
    try {
      await _player.stop();
      await _player.setReleaseMode(
        soundName == 'empty' ? ReleaseMode.release : ReleaseMode.loop,
      );
      await _player.setVolume(1.0);
      await _player.play(AssetSource(asset));
      _playing = soundName;
    } catch (e) {
      debugPrint('播放音频失败($asset): $e');
      _playing = '';
      // 资源缺失兜底
      SystemSound.play(SystemSoundType.alert);
    }
  }

  /// B 端来电时循环播放铃声
  Future<void> startRing() => playSound('ring');

  Future<void> stop() async {
    if (_playing.isEmpty) return;
    _playing = '';
    try {
      await _player.stop();
    } catch (_) {}
  }

  bool get isPlaying => _playing.isNotEmpty;

  void dispose() {
    _player.dispose();
  }
}
