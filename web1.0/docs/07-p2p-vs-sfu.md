# P2P 直连 vs SFU 转发（1:1 通话延迟并排实测）

目的：验证「1:1 通话该走 P2P 还是 SFU」。同机、同打点法、同一条 1Gbps 回环，唯一变量是媒体路径。

## 拓扑

```
P2P：  A ──(offer/answer/ICE 走信令)──► B        媒体两端直连
SFU：  A ──► mediasoup(3443/40000-40200) ──► B     媒体经服务器转发
```

两种页面用的是同一套打点与检测（`1000Hz` / `1400Hz` 各 40ms，每 1.2s 一次，AudioWorklet 在播放侧做 Goertzel + 频率能量占比判据），所以数字可直接对齐。

## 实测（三轮交替，每轮 20s，各端 18 个样本）

| 轮次 | P2P A→B | P2P B→A | P2P NetEq | SFU A→B | SFU B→A | SFU NetEq |
|---|---|---|---|---|---|---|
| 1 | 71.3 | 61.0 | 34.7 / 28.5 | 94.7 | 102.0 | 55.7 / 63.6 |
| 2 | 57.0 | 59.7 | 27.5 / 24.8 | 89.3 | 97.0 | 55.3 / 58.6 |
| 3 | 68.7 | 62.7 | 33.3 / 27.0 | 107.7 | 93.0 | 64.7 / 53.1 |
| **中位** | **68.7** | **61.0** | **33 / 27** | **94.7** | **97.0** | **56 / 59** |

**SFU 比 P2P 慢约 30ms**（68.7/61 → 94.7/97）。

## 关键发现：慢的不是「多一跳」，是抖动缓冲翻倍

- 回环 RTT 实测 0~31ms，传输本身几乎不花时间；
- 但接收侧 NetEq 从 **24~35ms 涨到 53~65ms**，几乎吃掉了全部 30ms 的差值。

原因是 SFU 把一次直连拆成两段独立的 RTP 会话，其中一段还要多排一次服务器队列，网络抖动被放大；WebRTC 的自适应抖动缓冲检测到抖动变大，自动把目标缓冲拉长。**这笔 25~30ms 是自适应的代价，不是带宽或距离的代价，所以它在地理距离再近也不会消失。**

## 结论

1. **1:1 通话走 P2P**：省 30ms，省服务器媒体转发和带宽，也省掉服务器侧的排队抖动。
2. **SFU 只在三种情况启用**：>2 人、需要服务端混音/录制、P2P 打不通且没有可用 TURN。此时才接受这 30ms。
3. 之前那条 `57.7 / 60.0ms` 的「4.0 链路参照值」本来就是 P2P 数（`latency.html` 一直是 offer/answer 直连），不是 SFU；拿它跟云端/端侧方案对比是成立的。

## 产物与怎么跑

- `server/public/latency-sfu.html`：SFU 版测量页（mediasoup-client 走 produce/consume）
- `server/public/mediasoup-client.js`：浏览器 bundle（206KB），来源 `server/client-src/sfu-entry.js`
  ```bash
  cd web1.0/server && npx esbuild client-src/sfu-entry.js --bundle --format=iife --minify --outfile=public/mediasoup-client.js
  ```
- `server/server.js`：新增「新人进房补发已有音源」，否则后加入的一方收不到先到者的流（P2P 页忽略该消息）
- `tools/latency-compare.js`：`node latency-compare.js p2p` / `node latency-compare.js sfu`
