import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 一条通话记录
class CallRecord {
  final String id;
  final String number;
  final int time; // 毫秒时间戳
  final int duration; // 通话秒数
  final bool answered; // 是否接通
  final String direction; // out: 我拨出 / in: 我接入

  const CallRecord({
    required this.id,
    required this.number,
    required this.time,
    required this.duration,
    required this.answered,
    required this.direction,
  });

  factory CallRecord.fromMap(Map<String, dynamic> m) {
    return CallRecord(
      id: (m['id'] ?? '').toString(),
      number: (m['number'] ?? '').toString(),
      time: int.tryParse((m['time'] ?? 0).toString()) ?? 0,
      duration: int.tryParse((m['duration'] ?? 0).toString()) ?? 0,
      answered: m['answered'] == true,
      direction: (m['direction'] ?? 'out').toString(),
    );
  }

  Map<String, dynamic> toMap() {
    return <String, dynamic>{
      'id': id,
      'number': number,
      'time': time,
      'duration': duration,
      'answered': answered,
      'direction': direction,
    };
  }
}

/// 一条变声预设。
///
/// 数值来自 Windows 端调音台「20 条预设」的素材定标（每个角色 5 个说话人、
/// 每人均匀抽取、合计 60 秒，自相关 + YIN + HPS 三路估计），存的是
/// **绝对目标基频**，不是相对半音：同样一条「少女 A」，男声和女声用起来
/// 需要的半音数完全不同。
class VoicePreset {
  final String id;
  final String name;
  final String gender; // male / female / none
  final double f0Hz; // 目标基频，0 表示不变声

  const VoicePreset(this.id, this.name, this.gender, this.f0Hz);

  bool get isOff => f0Hz <= 0;
}

const List<VoicePreset> kVoicePresets = <VoicePreset>[
  VoicePreset('off', '原声（关闭变声）', 'none', 0),
  // ---- 男声 10 条 ----
  VoicePreset('m_old_1', '老年男声 A', 'male', 113.6),
  VoicePreset('m_old_2', '老年男声 B', 'male', 104.4),
  VoicePreset('m_mid_1', '中年男声 A', 'male', 142.1),
  VoicePreset('m_mid_2', '中年男声 B', 'male', 130.5),
  VoicePreset('m_young_1', '青年男声 A', 'male', 156.3),
  VoicePreset('m_young_2', '青年男声 B', 'male', 143.5),
  VoicePreset('m_boy_1', '少年男声 A', 'male', 181.8),
  VoicePreset('m_boy_2', '少年男声 B', 'male', 167.0),
  VoicePreset('m_extra_1', '低沉磁性', 'male', 119.9),
  VoicePreset('m_extra_2', '硬朗播音', 'male', 144.4),
  // ---- 女声 10 条 ----
  VoicePreset('f_old_1', '老年女声 A', 'female', 175.5),
  VoicePreset('f_old_2', '老年女声 B', 'female', 161.2),
  VoicePreset('f_mid_1', '中年女声 A', 'female', 219.4),
  VoicePreset('f_mid_2', '中年女声 B', 'female', 201.5),
  VoicePreset('f_young_1', '青年女声 A', 'female', 241.3),
  VoicePreset('f_young_2', '青年女声 B', 'female', 221.6),
  VoicePreset('f_girl_1', '少女 A', 'female', 280.8),
  VoicePreset('f_girl_2', '少女 B', 'female', 257.9),
  VoicePreset('f_extra_1', '御姐', 'female', 201.9),
  VoicePreset('f_extra_2', '甜妹', 'female', 254.5),
];

/// 下拉里的展示顺序：除「原声」外的 20 个音色整表打乱。
/// 用固定种子，保证每次冷启动顺序一致（不会今天一个样、明天一个样）。
/// 只改展示顺序，presetId 仍是 id，变声参数完全不受影响。
final List<VoicePreset> kVoicePresetOrder = <VoicePreset>[
  kVoicePresets.first,
  ...(List<VoicePreset>.from(
    kVoicePresets.where((VoicePreset p) => !p.isOff),
  )..shuffle(math.Random(20261203))),
];

class Globals {
  // ======== Zego 配置 ========
  static const int zegoAppId = 491443522;
  static const String zegoAppSign =
      'f141828e865741eb46cccf86fb4667b5d808e4e02be0f214dcdcfbe622db4204';
  static const String zegoRoomId = '123456';

