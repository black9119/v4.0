# 02 · 信令协议

服务端：`web1.0/server/server.js`，WebSocket 与 HTTP 同端口（默认 3443）。
所有消息都是单行 JSON，字段 `action` 必填。

## 一、P2P 信令（1:1 通话，当前默认路径）

服务器只做中继，不解析 SDP 内容。

### 客户端 → 服务端

| action | 字段 | 说明 |
|---|---|---|
| `join` | `room`, `uid` | 加入房间。后加入者会收到 `should-offer` |
| `offer` | `sdp` | 主叫的 SDP offer 原文 |
| `answer` | `sdp` | 被叫的 SDP answer 原文 |
| `candidate` | `candidate{candidate,sdpMid,sdpMLineIndex}` | ICE 候选，逐个发 |
| `signal` | `data{}` | 业务自定义（挂断原因、静音同步），原样透传 |
| `bye` | — | 主动离开，通知对端并从房间移除 |

### 服务端 → 客户端

| action | 字段 | 触发时机 |
|---|---|---|
| `joined` | `peerId`, `uid`, `room`, `peers[]` | 入房成功，返回房内已有成员 |
| `should-offer` | — | 房内已有人，本端作为主叫发起 offer |
| `peer-joined` | `peerId` | 有新成员进房 |
| `offer` / `answer` | `sdp`, `from` | 对端 SDP 转发 |
| `candidate` | `candidate`, `from` | 对端候选转发 |
| `signal` | `data`, `from` | 业务信号转发 |
| `bye` | `from` | 对端主动挂断 |
| `peer-left` | `peerId` | 对端连接断开（未发 bye 的掉线） |
| `error` | `message` | 参数缺失或未知 action |

### 主叫判定约定

**后加入者主叫**。理由：先到的一方已经在等，后到的发起可以省掉「谁先说话」的竞态，
两端都不会同时发 offer（同时发 offer 会撞成 glare，需要回滚逻辑）。

### 一次完整握手

```
A: join{room, uid}          →  ← joined{peers: []}
B: join{room, uid}          →  ← joined{peers:[A]}
                            →  ← should-offer            (B 主叫)
A:                          ←  peer-joined
B: offer{sdp}               →  A ← offer{sdp, from:B}
A: answer{sdp}              →  B ← answer{sdp, from:A}
B: candidate{...}           →  A ← candidate{...}
A: candidate{...}           →  B ← candidate{...}
（ICE 连通，DTLS 握手，音频开始）
B: bye                      →  A ← bye
```

## 二、SFU 信令（多人，二期）

沿用 mediasoup 标准 JSON，实现在 `server.js` 的 `getRouterRtpCapabilities` 及之后：

`getRouterRtpCapabilities` → `createProducerTransport` → `connectProducerTransport` →
`produce` → `createConsumerTransport` → `connectConsumerTransport` → `consume`

已用 `signal-test.js` 验证：双端入房、上行注册音频源、下行订阅全链路通。

## 三、iOS 侧映射

`RbSfuPlugin.m` 把上面这些转成 Flutter 事件：

| 服务端 action | Flutter 事件 |
|---|---|
| `joined` | `joined{peers}` |
| `should-offer` | 内部直接触发 `makeOffer`，不外抛 |
| `offer` / `answer` / `candidate` | 内部交给 `RbSfuPeer`，不外抛 |
| `peer-joined` | `peer-joined{peerId}` |
| `bye` / `peer-left` | `peer-left{peerId}` |
| `signal` | `signal{data, from}` |
| `error` | 只打日志 |
| — | `open` / `state{state}` / `closed{code}` 本地事件 |

`SfuService` 再把 `peer-left` 映射成 `onCommandReceived('peer_left')`，
`signal` 映射成 `onSignalReceived(data)`，与 4.0 的 Zego 回调语义一致。

## 四、调试

```bash
# 服务端健康状态（含房间列表、在线数、RTP 能力）
curl http://127.0.0.1:3443/health

# 浏览器双开验证（同一房间号即可通话）
open http://<服务器IP>:3443/
```
