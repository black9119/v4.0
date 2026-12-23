'use strict';
/**
 * 极简 Mediasoup 纯音频 SFU 服务端
 * 场景：一对一 / 多人语音，端侧自己做变声后再 produce，服务端只做转发
 *
 * 启动：PUBLIC_IP=<你的公网IP> npm start
 * 若 PUBLIC_IP 不填，会尝试 STUN 探测（NAT 环境下探测到的地址通常不可用）
 */

const http = require('http');
const fs = require('fs');
const path = require('path');
const dgram = require('dgram');
const crypto = require('crypto');
const mediasoup = require('mediasoup');
const { WebSocketServer } = require('ws');

// ---------------- 配置 ----------------
const CONFIG = {
  listenIp: '0.0.0.0',
  announcedIp: process.env.PUBLIC_IP || null,
  rtcMinPort: Number(process.env.RTC_MIN_PORT || 40000),
  rtcMaxPort: Number(process.env.RTC_MAX_PORT || 40200),
  httpPort: Number(process.env.PORT || 3443),
  // ---- ICE 配置（下发给客户端，客户端不再写死） ----
  // STUN：可多个，逗号分隔
  stunUrls: (process.env.STUN_URLS || 'stun:stun.l.google.com:19302').split(',').map((s) => s.trim()).filter(Boolean),
  // TURN：两种模式二选一
  //   1) 静态凭据：TURN_URLS + TURN_USERNAME + TURN_PASSWORD
  //   2) coturn REST 临时凭据：TURN_URLS + TURN_SECRET（+ TURN_TTL，默认 12 小时）
  turnUrls: (process.env.TURN_URLS || '').split(',').map((s) => s.trim()).filter(Boolean),
  turnUsername: process.env.TURN_USERNAME || '',
  turnPassword: process.env.TURN_PASSWORD || '',
  turnSecret: process.env.TURN_SECRET || '',
  turnTtl: Number(process.env.TURN_TTL || 43200),
  // 'all' 正常；'relay' 强制走 TURN（调试用，能确认中继真的通）
  iceTransportPolicy: process.env.ICE_TRANSPORT_POLICY || 'all',
  mediaCodecs: [
    {
      kind: 'audio',
      mimeType: 'audio/opus',
      clockRate: 48000,
      channels: 2,
      parameters: { useinbandfec: 1, minptime: 10 },
    },
  ],
};

// ---------------- ICE 服务器下发 ----------------
// 客户端启动时向 /ice 取配置，服务端改环境变量即可，App 不用重新发版。
function buildIceServers(uid) {
  const servers = [];
  if (CONFIG.stunUrls.length) servers.push({ urls: CONFIG.stunUrls });

  if (CONFIG.turnUrls.length) {
    if (CONFIG.turnSecret) {
      // coturn REST API 风格临时凭据：username="<expiry>:<uid>"，credential=base64(HMAC-SHA1(secret, username))
      const expiry = Math.floor(Date.now() / 1000) + CONFIG.turnTtl;
      const username = `${expiry}:${uid || 'rb'}`;
      const credential = crypto.createHmac('sha1', CONFIG.turnSecret).update(username).digest('base64');
      servers.push({ urls: CONFIG.turnUrls, username, credential });
    } else if (CONFIG.turnUsername) {
      servers.push({ urls: CONFIG.turnUrls, username: CONFIG.turnUsername, credential: CONFIG.turnPassword });
    } else {
      // 免认证 TURN（仅本机/内网验证用，公网部署请一律上凭据）
      servers.push({ urls: CONFIG.turnUrls });
    }
  }
  return servers;
}

function iceAuthMode() {
  if (!CONFIG.turnUrls.length) return 'none';
  if (CONFIG.turnSecret) return 'ephemeral';
  if (CONFIG.turnUsername) return 'static';
  return 'misconfigured';
}

// ---------------- STUN 探测公网映射（仅用于诊断，不可作为 announcedAddress） ----------------
function stunProbe(localPort = 0, timeoutMs = 4000) {
  return new Promise((resolve) => {
    const sock = dgram.createSocket('udp4');
    const tid = crypto.randomBytes(12);
    const pkt = Buffer.alloc(20);
    pkt.writeUInt16BE(0x0001, 0);      // Binding Request
    pkt.writeUInt16BE(0x0000, 2);      // length
    pkt.writeUInt32BE(0x2112a442, 4);  // magic cookie
    tid.copy(pkt, 8);

    let done = false;
    const finish = (r) => {
      if (done) return;
      done = true;
      try { sock.close(); } catch (_) {}
      resolve(r);
    };

    sock.on('error', () => finish(null));
    sock.on('message', (msg) => {
      let i = 20;
      while (i + 4 <= msg.length) {
        const type = msg.readUInt16BE(i);
        const len = msg.readUInt16BE(i + 2);
        const val = msg.subarray(i + 4, i + 4 + len);
        if (type === 0x0020 && val.length >= 8) { // XOR-MAPPED-ADDRESS
          const port = val.readUInt16BE(2) ^ 0x2112;
          const ip = [...val.subarray(4, 8)]
            .map((b, idx) => b ^ [0x21, 0x12, 0xa4, 0x42][idx])
            .join('.');
          finish({ ip, port });
          return;
        }
        i += 4 + len + ((4 - (len % 4)) % 4);
      }
    });

    sock.bind(localPort, () => {
      try {
        sock.send(pkt, 19302, 'stun.l.google.com');
      } catch (e) {
        finish(null);
      }
    });
    setTimeout(() => finish(null), timeoutMs);
  });
}

