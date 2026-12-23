#!/usr/bin/env node
'use strict';
/**
 * 最小 TURN 探针：发一条 Allocate，把服务器返回的错误码/中继地址读出来。
 * 用来判断 relay-only 为什么不通——是凭据、还是 node-turn 本身不支持。
 *
 * 运行：node turn-probe.js [host] [port]
 */

const dgram = require('dgram');
const crypto = require('crypto');

const HOST = process.argv[2] || '127.0.0.1';
const PORT = Number(process.argv[3] || 3478);
const MAGIC = 0x2112a442;

const ATTR = {
  MAPPED_ADDRESS: 0x0001,
  USERNAME: 0x0006,
  MESSAGE_INTEGRITY: 0x0008,
  ERROR_CODE: 0x0009,
  LIFETIME: 0x000d,
  XOR_PEER_ADDRESS: 0x0012,
  REALM: 0x0014,
  NONCE: 0x0015,
  XOR_RELAYED_ADDRESS: 0x0016,
  REQUESTED_TRANSPORT: 0x0019,
  SOFTWARE: 0x8022,
};

function attr(type, value) {
  const pad = (4 - (value.length % 4)) % 4;
  const buf = Buffer.alloc(4 + value.length + pad);
  buf.writeUInt16BE(type, 0);
  buf.writeUInt16BE(value.length, 2);
  value.copy(buf, 4);
  return buf;
}

function buildAllocate(tid, extra = []) {
  const attrs = [
    attr(ATTR.REQUESTED_TRANSPORT, Buffer.from([17, 0, 0, 0])),
    attr(ATTR.SOFTWARE, Buffer.from('rb-turn-probe')),
    ...extra,
  ];
  const body = Buffer.concat(attrs);
  const header = Buffer.alloc(20);
  header.writeUInt16BE(0x0003, 0);           // Allocate
  header.writeUInt16BE(body.length, 2);
  header.writeUInt32BE(MAGIC, 4);
  tid.copy(header, 8);
  return Buffer.concat([header, body]);
}

function parse(buf) {
  const type = buf.readUInt16BE(0);
  const len = buf.readUInt16BE(2);
  const out = { type, attrs: {}, raw: buf.length };
  let off = 20;
  const end = 20 + len;
  while (off + 4 <= end) {
    const at = buf.readUInt16BE(off);
    const al = buf.readUInt16BE(off + 2);
    const val = buf.slice(off + 4, off + 4 + al);
    if (at === ATTR.ERROR_CODE) {
      out.attrs.errorCode = { code: val[2] * 100 + val[3], reason: val.slice(4).toString() };
    } else if (at === ATTR.NONCE) {
      out.attrs.nonce = val.toString();
    } else if (at === ATTR.REALM) {
      out.attrs.realm = val.toString();
    } else if (at === ATTR.XOR_RELAYED_ADDRESS) {
      const port = val.readUInt16BE(2) ^ (MAGIC >> 16);
      const ip = [val[4] ^ 0x21, val[5] ^ 0x12, val[6] ^ 0xa4, val[7] ^ 0x42].join('.');
      out.attrs.relayed = `${ip}:${port}`;
    } else if (at === ATTR.LIFETIME) {
      out.attrs.lifetime = val.readUInt32BE(0);
    } else if (at === ATTR.SOFTWARE) {
      out.attrs.software = val.toString();
    }
    off += 4 + al + ((4 - (al % 4)) % 4);
  }
  return out;
}

const sock = dgram.createSocket('udp4');
const tid = crypto.randomBytes(12);
const req = buildAllocate(tid);

const timer = setTimeout(() => {
  console.log('✗ 超时：TURN 没有任何响应（可能没在跑，或只监听 TCP）');
  sock.close();
  process.exit(1);
}, 4000);

sock.on('message', (msg) => {
  clearTimeout(timer);
  const r = parse(msg);
  const name = r.type === 0x0103 ? 'Allocate 成功' : (r.type === 0x0113 ? 'Allocate 被拒' : '0x' + r.type.toString(16));
  console.log(`${r.type === 0x0103 ? '✓' : '✗'} ${name}（${r.raw} 字节）`);
  if (r.attrs.errorCode) console.log(`   错误 ${r.attrs.errorCode.code} ${r.attrs.errorCode.reason}`);
  if (r.attrs.relayed) console.log(`   中继地址 ${r.attrs.relayed}`);
  if (r.attrs.lifetime) console.log(`   有效期 ${r.attrs.lifetime}s`);
  if (r.attrs.realm) console.log(`   realm ${r.attrs.realm}`);
  if (r.attrs.nonce) console.log(`   nonce ${r.attrs.nonce}`);
  if (r.attrs.software) console.log(`   服务端软件 ${r.attrs.software}`);
  sock.close();
  process.exit(r.type === 0x0103 ? 0 : 2);
});

sock.send(req, PORT, HOST, (err) => {
  if (err) { console.log('发送失败:', err.message); process.exit(1); }
  console.log(`→ 向 ${HOST}:${PORT} 发送 Allocate（UDP）`);
});
