#!/usr/bin/env node
'use strict';
/**
 * rb-turn —— 最小可用 TURN 中继（UDP，无鉴权）
 *
 * 只为一个目的：在**这台没有公网入口的机器上**，把 relay-only 的媒体闭环真的跑通，
 * 从而证明：代码/信令/SDP 都没问题，生产上只差「一台有公网 IP 的机器 + 一个 TURN」。
 *
 * 实现范围（够用即可，不是生产级）：
 *   Binding / Allocate / Refresh / CreatePermission / ChannelBind / Send / Data / ChannelData
 * 不支持：TCP 承载、鉴权（MESSAGE-INTEGRITY）、多 relay IP、配额。
 *
 * 生产请用 coturn（见 docs/04-turn-deploy.md），本文件只做验证与兜底。
 *
 * 运行：node rb-turn.js            （默认 udp/3478，relay 端口 50000-50999）
 */

const dgram = require('dgram');

const PORT = Number(process.env.TURN_PORT || 3478);
const RELAY_IP = process.env.TURN_RELAY_IP || '127.0.0.1';
const MIN_PORT = Number(process.env.TURN_MIN_PORT || 50000);
const MAX_PORT = Number(process.env.TURN_MAX_PORT || 50999);
const LIFETIME = Number(process.env.TURN_LIFETIME || 600);

const MAGIC = 0x2112a442;
const T = {
  BIND_REQ: 0x0001, BIND_OK: 0x0101,
  ALLOC_REQ: 0x0003, ALLOC_OK: 0x0103, ALLOC_ERR: 0x0113,
  REFRESH_REQ: 0x0004, REFRESH_OK: 0x0104,
  PERM_REQ: 0x0008, PERM_OK: 0x0108,
  CHANBIND_REQ: 0x0009, CHANBIND_OK: 0x0109,
  SEND_IND: 0x0016, DATA_IND: 0x0017,
};
const A = {
  MAPPED: 0x0001, ERROR: 0x0009, CHANNEL: 0x000c, LIFETIME: 0x000d,
  XOR_PEER: 0x0012, DATA: 0x0013, XOR_RELAYED: 0x0016, REQ_TRANSPORT: 0x0019,
  XOR_MAPPED: 0x0020, SOFTWARE: 0x8022,
};

// ---------------- STUN 编解码 ----------------
function encodeAttr(type, value) {
  const pad = (4 - (value.length % 4)) % 4;
  const b = Buffer.alloc(4 + value.length + pad);
  b.writeUInt16BE(type, 0);
  b.writeUInt16BE(value.length, 2);
  value.copy(b, 4);
  return b;
}

function encodeXorAddr(type, ip, port, tid) {
  const v = Buffer.alloc(8);
  v[1] = 0x01;                                   // IPv4
  v.writeUInt16BE(port ^ (MAGIC >> 16), 2);
  const ipb = ip.split('.').map(Number);
  for (let i = 0; i < 4; i++) v[4 + i] = ipb[i] ^ tid[4 + i];
  return encodeAttr(type, v);
}

function buildMessage(type, tid, attrs) {
  const body = Buffer.concat(attrs);
  const h = Buffer.alloc(20);
  h.writeUInt16BE(type, 0);
  h.writeUInt16BE(body.length, 2);
  h.writeUInt32BE(MAGIC, 4);
  tid.copy(h, 8);
  return Buffer.concat([h, body]);
}

function decode(buf) {
  if (buf.length < 20) return null;
  const type = buf.readUInt16BE(0);
  const len = buf.readUInt16BE(2);
  if (buf.readUInt32BE(4) !== MAGIC) return null;
  const tid = buf.slice(8, 20);
  const attrs = {};
  let off = 20;
  const end = Math.min(20 + len, buf.length);
  while (off + 4 <= end) {
    const t = buf.readUInt16BE(off);
    const l = buf.readUInt16BE(off + 2);
    const v = buf.slice(off + 4, off + 4 + l);
    if (t === A.XOR_PEER || t === A.XOR_MAPPED || t === A.XOR_RELAYED) {
      const port = v.readUInt16BE(2) ^ (MAGIC >> 16);
      const ip = [v[4] ^ tid[4], v[5] ^ tid[5], v[6] ^ tid[6], v[7] ^ tid[7]].join('.');
      attrs[t] = { ip, port };
    } else if (t === A.CHANNEL) {
      attrs[t] = v.readUInt16BE(0);
    } else if (t === A.LIFETIME) {
      attrs[t] = v.readUInt32BE(0);
    } else if (t === A.DATA) {
      attrs[t] = v;
    } else if (t === A.REQ_TRANSPORT) {
      attrs[t] = v[0];
    }
  }
  return { type, tid, attrs };
}

