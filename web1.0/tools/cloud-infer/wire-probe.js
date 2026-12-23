#!/usr/bin/env node
'use strict';
/**
 * 裸 WS 探针：不经过浏览器音频时钟，直接量「本机发出 → 云端推理完 → 回包到达」的耗时。
 * 每 1.2s 在块头放 40ms 1000Hz 打点音，数回包序号与 RMS 找出该音出现在第几块回来。
 */
const WebSocket = require('ws');
const SR = 16000, CH = 1920, N = Number(process.env.N || 24);

const ws = new WebSocket('ws://127.0.0.1:3500');
let seq = 0, recv = 0;
const sentAt = new Map();      // seq -> 含打点音的块的发出墙钟
const results = [];

function toneChunk() {
  const b = new Float32Array(CH);
  for (let i = 0; i < 640; i++) {
    const env = Math.min(1, Math.min(i, 640 - i) / 64);
    b[i] = 0.5 * Math.sin(2 * Math.PI * 1000 * i / SR) * env;
  }
  return b;
}

ws.on('open', () => {
  console.log('已连接，开始发送…');
  let n = 0;
  const timer = setInterval(() => {
    if (n++ >= N) { clearInterval(timer); setTimeout(finish, 1500); return; }
    const burst = n % 10 === 1;                 // 每 10 块（1.2s）一次
    const chunk = burst ? toneChunk() : new Float32Array(CH);
    if (burst) sentAt.set(seq, Date.now());
    ws.send(chunk.buffer);
    seq++;
  }, 120);
});

ws.on('message', (data) => {
  const buf = Buffer.isBuffer(data) ? data : Buffer.from(data);
  const pcm = new Float32Array(buf.buffer, buf.byteOffset, buf.length / 4);
  const rms = Math.sqrt(pcm.reduce((a, v) => a + v * v, 0) / pcm.length);
  const now = Date.now();
  const origin = recv - 2;                      // 回包 r 对应发出 r-2（服务端延迟线 2 块）
  recv++;
  if (rms > 0.02) {
    // 回包 r 的音频来自发出 r-2 那一块
    const emit = sentAt.get(origin);
    if (emit) results.push({ seq: origin, wireMs: now - emit, rms: +rms.toFixed(3) });
  }
});

function finish() {
  ws.close();
  const a = results.map((r) => r.wireMs).sort((x, y) => x - y);
  if (!a.length) { console.log('没有检出打点音'); process.exit(1); }
  const med = a[Math.floor(a.length / 2)];
  console.log('\n检出 ' + a.length + ' 次，发出→回包: 中位 ' + med + ' ms | 最小 ' + a[0] + ' | 最大 ' + a[a.length - 1]);
  console.log('明细:', results.map((r) => r.seq + ':' + r.wireMs).join(' '));
  process.exit(0);
}
ws.on('error', (e) => { console.log('WS 错误', e.message); process.exit(1); });