// ---------------- 每个连接对应一个 Peer ----------------
class Peer {
  constructor(ws) {
    this.ws = ws;
    this.id = crypto.randomUUID();
    this.room = null;            // P2P 房间号
    this.uid = null;             // 业务用户 id（Flutter 传入）
    this.producerTransport = null;
    this.consumerTransport = null;
    this.producers = new Map();   // producerId -> producer
    this.consumers = new Map();
  }

  send(msg) {
    if (this.ws.readyState === 1) this.ws.send(JSON.stringify(msg));
  }

  close() {
    for (const p of this.producers.values()) { try { p.close(); } catch (_) {} }
    for (const c of this.consumers.values()) { try { c.close(); } catch (_) {} }
    for (const t of [this.producerTransport, this.consumerTransport]) {
      if (t) { try { t.close(); } catch (_) {} }
    }
  }
}

// ---------------- 主流程 ----------------
let worker;
let router;
const peers = new Map();   // peerId -> Peer
// P2P 房间：1:1 通话只走信令中继，媒体由两端直连（libwebrtc 自己协商 SDP）
const rooms = new Map();   // roomId -> Set<Peer>
const stats = { connections: 0, produced: 0, consumed: 0, rooms: 0 };

/// 把消息转发给同房间的其他人
function relayToRoom(peer, msg) {
  const set = rooms.get(peer.room);
  if (!set) return 0;
  let n = 0;
  for (const other of set) {
    if (other === peer) continue;
    other.send({ ...msg, from: peer.uid || peer.id });
    n++;
  }
  return n;
}