// ---------------- 分配状态 ----------------
const allocs = new Map();          // clientKey -> alloc
const relaySockets = new Set();

function clientKey(rinfo) { return `${rinfo.address}:${rinfo.port}`; }

function pickRelayPort() {
  const used = new Set([...allocs.values()].map((a) => a.relayPort));
  for (let p = MIN_PORT; p <= MAX_PORT; p++) if (!used.has(p)) return p;
  return 0;
}

const server = dgram.createSocket('udp4');

function send(sock, msg, rinfo) {
  sock.send(msg, rinfo.port, rinfo.address, () => {});
}

function createAllocation(rinfo, tid) {
  const key = clientKey(rinfo);
  const existing = allocs.get(key);
  if (existing) return existing;

  const relayPort = pickRelayPort();
  const alloc = {
    key,
    client: rinfo,
    relayPort,
    relayedIp: RELAY_IP,
    perms: new Set(),
    channels: new Map(),     // channel -> {ip, port}
    peerToChannel: new Map(),
    sock: null,
  };

  const rs = dgram.createSocket('udp4');
  alloc.sock = rs;

  rs.on('message', (payload, from) => {
    // 对端 → 我们：按 channel 或 Data Indication 回给客户端
    const pkey = `${from.address}:${from.port}`;
    const ch = alloc.peerToChannel.get(pkey);
    if (ch !== undefined) {
      const head = Buffer.alloc(4);
      head.writeUInt16BE(ch, 0);
      head.writeUInt16BE(payload.length, 2);
      const pkt = Buffer.concat([head, payload]);
      const pad = (4 - (pkt.length % 4)) % 4;
      send(server, pad ? Buffer.concat([pkt, Buffer.alloc(pad)]) : pkt, alloc.client);
      return;
    }
    if (alloc.perms.has(from.address) || alloc.perms.has(pkey)) {
      const ind = buildMessage(T.DATA_IND, crypto_tid(), [
        encodeXorAddr(A.XOR_PEER, from.address, from.port, crypto_tid()),
        encodeAttr(A.DATA, payload),
      ]);
      send(server, ind, alloc.client);
    }
  });
  rs.on('error', () => {});
  rs.bind(relayPort, '0.0.0.0');

  relaySockets.add(rs);
  allocs.set(key, alloc);
  setTimeout(() => closeAllocation(alloc), LIFETIME * 1000).unref();
  console.log(`[turn] 分配 ${key} → relay ${RELAY_IP}:${relayPort}`);
  return alloc;
}

function crypto_tid() { return require('crypto').randomBytes(12); }

function closeAllocation(alloc) {
  if (allocs.get(alloc.key) === alloc) {
    allocs.delete(alloc.key);
    try { alloc.sock.close(); } catch (e) {}
    relaySockets.delete(alloc.sock);
    console.log(`[turn] 释放 ${alloc.key}`);
  }
}

