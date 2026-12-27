import 'dart:io';

import 'package:flutter/material.dart';

import 'app_fonts.dart';
import 'b_call_screen.dart';
import 'dialer_screen.dart';
import 'globals.dart';
import 'package:rb_voice/rb_voice.dart';

/// v4.0.46：这个标记必须和 pubspec.yaml 的 version 同步改。
/// 之前从 4.0.42 起一直写死 v442+91，导致 4.0.43/44/45 通关日志都显示 v442+91，
/// 排查时误判成"手机上装的是 4.0.42"。
const String kBuildTag = 'v461+110'; // v4.0.61：运营商来电/第三方通话检测（CXCallObserver + 会话中断）→ 主动收尾并告知对端

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Globals.loadConfig();
  // 构建标记：每次拉日志第一眼就能确认对方手机上装的是哪一版
  RbVoice.instance.logf('===== App 启动 构建=$kBuildTag =====');
  RbVoice.instance.logf('系统 ${Platform.operatingSystem} ${Platform.operatingSystemVersion}');
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '电话',
      debugShowCheckedModeBanner: false,
      // 自适应深浅色：iOS 12 无深色模式恒走 light（白色），
      // iOS 18 跟随系统在 light/darkTheme 间自动切换。
      theme: ThemeData(
        brightness: Brightness.light,
        scaffoldBackgroundColor: Colors.white,
        // 100% SF 字形：useSF=true 时用打包的 SF Pro Text，中文回退苹方
        fontFamily: AppFonts.family,
        fontFamilyFallback: AppFonts.fallback,
        // 关掉 Material 水波纹，避免破坏 iOS 观感
        splashFactory: NoSplash.splashFactory,
        splashColor: Colors.transparent,
        highlightColor: Colors.transparent,
        colorScheme: const ColorScheme.light(primary: Color(0xFF007AFF)),
        snackBarTheme: const SnackBarThemeData(
          backgroundColor: Color(0xFF2C2C2E),
          contentTextStyle: TextStyle(color: Colors.white, fontSize: 14),
        ),
      ),
      darkTheme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.black,
        fontFamily: AppFonts.family,
        fontFamilyFallback: AppFonts.fallback,
        splashFactory: NoSplash.splashFactory,
        splashColor: Colors.transparent,
        highlightColor: Colors.transparent,
        colorScheme: const ColorScheme.dark(primary: Color(0xFF0A84FF)),
        snackBarTheme: const SnackBarThemeData(
          backgroundColor: Color(0xFF2C2C2E),
          contentTextStyle: TextStyle(color: Colors.white, fontSize: 14),
        ),
      ),
      home: Globals.currentRole == 'B'
          ? const BCallScreen()
          : const DialerScreen(),
    );
  }
}
