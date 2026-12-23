# web1.0 · 自建实时语音通话（取代 Zego）

以 **4.0 版本为基础**做的下一代通话验证分支：把传输层从 Zego 换成自建 WebRTC + 服务器，
变声仍然沿用 4.0 的 `rb_voice` + MeanVC2。

> **边界：本目录只做增量，4.0 的 `lib/`、`ios/`、`plugins/` 一行未改。**
> 验证期内两条链路并存，随时可以退回 Zego。

---

## 一、本机已实测通过的部分

在这台云主机（Ubuntu 22.04 / 2 核 / 3.9G / Node 22）上跑通并验证：

| 验证项 | 结果 |
|---|---|
| mediasoup 3.34.1 安装与 worker 启动 | ✅（预编译二进制，内存 12.4MB） |
| Router + Opus 48k/2ch | ✅ |
| WebRtcTransport / 端口分配 / 实际监听 | ✅ UDP 40000-40200 |
| SFU 全链路（上行注册 → 下行订阅） | ✅ `signal-test.js` |
| P2P 信令时序（入房 → 主叫判定 → offer/answer → ICE → 挂断 → 掉线） | ✅ `p2p-test.js` |
| PCM 分帧算法（1024 帧 → 480 帧、溢出、追帧、归一化） | ✅ 24/24 `tools/pcm_framing_check.js` |
| 公网入向 | ❌ 本机是 NAT 池出口，只能本地联调 |

**未验证（需要 macOS + 真机）**：iOS 原生编译、真实媒体通路、端到端延迟。
这两项的环境门槛见 `docs/03-integration.md` 第五节。

---

## 二、目录

```
web1.0/
├── server/                      Node 服务端（P2P 信令中继 + Mediasoup SFU）
│   ├── server.js
│   ├── p2p-test.js              P2P 信令时序测试（已通过）
│   ├── signal-test.js           SFU 全链路测试（已通过）
│   ├── smoke-test.js            控制面冒烟（已通过）
│   └── public/
│       ├── index.html           P2P 双开调试台
│       └── sfu-debug.html       Mediasoup 调试台
├── ios/RbSfu/                   iOS 原生层（Objective-C，与 rb_voice 同风格）
│   ├── RbAudioDevice.h/.m       自定义 ADM：接管 WebRTC 音频 IO
│   ├── RbPcmRingBuffer.h/.m     不定长 PCM → 10ms 定长块
│   ├── RbSfuPeer.h/.m           PeerConnection + offer/answer/ICE
│   ├── RbSfuSignaling.h/.m      WebSocket 信令客户端
│   └── RbSfuPlugin.h/.m         Flutter 桥（MethodChannel `rb_sfu`）
├── ios/Podfile.snippet          WebRTC-SDK 依赖
├── lib/sfu_service.dart         对标 ZegoService 的 Dart 门面
├── tools/pcm_framing_check.js   分帧算法校验（24/24 通过）
└── docs/
    ├── 01-architecture.md       数据流、为什么换掉 WebRTC 自带 ADM、延迟构成
    ├── 02-signaling-protocol.md 信令协议全文
    └── 03-integration.md        接进 4.0 工程 + Xcode 编译校验清单
```

---

## 三、跑起来

### 1. 服务端

```bash
cd web1.0/server
npm install

# 控制面
node smoke-test.js

# 起服务
PUBLIC_IP=127.0.0.1 PORT=3443 npm start

# 另开终端：信令时序
node p2p-test.js
node signal-test.js

# 健康检查
curl http://127.0.0.1:3443/health
```

浏览器双开 `http://127.0.0.1:3443/`，填同一个房间号，能互相听到即通路正常。

### 2. 分帧算法

```bash
cd web1.0 && node tools/pcm_framing_check.js
```

### 3. 部署到真实服务器

必须有**弹性公网 IP**，安全组放行 TCP 3443 + UDP 40000-40200：

```bash
PUBLIC_IP=<EIP> PORT=3443 npm start
```

本机环境做不到这一步的原因（NAT 池实测数据）见 `docs/01-architecture.md`。

---

## 四、音频链路

```
rb_voice（采集 + MeanVC2 变声，inline:false）
   ↓ onPcm  48k 单声道 16bit
SfuService._onPcm → MethodChannel 'pushPcm'
   ↓
RbAudioDevice 环形缓冲 → 每 10ms 取 480 帧 → deliverRecordedData
   ↓
WebRTC 编码 → 服务器 → 对端

对端 → getPlayoutData（480 帧）→ AVAudioSourceNode → 扬声器
```

关键点：WebRTC 的自带 ADM 被整个替换（`RTCPeerConnectionFactory initWithEncoderFactory:decoderFactory:audioDevice:`），
所以整机仍然只有 rb_voice 一套采集引擎，不会出现 4.0 早期「两套引擎抢音频会话 → 对方没声音」的问题。

---

## 五、架构选择说明

| 场景 | 路径 | 状态 |
|---|---|---|
| 1:1 通话 | P2P 直连 + 自建信令中继 | 本期主路径，已跑通信令 |
| 3 人以上 | Mediasoup SFU | 服务端已验证，iOS 侧待接（需合成 answer SDP，约 3~5 天） |

1:1 走 P2P 的原因：libwebrtc 自己完成 SDP 协商，iOS 侧不用手写
mediasoup-client 的 JSON↔SDP 转换（那是整个接入里最容易错、最难调的一块）；
延迟也更低（少一跳服务器）。

移动网络对称 NAT 打不通时需要 TURN，`SfuService.iceServers` 已留出口子。

---

## 六、下一步

1. 在 macOS 虚拟机上做 `docs/03-integration.md` 第五节的 8 项编译校验
2. 换有公网 IP 的服务器，先浏览器双开验证网络通路
3. iOS 先跑原声，再开变声，最后测蓝牙 / 前后台 / 网络切换
4. v1.1：在 `plugins/rb_voice` 加原生 PCM 回调，省掉 Dart 往返（需开分支改 4.0）
