import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'globals.dart';

/// 一条 Zego 线路：AppID + AppSign 必须成对出现，只换其中一个必被拒。
class ZegoEndpoint {
  final String name;
  final int appId;
  final String appSign;

  const ZegoEndpoint(this.name, this.appId, this.appSign);

  bool get isValid => appId > 0 && appSign.isNotEmpty;

  /// 界面只显示名字和 AppID，不显示完整 AppSign（避免截图泄露）
  String get displayName => '$name · ${appId.toString().substring(appId.toString().length > 4 ? appId.toString().length - 4 : 0)}';

  Map<String, dynamic> toMap() => <String, dynamic>{
        'n': name,
        'a': appId,
        's': appSign,
      };

  static ZegoEndpoint? fromMap(dynamic m) {
    if (m is! Map) return null;
    final int id = int.tryParse((m['a'] ?? 0).toString()) ?? 0;
    final String sign = (m['s'] ?? '').toString();
    final String name = (m['n'] ?? '').toString();
    if (id <= 0) return null;
    return ZegoEndpoint(name.isEmpty ? '线路 $id' : name, id, sign);
  }
}

/// 线路池：本地持久化（SharedPreferences），不依赖服务端。
///
/// 三个位置各自的作用：
///  - [current]   本次选中的线路，起点是内置线路（4.0/5.0 一直在用的那条）
///  - [lastGood]  上一次「双端握手成功」的线路，切换失败时回滚到这里
///  - [pending]   切换中但还没握手的线路。App 在切换途中被杀、或对端没跟上，
///                启动时看到 pending 就回滚，避免两端永久不在同一房间
class ZegoEndpointStore {
  static const String _kList = 'zego_endpoints';
  static const String _kIndex = 'zego_endpoint_index';
  static const String _kLastGood = 'zego_endpoint_last_good';
  static const String _kPending = 'zego_endpoint_pending';
  static const String _kPendingNonce = 'zego_endpoint_pending_nonce';
  static const String _kPendingAt = 'zego_endpoint_pending_at';

  static final ZegoEndpoint builtin = ZegoEndpoint(
    '内置线路',
    Globals.zegoAppId,
    Globals.zegoAppSign,
  );

  static List<ZegoEndpoint> endpoints = <ZegoEndpoint>[builtin];
  static int current = 0;
  static int lastGood = 0;

  /// 进行中的切换：index + nonce。非 null 表示「已请求切换、尚未确认握手」
  static int? pending;
  static String pendingNonce = '';
  static int pendingAt = 0;

  static bool _loaded = false;

  /// 测试用：把静态状态清空，模拟冷启动
  @visibleForTesting
  static void debugReset() {
    endpoints = <ZegoEndpoint>[builtin];
    current = 0;
    lastGood = 0;
    pending = null;
    pendingNonce = '';
    pendingAt = 0;
    _loaded = false;
  }

  static ZegoEndpoint get active =>
      (current >= 0 && current < endpoints.length) ? endpoints[current] : builtin;

  static ZegoEndpoint get lastGoodEndpoint => (lastGood >= 0 && lastGood < endpoints.length)
      ? endpoints[lastGood]
      : builtin;

  static Future<void> ensureLoaded() async {
    if (_loaded) return;
    await load();
  }

  static Future<void> load() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String? raw = prefs.getString(_kList);
    final List<ZegoEndpoint> list = <ZegoEndpoint>[];
    if (raw != null && raw.isNotEmpty) {
      try {
        final dynamic decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final dynamic item in decoded) {
            final ZegoEndpoint? ep = ZegoEndpoint.fromMap(item);
            if (ep != null) list.add(ep);
          }
        }
      } catch (_) {}
    }
    // 内置线路永远排在第一位，保证 4.0/5.0 老配置在任何情况下都能用
    final bool hasBuiltin = list.any((ZegoEndpoint e) =>
        e.appId == builtin.appId && e.appSign == builtin.appSign);
    if (!hasBuiltin) list.insert(0, builtin);

    endpoints = list;
    final int idx = prefs.getInt(_kIndex) ?? 0;
    current = (idx >= 0 && idx < endpoints.length) ? idx : 0;
    final int lg = prefs.getInt(_kLastGood) ?? current;
    lastGood = (lg >= 0 && lg < endpoints.length) ? lg : 0;

    // 上次切换没握手成功就退出了：回滚到上一条可用线路
    pending = prefs.getInt(_kPending);
    pendingNonce = prefs.getString(_kPendingNonce) ?? '';
    pendingAt = prefs.getInt(_kPendingAt) ?? 0;
    if (pending != null && pending != lastGood) {
      current = lastGood;
      pending = null;
      pendingNonce = '';
      await _persistCurrent(prefs);
    }
    _loaded = true;
  }

  static Future<void> _persistCurrent(SharedPreferences prefs) async {
    await prefs.setInt(_kIndex, current);
    await prefs.setInt(_kLastGood, lastGood);
    await prefs.setString(_kList, jsonEncode(
      endpoints.map((ZegoEndpoint e) => e.toMap()).toList(),
    ));
  }

  static Future<void> save() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await _persistCurrent(prefs);
  }

  /// 新增或更新一条线路。AppID 已存在则原地更新（含 AppSign），返回下标。
  static Future<int> upsert(String name, int appId, String appSign) async {
    await ensureLoaded();
    final int exist = endpoints.indexWhere((ZegoEndpoint e) => e.appId == appId);
    if (exist >= 0) {
      endpoints[exist] = ZegoEndpoint(
          name.isEmpty ? endpoints[exist].name : name, appId, appSign);
      await save();
      return exist;
    }
    endpoints.add(ZegoEndpoint(name.isEmpty ? '线路 $appId' : name, appId, appSign));
    await save();
    return endpoints.length - 1;
  }

  static Future<void> removeAt(int index) async {
    await ensureLoaded();
    if (index <= 0 || index >= endpoints.length) return; // 内置线路不可删
    endpoints.removeAt(index);
    if (current >= endpoints.length) current = 0;
    if (lastGood >= endpoints.length) lastGood = 0;
    await save();
  }

  static Future<void> select(int index) async {
    await ensureLoaded();
    if (index < 0 || index >= endpoints.length) return;
    current = index;
    await save();
  }

  static Future<void> markGood(int index) async {
    await ensureLoaded();
    lastGood = index;
    current = index;
    await save();
    // 必须同时把 pending 从 prefs 里删掉，否则下次冷启动会以为「上次切换没成功」而误回滚
    await clearPending();
  }

  static Future<void> beginPending(int index, String nonce) async {
    await ensureLoaded();
    pending = index;
    pendingNonce = nonce;
    pendingAt = DateTime.now().millisecondsSinceEpoch;
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kPending, index);
    await prefs.setString(_kPendingNonce, nonce);
    await prefs.setInt(_kPendingAt, pendingAt);
  }

  static Future<void> clearPending() async {
    pending = null;
    pendingNonce = '';
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kPending);
    await prefs.remove(_kPendingNonce);
    await prefs.remove(_kPendingAt);
  }
}