server.on('message', (buf, rinfo) => {
  // ChannelData：前两 bit 为 01
  if (buf.length >= 4 && buf[0] >= 0x40 && buf[0] <= 0x7f) {
    const alloc = allocs.get(clientKey(rinfo));
    if (!alloc) return;
    const ch = buf.readUInt16BE(0);
    const plen = buf.readUInt16BE(2);
    const peer = alloc.channels.get(ch);
    if (!peer) return;
    alloc.sock.send(buf.slice(4, 4 + plen), peer.port, peer.ip, () => {});
    return;
  }

  const m = decode(buf);
  if (!m) {
    if (process.env.TURN_DEBUG) console.log(`[turn] 无法解析 ${buf.length} 字节 from ${rinfo.address}:${rinfo.port} head=${buf.slice(0, 8).toString('hex')}`);
    return;
  }
  if (process.env.TURN_DEBUG) console.log(`[turn] <- 0x${m.type.toString(16)} from ${rinfo.address}:${rinfo.port}`);
  const key = clientKey(rinfo);

  switch (m.type) {
    case T.BIND_REQ: {
      const resp = buildMessage(T.BIND_OK, m.tid, [
        encodeXorAddr(A.XOR_MAPPED, rinfo.address, rinfo.port, m.tid),
        encodeAttr(A.SOFTWARE, Buffer.from('rb-turn')),
      ]);
      return send(server, resp, rinfo);
    }

    case T.ALLOC_REQ: {
      if (m.attrs[A.REQ_TRANSPORT] !== 17) {
        return send(server, buildMessage(T.ALLOC_ERR, m.tid, [
          encodeAttr(A.ERROR, Buffer.from([0, 0, 7, 0])),
        ]), rinfo);
      }
      const alloc = createAllocation(rinfo, m.tid);
      const resp = buildMessage(T.ALLOC_OK, m.tid, [
        encodeXorAddr(A.XOR_RELAYED, alloc.relayedIp, alloc.relayPort, m.tid),
        encodeXorAddr(A.XOR_MAPPED, rinfo.address, rinfo.port, m.tid),
        encodeAttr(A.LIFETIME, (() => { const b = Buffer.alloc(4); b.writeUInt32BE(LIFETIME); return b; })()),
        encodeAttr(A.SOFTWARE, Buffer.from('rb-turn')),
      ]);
      return send(server, resp, rinfo);
    }

    case T.REFRESH_REQ: {
      const alloc = allocs.get(key);
      if (!alloc) {
        return send(server, buildMessage(T.ALLOC_ERR, m.tid, [encodeAttr(A.ERROR, Buffer.from([0, 0, 7, 0]))]), rinfo);
      }
      const b = Buffer.alloc(4); b.writeUInt32BE(LIFETIME);
      return send(server, buildMessage(T.REFRESH_OK, m.tid, [encodeAttr(A.LIFETIME, b)]), rinfo);
    }

    case T.PERM_REQ: {
      const alloc = allocs.get(key);
      if (!alloc) return;
      const peer = m.attrs[A.XOR_PEER];
      if (peer) alloc.perms.add(peer.ip);
      return send(server, buildMessage(T.PERM_OK, m.tid, []), rinfo);
    }

    case T.CHANBIND_REQ: {
      const alloc = allocs.get(key);
      if (!alloc) return;
      const ch = m.attrs[A.CHANNEL];
      const peer = m.attrs[A.XOR_PEER];
      if (ch !== undefined && peer) {
        alloc.channels.set(ch, peer);
        alloc.peerToChannel.set(`${peer.ip}:${peer.port}`, ch);
        alloc.perms.add(peer.ip);
      }
      return send(server, buildMessage(T.CHANBIND_OK, m.tid, []), rinfo);
    }

    case T.SEND_IND: {
      const alloc = allocs.get(key);
      if (!alloc) return;
      const peer = m.attrs[A.XOR_PEER];
      const data = m.attrs[A.DATA];
      if (peer && data) alloc.sock.send(data, peer.port, peer.ip, () => {});
      return;
    }

    default:
      return;
  }
});

server.on('error', (e) => { console.error('[turn] 错误', e.message); });

server.bind(PORT, '0.0.0.0', () => {
  console.log(`[turn] rb-turn 已启动 udp/${PORT}，relay ${RELAY_IP}:${MIN_PORT}-${MAX_PORT}，无鉴权（仅验证用）`);
});

process.on('SIGINT', () => { for (const a of [...allocs.values()]) closeAllocation(a); server.close(); process.exit(0); });
process.on('SIGTERM', () => { for (const a of [...allocs.values()]) closeAllocation(a); server.close(); process.exit(0); });
