# 03 · 接进 4.0 工程（不改动 4.0 代码）

## 一、边界

web1.0 在仓库里是**独立目录**，4.0 的 `lib/`、`ios/`、`plugins/` 一行都不动。
验证阶段两者共存：4.0 走 Zego，web1.0 走自建 SFU，互不干扰。

## 二、把 iOS 源码加进工程（Xcode 操作，不是改代码）

1. Xcode 打开 `ios/Runner.xcworkspace`
2. 右键 `Runner` 分组 → `Add Files to "Runner"...`
3. 选 `web1.0/ios/RbSfu` 整个目录，勾选：
   - ✅ Create groups
   - ✅ Add to targets: `Runner`
4. 在 `AppDelegate.swift` 的 `didFinishLaunchingWithOptions` 里注册插件
   （**这是唯一需要动 4.0 文件的地方，一行**，也可以先放在 web1.0 自己的初始化入口里）：

```swift
RbSfuPlugin.register(with: registrar(forPlugin: "RbSfuPlugin")!)
```

如果不想碰 `AppDelegate.swift`，可以等 `GeneratedPluginRegistrant` 重新生成
（把 `web1.0/ios/RbSfu` 做成独立 pod 并在 Podfile 里 `pod 'RbSfu', :path => ...`，
Flutter 会自动注册）。

5. `ios/Podfile` 合并 `web1.0/ios/Podfile.snippet` 里的那行 `pod 'WebRTC-SDK'`
6. `cd ios && pod install --repo-update`

## 三、Dart 侧

`web1.0/lib/sfu_service.dart` 目前放在 `web1.0/lib/` 下，import 用的是
`package:ios_voice_controller/globals.dart`。要用的时候两种方式：

**方式 A（推荐，零改动共存）**
把文件拷到 `lib/sfu_service.dart`，界面里：
```dart
// final ZegoService _zego = ZegoService();
final SfuService _zego = SfuService();   // 其余代码不用改
```
`SfuService` 的公开方法和 `ZegoService` 逐一对齐：
`init / loginRoom / startPublish / stopPublish / send / sendCommand /
logoutRoom / setSpeaker / setVoiceModel / setNativeVoicePitch /
setNativeVoiceGain / isPublishing / isNativeCaptureOn /
voiceFallbackReason / voiceModelLoadFailed / onCommandReceived / onSignalReceived`

**方式 B（灰度）**
加一个开关，`_zego` 声明成共同接口类型，按开关实例化 Zego 或 SFU。

## 四、配置项

`sfu_service.dart` 顶部三个静态字段：

```dart
static String signalUrl = 'ws://127.0.0.1:3443';   // 换成服务器公网地址
static String roomId   = 'rb-room-1';              // 1:1 固定房间
static List<String> iceServers = const ['stun:stun.l.google.com:19302'];
```

4.0 的 `Globals.zegoRoomId` 是 `'123456'`，web1.0 用独立房间号，避免两条链路串台。

## 五、编译校验清单（上 macOS 虚拟机先过一遍）

这台云主机没有 Xcode，以下是在 Xcode 里必须确认的点。按顺序做，出错就对号：

| # | 检查点 | 期望 |
|---|---|---|
| 1 | `pod install` 后能 `import <WebRTC/WebRTC.h>` | 没有 module not found |
| 2 | `RbAudioDevice` 是否满足 `RTCAudioDevice` | 编译无 "does not conform to protocol" |
| 3 | `initializeWithDelegate:` 是否被识别 | 若报未实现，检查是否是 WebRTC-SDK 版本过旧（需 ≥ 100.x） |
| 4 | `AVAudioSourceNode` render 回调签名 | `AudioUnitRenderActionFlags*, const AudioTimeStamp*, AVAudioFrameCount, AudioBufferList*` |
| 5 | `addTransceiverWithTrack:init:` | 4 个参数顺序正确 |
| 6 | 运行后日志出现 `[RbSfu] audioDevice 初始化完成` | 自定义 ADM 已接管 |
| 7 | 通话后 `stats` 里 `pushedSamples` 持续增长 | 上行 PCM 在流动 |
| 8 | `playoutCalls` 持续增长 | 下行在拉流 |

任何一条不过，把 Xcode 的红色报错原文发我，按报错改。

## 六、联调顺序（建议）

1. 先只跑服务端 + 两个浏览器页（`http://<IP>:3443/`），确认网络通路和延迟
2. 再上 iOS：先不要变声（`voice: ''` 原声），确认能听到对方
3. 打开变声（选一个 MeanVC2 音色），确认上行在变、对端听到的是变声后
4. 最后测蓝牙耳机、切前后台、网络切换（WiFi↔4G）时的 `restartIce`

## 七、后续要动 4.0 的唯一一处（v1.1，独立分支）

`plugins/rb_voice` 里加一个原生 PCM 回调，省掉 Dart 往返的 3~8ms。
这是收益明确但需要改 4.0 代码的改动，**必须先开分支**，不要在主线上做。
