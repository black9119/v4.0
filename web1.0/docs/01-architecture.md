# 01 · 架构与数据流

## 一、和 4.0 的根本区别

4.0 用 Zego 做传输，变声是「挂」在 Zego 的采集回调里的（`inline: true`）：

```
麦克风 → Zego 自带 ADM 采集 → 回调里跑 WSOLA / MeanVC2 → 继续走 Zego 编码发送
```

好处是整机只有一套音频 IO；代价是音频链路被锁死在 Zego 的 SDK 内部，
拿不到原始帧，也没法换传输层。

web1.0 换成自建 SFU 后，WebRTC 没有这种「可插入的用户采集回调」，
所以必须换个位置插变声 —— 把 WebRTC 自带的 ADM 整个换掉：

```
麦克风 → rb_voice 自己的 AVAudioEngine（VPIO）→ MeanVC2 → PCM 交出来
                                                        ↓
                                       RbAudioDevice（自定义 ADM）
                                                        ↓
                                   WebRTC 编码 → 自建服务器 → 对端
```

`inline: false` 时 rb_voice 走的就是「自建引擎 + 把处理后的 PCM 交出来」这条路，
4.0 早期版本（v16/v19 之前）用过，当时的问题是它和 Zego 抢音频会话导致对方没声音。
web1.0 里这个矛盾不存在，因为 **WebRTC 不再持有自己的音频会话**。

## 二、模块职责

| 模块 | 位置 | 职责 |
|---|---|---|
| rb_voice | `plugins/rb_voice`（4.0 原有，不改动） | 采集、降噪、WSOLA / MeanVC2 变声、耳返 |
| RbAudioDevice | `web1.0/ios/RbSfu/RbAudioDevice.m` | 实现 `RTCAudioDevice`，上行喂 PCM、下行放音 |
| RbPcmRingBuffer | `web1.0/ios/RbSfu/RbPcmRingBuffer.m` | 不定长 PCM → 固定 480 帧（10ms），削峰填谷 |
| RbSfuPeer | `web1.0/ios/RbSfu/RbSfuPeer.m` | RTCPeerConnection，offer/answer/ICE |
| RbSfuSignaling | `web1.0/ios/RbSfu/RbSfuSignaling.m` | WebSocket 信令 |
| RbSfuPlugin | `web1.0/ios/RbSfu/RbSfuPlugin.m` | Flutter MethodChannel `rb_sfu` |
| SfuService | `web1.0/lib/sfu_service.dart` | 对标 `ZegoService` 的 Dart 门面 |
| server | `web1.0/server/server.js` | P2P 信令中继 + Mediasoup SFU（二期） |

## 三、为什么 WebRTC 要换掉自带 ADM

`RTCAudioDevice` 是 libwebrtc 留给接入方替换平台音频 IO 的协议，头文件里有两条关键回调：

- `deliverRecordedData`：我们把「录到的」PCM 塞给 WebRTC 编码
- `getPlayoutData`：WebRTC 把「要播的」远端 PCM 交给我们播放

正好对上变声的注入点和下发点。它由 `RTCPeerConnectionFactory` 的
`initWithEncoderFactory:decoderFactory:audioDevice:` 注入，一旦注入，
WebRTC 就不再调用系统麦克风和扬声器。

## 四、延迟构成

| 环节 | 耗时 | 说明 |
|---|---|---|
| rb_voice 采集缓冲 | 10~21ms | 取决于它自己的 buffer size |
| MeanVC2 流式推理 | 20~40ms | A17 Pro，120ms 预设算法 |
| PCM 跨 Dart 往返 | 3~8ms | MethodChannel 两次跳转，见下方「已知代价」 |
| 环形缓冲 + 10ms 分帧 | 0~10ms | 正常稳定在 1 块 |
| 编码 + 网络 + 解码 | 30~50ms | 同城 P2P |
| **合计** | **65~130ms** | 实测待真机确认 |

## 五、已知代价与二期优化

**PCM 跨 Dart 往返**：rb_voice 把 PCM 通过 MethodChannel 交给 Dart，
SfuService 再 pushPcm 送回原生。两次跨线程搬运，约 3~8ms。

彻底消掉它只有一条路：在 rb_voice 里加一个原生回调（C 函数指针），
让 PCM 直接在原生层进环形缓冲。这需要改 `plugins/rb_voice` ——
属于 4.0 的代码，**本期不动**，留作 v1.1 的独立分支改动。

**远端变声（B 端也要变）**：`RbAudioDevice.onPlayoutPcm` 已经预留了
下行 PCM 旁路，接一遍 MeanVC2 即可，但会再增加 20~40ms，需要单独评估。

**多人通话**：`server/server.js` 里的 Mediasoup 部分（worker/router/transport/produce/consume）
已经跑通，切换条件是把 iOS 侧从「标准 SDP 直连」换成 mediasoup-client 的
JSON 协商（需要自己合成 answer SDP，工作量约 3~5 天）。1:1 场景没必要付这个成本。