async function start() {
  if (!CONFIG.announcedIp) {
    console.log('[boot] 未设置 PUBLIC_IP，尝试用 STUN 自动探测公网地址...');
    const mapped = await stunProbe();
    if (mapped) {
      // 有独立公网 IP 的机器（真实 VPS）：探测结果就是本机出口 IP，可直接用
      CONFIG.announcedIp = mapped.ip;
      console.log(`[boot] 探测到 ${mapped.ip}:${mapped.port}`);
      console.log('[boot] 若本机在 NAT 后面（云沙箱/共享出口），这个地址无法承接入向 UDP，');
      console.log('[boot] 客户端会 ICE 失败。这种情况必须显式设置 PUBLIC_IP=<弹性公网IP>。');
    } else {
      CONFIG.announcedIp = '127.0.0.1';
      console.log('[boot] STUN 探测失败（UDP 出网受限），降级为 127.0.0.1，仅本机回环可用');
    }
  }

  worker = await mediasoup.createWorker({
    logLevel: 'warn',
    rtcMinPort: CONFIG.rtcMinPort,
    rtcMaxPort: CONFIG.rtcMaxPort,
  });
  worker.on('died', (err) => {
    console.error('[worker] died, 5s 后退出', err);
    setTimeout(() => process.exit(1), 5000);
  });

  router = await worker.createRouter({ mediaCodecs: CONFIG.mediaCodecs });
  console.log(`[boot] worker pid=${worker.pid} router=${router.id}`);
  console.log(`[boot] 媒体端口: UDP/TCP ${CONFIG.rtcMinPort}-${CONFIG.rtcMaxPort}`);
  console.log(`[boot] announcedAddress: ${CONFIG.announcedIp}`);

  // ---------- HTTP ----------
  const server = http.createServer((req, res) => {
    const url = req.url.split('?')[0];

    if (url === '/health') {
      const body = JSON.stringify({
        ok: true,
        workerPid: worker.pid,
        routerId: router.id,
        announcedIp: CONFIG.announcedIp,
        portRange: [CONFIG.rtcMinPort, CONFIG.rtcMaxPort],
        peers: peers.size,
        rooms: [...rooms.keys()],
        stats,
        rtpCapabilities: router.rtpCapabilities,
      }, null, 2);
      res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
      return res.end(body);
    }

    if (url === '/ice') {
      const q = new URLSearchParams((req.url.split('?')[1] || ''));
      const body = JSON.stringify({
        iceServers: buildIceServers(q.get('uid') || ''),
        iceTransportPolicy: CONFIG.iceTransportPolicy,
        stunCount: CONFIG.stunUrls.length,
        turnCount: CONFIG.turnUrls.length,
        turnAuth: iceAuthMode(),
      }, null, 2);
      res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
      return res.end(body);
    }

    const file = url === '/' ? '/index.html' : url;
    const full = path.join(__dirname, 'public', path.normalize(file).replace(/^(\.\.[/\\])+/, ''));
    fs.readFile(full, (err, data) => {
      if (err) {
        res.writeHead(404);
        return res.end('not found');
      }
      const ext = path.extname(full);
      const mime = { '.html': 'text/html; charset=utf-8', '.js': 'application/javascript', '.css': 'text/css' }[ext] || 'application/octet-stream';
      res.writeHead(200, { 'Content-Type': mime });
      res.end(data);
    });
  });

  // ---------- WebSocket 信令 ----------
  const wss = new WebSocketServer({ server });

  wss.on('connection', (ws) => {
    const peer = new Peer(ws);
    peers.set(peer.id, peer);          // 以 peer.id 为房间内唯一标识
    stats.connections++;
    peer.send({ action: 'welcome', peerId: peer.id });
    console.log(`[ws] + peer ${peer.id} (在线 ${peers.size})`);

    ws.on('message', async (raw) => {
      let msg;
      try { msg = JSON.parse(raw.toString()); } catch (_) { return peer.send({ action: 'error', message: 'bad json' }); }

      try {
        switch (msg.action) {
          // ---------- P2P 信令中继（1:1 通话，媒体走两端直连） ----------
          case 'join': {
            const roomId = String(msg.room || 'default');
            peer.room = roomId;
            peer.uid = msg.uid ? String(msg.uid) : peer.id;
            if (!rooms.has(roomId)) { rooms.set(roomId, new Set()); stats.rooms = rooms.size; }
            const set = rooms.get(roomId);
            const existing = [...set].map((p) => ({ peerId: p.id, uid: p.uid }));
            set.add(peer);
            peer.send({ action: 'joined', peerId: peer.id, uid: peer.uid, room: roomId, peers: existing });
            relayToRoom(peer, { action: 'peer-joined', peerId: peer.id });
            // SFU 模式：新人进房时补发已有音源，否则后到的一方永远收不到先到者的流
            // （P2P 页面不处理 newProducer，收到即忽略）
            for (const other of peers.values()) {
              if (other === peer) continue;
              for (const pid of other.producers.keys()) {
                peer.send({ action: 'newProducer', data: { producerId: pid, peerId: other.id } });
              }
            }
            console.log(`[p2p] ${peer.uid} 加入房间 ${roomId}（${set.size} 人）`);
            // 房间满 2 人时，由后加入的一方发起 offer（约定：late-joiner 主叫）
            if (existing.length >= 1) peer.send({ action: 'should-offer' });
            break;
          }

          case 'offer':
          case 'answer':
            if (!msg.sdp) return peer.send({ action: 'error', message: `${msg.action} 缺 sdp` });
            relayToRoom(peer, { action: msg.action, sdp: msg.sdp });
            console.log(`[p2p] ${peer.uid} → ${msg.action} 转发`);
            break;

          case 'candidate':
            if (!msg.candidate) break;   // 空候选直接忽略（ICE 结束标记）
            relayToRoom(peer, { action: 'candidate', candidate: msg.candidate });
            break;

          // 授时：客户端用它做 NTP 式校时，跨设备量端到端延迟时对齐时钟
          case 'time':
            peer.send({ action: 'time', t1: msg.t1, key: msg.key, t: Date.now() });
            break;

          // 业务层自定义信号（挂断原因、静音状态同步等），和 SDP 无关，原样透传
          case 'signal':
            relayToRoom(peer, { action: 'signal', data: msg.data || {} });
            break;

          case 'bye':
            relayToRoom(peer, { action: 'bye' });
            if (peer.room) {
              const s = rooms.get(peer.room);
              if (s) { s.delete(peer); if (!s.size) rooms.delete(peer.room); }
              stats.rooms = rooms.size;
            }
            peer.room = null;
            break;

          // ---------- SFU 信令（3 人以上，二期启用） ----------
          case 'getRouterRtpCapabilities':
            peer.send({ action: 'routerRtpCapabilities', data: router.rtpCapabilities });
            break;

          case 'getPeers':
            peer.send({ action: 'peers', data: [...peers.keys()].filter((id) => id !== peer.id) });
            break;

          case 'createProducerTransport': {
            const t = await createTransport();
            peer.producerTransport = t;
            peer.send({
              action: 'producerTransportCreated',
              data: { id: t.id, iceParameters: t.iceParameters, iceCandidates: t.iceCandidates, dtlsParameters: t.dtlsParameters },
            });
            break;
          }

          case 'connectProducerTransport':
            await peer.producerTransport.connect({ dtlsParameters: msg.dtlsParameters });
            peer.send({ action: 'producerTransportConnected' });
            break;

          case 'produce': {
            const producer = await peer.producerTransport.produce({
              kind: msg.kind,
              rtpParameters: msg.rtpParameters,
              appData: { peerId: peer.id },
            });
            peer.producers.set(producer.id, producer);
            stats.produced++;
            producer.on('transportclose', () => peer.producers.delete(producer.id));
            peer.send({ action: 'produced', data: { id: producer.id } });

            // 通知其他 peer 有新的音频源
            for (const other of peers.values()) {
              if (other !== peer) other.send({ action: 'newProducer', data: { producerId: producer.id, peerId: peer.id } });
            }
            console.log(`[media] peer ${peer.id} produce ${producer.id}`);
            break;
          }

          case 'createConsumerTransport': {
            const t = await createTransport();
            peer.consumerTransport = t;
            peer.send({
              action: 'consumerTransportCreated',
              data: { id: t.id, iceParameters: t.iceParameters, iceCandidates: t.iceCandidates, dtlsParameters: t.dtlsParameters },
            });
            break;
          }

          case 'connectConsumerTransport':
            await peer.consumerTransport.connect({ dtlsParameters: msg.dtlsParameters });
            peer.send({ action: 'consumerTransportConnected' });
            break;

          case 'consume': {
            const { producerId } = msg;
            if (!router.canConsume({ producerId, rtpCapabilities: msg.rtpCapabilities })) {
              return peer.send({ action: 'error', message: 'cannot consume' });
            }
            const consumer = await peer.consumerTransport.consume({
              producerId,
              rtpCapabilities: msg.rtpCapabilities,
              paused: false,
            });
            peer.consumers.set(consumer.id, consumer);
            stats.consumed++;
            consumer.on('transportclose', () => peer.consumers.delete(consumer.id));
            peer.send({
              action: 'consumed',
              data: { id: consumer.id, producerId, kind: consumer.kind, rtpParameters: consumer.rtpParameters },
            });
            break;
          }

          case 'ping':
            peer.send({ action: 'pong', ts: msg.ts });
            break;

          default:
            peer.send({ action: 'error', message: `unknown action: ${msg.action}` });
        }
      } catch (err) {
        console.error('[signal] error:', err.message);
        peer.send({ action: 'error', message: err.message });
      }
    });

    ws.on('close', () => {
      peers.delete(peer.id);
      if (peer.room) {
        const s = rooms.get(peer.room);
        if (s) {
          s.delete(peer);
          for (const other of s) other.send({ action: 'peer-left', peerId: peer.id });
          if (!s.size) rooms.delete(peer.room);
        }
        stats.rooms = rooms.size;
      }
      peer.close();
      console.log(`[ws] - peer ${peer.id} (在线 ${peers.size})`);
    });
  });

  async function createTransport() {
    return router.createWebRtcTransport({
      listenInfos: [
        { protocol: 'udp', ip: CONFIG.listenIp, announcedAddress: CONFIG.announcedIp, portRange: { min: CONFIG.rtcMinPort, max: CONFIG.rtcMaxPort } },
        { protocol: 'tcp', ip: CONFIG.listenIp, announcedAddress: CONFIG.announcedIp, portRange: { min: CONFIG.rtcMinPort, max: CONFIG.rtcMaxPort } },
      ],
      initialAvailableOutgoingBitrate: 32000,
      enableSctp: false,
      maxIncomingBitrate: 128000,
    });
  }

  server.listen(CONFIG.httpPort, () => {
    console.log(`[boot] HTTP + WS 监听 0.0.0.0:${CONFIG.httpPort}`);
    console.log(`[boot] 健康检查: curl http://127.0.0.1:${CONFIG.httpPort}/health`);
  });

  return { worker, router, server };
}

// 优雅退出
for (const sig of ['SIGINT', 'SIGTERM']) {
  process.on(sig, () => {
    console.log(`\n[exit] 收到 ${sig}，清理中...`);
    for (const p of peers.values()) p.close();
    try { worker && worker.close(); } catch (_) {}
    process.exit(0);
  });
}

if (require.main === module) {
  start().catch((err) => {
    console.error('[boot] 启动失败:', err);
    process.exit(1);
  });
}

module.exports = { start, stunProbe, CONFIG };