  // ======== 2.0 原生变声（自定义采集 + WSOLA） ========
  static bool useNativeVoice = false;
  static double nativeVoicePitch = 8.0; // 半音，+8 约等于男声变女声

  // ======== 变声预设（20 条，与 Win 端调音台同一套数值） ========
  /// 当前预设 id，'off' 表示不变声
  static String presetId = 'off';

  /// 我的基频（Hz）：预设存的是绝对目标音高，要按自己的嗓音换算成半音
  static double myBaseHz = 125.0;

  /// 预设微调（半音，±3）
  static double presetOffset = 0.0;

  /// 降噪：默认开，等级 0 轻 / 1 标准 / 2 强
  static bool denoiseOn = true;
  static int denoiseLevel = 1;

  static const String _kPresetId = 'voice_preset_id';
  static const String _kPresetOffset = 'voice_preset_offset';
  static const String _kMyBase = 'voice_my_base';
  static const String _kDenoiseOn = 'voice_denoise_on';
  static const String _kDenoiseLevel = 'voice_denoise_level';

  static VoicePreset get currentPreset {
    for (final VoicePreset p in kVoicePresets) {
      if (p.id == presetId) return p;
    }
    return kVoicePresets.first;
  }

  /// 目标音高 f0 在我的嗓音上对应几个半音（±12 是 WSOLA 的极限）
  static double semiFor(VoicePreset p) {
    if (p.f0Hz <= 0) return 0.0;
    final double raw =
        12.0 * (math.log(p.f0Hz / myBaseHz) / math.log(2.0)) + presetOffset;
    final double clamped = raw.clamp(-12.0, 12.0).toDouble();
    // WSOLA 只改音高不改音色：±3 半音以内过一遍 Opus/AAC 编码，人耳几乎分不出，
    // 表现就是「选了跟没选一样」。同方向偏移不足 4 半音时兜底到 4 半音，
    // 保证 20 条预设每条都能听出区别（方向不变，不会把男声变女声）。
    if (clamped.abs() < 4.0) {
      return clamped.isNegative ? -4.0 : 4.0;
    }
    return clamped;
  }

  /// 依据当前所选端侧音色 / 变声预设，重算是否走「自定义采集 + 端侧变声」链路。
  static void recomputeUseNativeVoice() {
    useNativeVoice = voiceModel.isNotEmpty || presetId != 'off';
  }

  static Future<void> savePreset(String id) async {
    presetId = id;
    nativeVoicePitch = semiFor(currentPreset);
    recomputeUseNativeVoice();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kPresetId, id);
  }

  static Future<void> saveMyBase(double hz) async {
    if (hz < 60) hz = 60;
    if (hz > 400) hz = 400;
    myBaseHz = hz;
    nativeVoicePitch = semiFor(currentPreset);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kMyBase, hz);
  }

  static Future<void> savePresetOffset(double semi) async {
    presetOffset = semi.clamp(-3.0, 3.0).toDouble();
    nativeVoicePitch = semiFor(currentPreset);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kPresetOffset, presetOffset);
  }

  static Future<void> saveDenoise(bool on, int level) async {
    denoiseOn = on;
    denoiseLevel = level;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kDenoiseOn, on);
    await prefs.setInt(_kDenoiseLevel, level);
  }

  // ======== 端侧音色（MeanVC2 120ms 流式） ========
  /// 当前音色 id，空字符串 = 不变声（原声）
  static String voiceModel = '';
  static const String _kVoiceModel = 'voice_model';
  /// 一次性迁移标记：老版本音色已全部下架，首次启动迁移到 MeanVC2 默认音色
  static const String _kMeanvc2Migrated = 'meanvc2_migrated_v1';
  static const String _kMeanvc2Gain = 'meanvc2_gain';

  /// MeanVC2 明星音色（id 以 mv_ 开头）。
  /// 模型文件：assets/meanvc2/{content_160ms,dit_120ms,vocoder}.onnx，
  /// 每个音色一个 256 维说话人向量 assets/meanvc2/spk_<短名>.f32。
  /// 也可放 Documents/rvc/meanvc2/ 整套覆盖（换模型/加音色不用重装）。
  static const List<List<String>> meanvc2VoiceModels = <List<String>>[
    <String>['mv_yuqian', '于谦'],
    <String>['mv_gdg', '郭德纲'],
    <String>['mv_linzhiling', '林志玲'],
    <String>['mv_zhangzhaozhong', '张召忠'],
    <String>['mv_zhaozhongxiang', '赵忠祥'],
    <String>['mv_zhaobenshan', '赵本山'],
    <String>['mv_zhaoliying', '赵丽颖'],
    <String>['mv_huge', '胡歌'],
    <String>['mv_guyue', '古月'],
    <String>['mv_yueyunpeng', '岳云鹏'],
    <String>['mv_wangyin', '王垠'],
    <String>['mv_chenzhen', '陈震'],
    <String>['mv_zhangyimou', '张艺谋'],
    <String>['mv_liangjingru', '梁静茹'],
    <String>['mv_wangxinling', '王心凌'],
    <String>['mv_haixia', '海霞'],
    <String>['mv_hejiong', '何炅'],
    <String>['mv_sabeining', '撒贝宁'],
    <String>['mv_zhoutao', '周涛'],
    <String>['mv_dongqing', '董卿'],
    <String>['mv_zhangjiayi', '张嘉译'],
    <String>['mv_liangchaowei', '梁朝伟'],
    <String>['mv_zhangmanyu', '张曼玉'],
    <String>['mv_liujialing', '刘嘉玲'],
  ];

  /// 自动轮换序列：24 个音色按声纹向量余弦距离贪心排序（不带性别加权），
  /// 让相邻两个音色向量距离最大化（最小相邻余弦距离 0.81，差异都明显）。
  /// 顺序固定不变，供 B 端每次接听自动推进。
  static const List<String> meanvc2AutoSequence = <String>[
    'mv_hejiong',         // 何炅
    'mv_zhangmanyu',      // 张曼玉
    'mv_linzhiling',      // 林志玲
    'mv_gdg',             // 郭德纲
    'mv_zhoutao',         // 周涛
    'mv_guyue',           // 古月
    'mv_zhaoliying',      // 赵丽颖
    'mv_wangyin',         // 王垠
    'mv_wangxinling',     // 王心凌
    'mv_yueyunpeng',      // 岳云鹏
    'mv_yuqian',          // 于谦
    'mv_huge',            // 胡歌
    'mv_zhaobenshan',     // 赵本山
    'mv_dongqing',        // 董卿
    'mv_zhangyimou',      // 张艺谋
    'mv_liangjingru',     // 梁静茹
    'mv_sabeining',       // 撒贝宁
    'mv_zhangjiayi',      // 张嘉译
    'mv_liangchaowei',    // 梁朝伟
    'mv_liujialing',      // 刘嘉玲
    'mv_chenzhen',        // 陈震
    'mv_zhangzhaozhong',  // 张召忠
    'mv_zhaozhongxiang',  // 赵忠祥
    'mv_haixia',          // 海霞
  ];

  /// 自动轮换开关：手动切回原声时关闭；切回序列音色时打开。
  static bool autoVoiceEnabled = true;
  /// 下一次接听应使用的序列位置（0~23，循环）。
  static int autoVoiceIndex = 0;
  static const String _kAutoVoiceEnabled = 'auto_voice_enabled';
  static const String _kAutoVoiceIndex = 'auto_voice_index';

  /// v40：通话免提（扬声器）状态。A/B 端共享，接听推流后按这个状态重设路由，
  /// 避免「呼叫中就点了免提，对方一接通又被 startPublish 强制打回听筒」。
  static bool speakerOn = false;

  /// v4.0.54：免提键的**实际**状态通知。点了免提之后会回读 AVAudioSession 真实路由，
  /// 只有硬件真的切过去了才让界面变白；否则把界面拉回真实状态（避免"显示免提、
  /// 实际听筒"，真机日志里出现过这种错位）。
  static final ValueNotifier<bool> speakerOnNotifier = ValueNotifier<bool>(false);

  /// 是否启用系统 VPIO（VoiceProcessingIO）。
  ///
  /// 关：Zego 自己的播放正常出声，但没有硬件回声消除；
  /// 开：有 AEC，但真机上 VPIO 会独占 I/O，Zego 播放虽然 Playing 却一声不响。
  /// 先关掉保证"能听见对方"，回声另行处理。
  static const bool vpioEnabled = false;

  /// 耳返：通话中把自己变声后的声音放给自己听（对方的声音仍然由 Zego 播）。
  /// 默认关闭——外放时会啸叫，要么戴耳机再开，要么就一直关着。
  static bool sidetoneEnabled = false;

  /// 耳返音量（0~1.5）
  static double sidetoneVolume = 0.6;
  /// MeanVC2 输出增益覆盖：0 = 模型默认（1.0）。
  /// 真机上调音量走这个，改完立刻生效，不用重编。
  static double meanvc2Gain = 0.0;

  /// 输出增益有效范围（UI Slider / 持久化 / 原生下发统一使用）。
  static const double meanvc2GainMin = 0.6;
  static const double meanvc2GainMax = 2.4;

  /// 持久化 Output Gain（0 = 模型默认 1.0；有效范围 0.6~2.4）。
  static Future<void> saveMeanvc2Gain(double gain) async {
    if (gain <= 0.0) {
      meanvc2Gain = 0.0;
    } else {
      meanvc2Gain = gain
          .clamp(meanvc2GainMin, meanvc2GainMax)
          .toDouble();
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kMeanvc2Gain, meanvc2Gain);
  }

  /// 这个音色是不是 MeanVC2 音色（原生按前缀选引擎）
  static bool isMeanvc2(String id) => id.startsWith('mv_');

  static String voiceLabel(String id) {
    for (final List<String> m in meanvc2VoiceModels) {
      if (m[0] == id) return m[1];
    }
    return '原声';
  }

  // ======== 隐藏入口口令 ========
  static const String secretCode = '999999999';

  // ======== 运行状态 ========
  static String currentRole = ''; // 'A' / 'B' / ''
  static String currentPort = '副号';

  static const List<String> ports = <String>['副号', '主号', '号码 3', '号码 4'];

  // ======== 存储键 ========
  static const String _kRole = 'device_role';
  static const String _kPort = 'device_port';
  static const String _kRecords = 'call_records';

  static Future<void> loadConfig() async {
    final prefs = await SharedPreferences.getInstance();
    currentRole = prefs.getString(_kRole) ?? '';
    currentPort = prefs.getString(_kPort) ?? '副号';
    if (!ports.contains(currentPort)) currentPort = '副号';
    voiceModel = prefs.getString(_kVoiceModel) ?? '';
    // 变声预设 / 我的基频 / 微调 / 降噪
    presetId = prefs.getString(_kPresetId) ?? 'off';
    // 一次性迁移到 MeanVC2：首次启动（或从旧版本升级）给默认明星音色。
    final bool meanvc2Migrated = prefs.getBool(_kMeanvc2Migrated) ?? false;
    if (!meanvc2Migrated && !isMeanvc2(voiceModel)) {
      voiceModel = meanvc2VoiceModels.first[0];
      presetId = 'off'; // MeanVC2 自带音色与音高，别再叠加 WSOLA 变调
      await prefs.setString(_kVoiceModel, voiceModel);
      await prefs.setString(_kPresetId, presetId);
      await prefs.setBool(_kMeanvc2Migrated, true);
    }
    // 本地存着的音色如果已不在表里（旧版音色 id / RVC 等），
    // 直接落回原声，避免「显示原声却还去装一个包里没有的模型」。
    final bool known = voiceModel.isEmpty ||
        meanvc2VoiceModels.any((List<String> m) => m[0] == voiceModel);
    if (!known) {
      voiceModel = '';
      await prefs.setString(_kVoiceModel, voiceModel);
    }
    // 自动轮换状态：开关 + 下一次接听位置
    autoVoiceEnabled = prefs.getBool(_kAutoVoiceEnabled) ?? true;
    final int storedIdx = prefs.getInt(_kAutoVoiceIndex) ?? 0;
    autoVoiceIndex =
        storedIdx >= 0 && storedIdx < meanvc2AutoSequence.length ? storedIdx : 0;
    final double? base = prefs.getDouble(_kMyBase);
    myBaseHz = (base != null && base >= 60 && base <= 400) ? base : 125.0;
    presetOffset =
        (prefs.getDouble(_kPresetOffset) ?? 0.0).clamp(-3.0, 3.0).toDouble();
    denoiseOn = prefs.getBool(_kDenoiseOn) ?? true;
    final int lv = prefs.getInt(_kDenoiseLevel) ?? 1;
    denoiseLevel = lv < 0 ? 0 : (lv > 2 ? 2 : lv);
    final double storedGain = prefs.getDouble(_kMeanvc2Gain) ?? 0.0;
    meanvc2Gain = storedGain <= 0.0
        ? 0.0
        : storedGain
            .clamp(meanvc2GainMin, meanvc2GainMax)
            .toDouble();
    nativeVoicePitch = semiFor(currentPreset);
    // 2.0：只要上次选过端侧音色或变声预设，冷启动也直接走
    // 「自定义采集 + 端侧变声」；否则会退化成 Zego 系统麦克风直采，听到的是原声。
    recomputeUseNativeVoice();
  }

  static Future<void> saveVoiceModel(String id) async {
    voiceModel = id;
    final prefs = await SharedPreferences.getInstance();
    if (id.isEmpty) {
      // 原声 = 系统麦克风直采：旧的 WSOLA 预设不能残留下来把 useNativeVoice
      // 重新点着，否则通话时又会走原生变声链路。
      presetId = 'off';
      await prefs.setString(_kPresetId, presetId);
    }
    recomputeUseNativeVoice();
    await prefs.setString(_kVoiceModel, id);
  }

  /// 接听时推进自动轮换：返回本次应使用的音色，并把序列位置前移（循环）。
  /// 同时写入 voiceModel，下一通接听直接预热这个音色。
  static Future<String> advanceAutoVoice() async {
    final String id =
        meanvc2AutoSequence[autoVoiceIndex % meanvc2AutoSequence.length];
    autoVoiceIndex = (autoVoiceIndex + 1) % meanvc2AutoSequence.length;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kAutoVoiceIndex, autoVoiceIndex);
    await saveVoiceModel(id);
    return id;
  }

  /// 手动切换音色后对齐轮换位置：
  /// - 选的是序列音色：把轮换锚点设到该音色，下一次接听直接顺延到它的下一个；
  /// - 选的是原声（或非法 id）：关闭自动轮换，后续接听保持原声。
  static Future<void> syncAutoVoiceFromManual(String id) async {
    final prefs = await SharedPreferences.getInstance();
    final int pos = meanvc2AutoSequence.indexOf(id);
    if (pos >= 0) {
      autoVoiceEnabled = true;
      autoVoiceIndex = (pos + 1) % meanvc2AutoSequence.length;
      await prefs.setBool(_kAutoVoiceEnabled, true);
      await prefs.setInt(_kAutoVoiceIndex, autoVoiceIndex);
    } else {
      autoVoiceEnabled = false;
      await prefs.setBool(_kAutoVoiceEnabled, false);
    }
  }

  /// 音色选择弹层里的「自动轮换」开关（不切音色，只开/关轮换）
  static Future<void> saveAutoVoiceEnabled(bool on) async {
    autoVoiceEnabled = on;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kAutoVoiceEnabled, on);
  }

  static Future<void> saveRole(String role) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kRole, role);
    currentRole = role;
  }

  static Future<void> savePort(String port) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kPort, port);
    currentPort = port;
  }

  // ======== 通话记录 ========
  static Future<String> addCallRecord(
    String number, {
    bool answered = false,
    String direction = 'out',
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final List<String> list = prefs.getStringList(_kRecords) ?? <String>[];
    final int now = DateTime.now().millisecondsSinceEpoch;
    final String id = now.toString();
    final CallRecord record = CallRecord(
      id: id,
      number: number,
      time: now,
      duration: 0,
      answered: answered,
      direction: direction,
    );
    list.insert(0, jsonEncode(record.toMap()));
    await prefs.setStringList(_kRecords, list);
    return id;
  }

  static Future<void> updateCallRecord(
    String id, {
    int? duration,
    bool? answered,
  }) async {
    if (id.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final List<String> list = prefs.getStringList(_kRecords) ?? <String>[];
    bool changed = false;
    for (int i = 0; i < list.length; i++) {
      final Map<String, dynamic>? map = _tryParse(list[i]);
      if (map == null) continue;
      if ((map['id'] ?? '').toString() != id) continue;
      if (duration != null) map['duration'] = duration;
      if (answered != null) map['answered'] = answered;
      list[i] = jsonEncode(map);
      changed = true;
      break;
    }
    if (changed) await prefs.setStringList(_kRecords, list);
  }

  /// 删除单条通话记录（最近通话左滑删除用）。
  static Future<void> deleteCallRecord(String id) async {
    if (id.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final List<String> list = prefs.getStringList(_kRecords) ?? <String>[];
    list.removeWhere((String raw) {
      final Map<String, dynamic>? map = _tryParse(raw);
      if (map == null) return false;
      return (map['id'] ?? '').toString() == id;
    });
    await prefs.setStringList(_kRecords, list);
  }

  /// 上一个呼出的号码（拨号页空号码点拨出键 = 重拨上一号码）。
  /// 记录列表按时间倒序存储，第一条 out 记录就是最近一次呼出。
  static Future<String> lastOutNumber() async {
    final List<CallRecord> list = await loadRecords();
    for (final CallRecord r in list) {
      if (r.direction == 'out' && r.number.isNotEmpty) {
        return r.number;
      }
    }
    return '';
  }

  static Future<List<CallRecord>> loadRecords() async {
    final prefs = await SharedPreferences.getInstance();
    final List<String> list = prefs.getStringList(_kRecords) ?? <String>[];
    final List<CallRecord> result = <CallRecord>[];
    for (final String raw in list) {
      Map<String, dynamic>? map = _tryParse(raw);
      if (map == null) {
        // 兼容最老的 "号码|时间戳|时长|未接" 格式
        final List<String> parts = raw.split('|');
        if (parts.length >= 4) {
          map = <String, dynamic>{
            'id': parts[1],
            'number': parts[0],
            'time': int.tryParse(parts[1]) ?? 0,
            'duration': int.tryParse(parts[2]) ?? 0,
            'answered': parts[3] != '1',
            'direction': 'out',
          };
        }
      }
      if (map == null) continue;
      result.add(CallRecord.fromMap(map));
    }
    return result;
  }

  static Future<void> clearRecords() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kRecords, <String>[]);
  }

  // ======== 通话记录号码伪装（呼出结束后 5 分钟内 +1） ========
  /// 呼出记录在通话结束后的 5 分钟内，界面展示号码 = 实际号码 +1；
  /// 5 分钟后自动恢复实际号码。仅呼出（out）记录生效，计时/日期逻辑不变。
  /// 存储层始终保存真实号码，只在展示层按结束时间临时 +1。
  static const int maskWindowMs = 5 * 60 * 1000;

  /// 展示层号码：按「通话结束时间」判断是否在 5 分钟伪装窗口内。
  static String displayNumber(CallRecord r) {
    if (r.direction != 'out') return r.number;
    final int endMs = r.time + r.duration * 1000;
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs < endMs || nowMs - endMs > maskWindowMs) return r.number;
    return plusOneNumber(r.number);
  }

  /// 纯数字号码 +1；非纯数字（含 +、- 等）原样返回，避免崩溃。
  static String plusOneNumber(String number) {
    final BigInt? n = BigInt.tryParse(number);
    if (n == null) return number;
    return (n + BigInt.one).toString();
  }

  static Map<String, dynamic>? _tryParse(String raw) {
    try {
      final dynamic decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return null;
    } catch (_) {
      return null;
    }
  }

  // ======== 格式化工具 ========
  static String formatDuration(int seconds) {
    final int m = seconds ~/ 60;
    final int s = seconds % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  static String formatRecordTime(int millis) {
    final DateTime dt = DateTime.fromMillisecondsSinceEpoch(millis);
    final DateTime now = DateTime.now();
    final DateTime today = DateTime(now.year, now.month, now.day);
    final DateTime day = DateTime(dt.year, dt.month, dt.day);
    final int diff = today.difference(day).inDays;
    String two(int v) => v.toString().padLeft(2, '0');
    if (diff <= 0) return '${two(dt.hour)}:${two(dt.minute)}';
    if (diff == 1) return '昨天';
    if (diff < 7) {
      const List<String> week = <String>[
        '星期一',
        '星期二',
        '星期三',
        '星期四',
        '星期五',
        '星期六',
        '星期日',
      ];
      return week[dt.weekday - 1];
    }
    // 原生超过一周显示 2026/11/7（不补零、带年份）
    return '${dt.year}/${dt.month}/${dt.day}';
  }
}
