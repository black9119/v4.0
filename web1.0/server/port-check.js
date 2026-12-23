'use strict';
/**
 * 媒体端口校验：向运行中的服务端建一条 WebRtcTransport，
 * 确认 mediasoup 真的在 40xxx 区间开出了 UDP 端口（内核层面能看到监听）。
 *
 * 用途：media 端口是按传输按需分配的，空闲时不会监听，
 * 所以必须先建传输、再查 ss，否则一定误报。
 *
 * 运行：SIGNAL_URL=ws://127.0.0.1:3443 node port-check.js
 */

const WebSocket = require('ws');
const { execSync } = require('child_process');

const URL = process.env.SIGNAL_URL || 'ws://127.0.0.1:3443';
const RTC_MIN = Number(process.env.RTC_MIN_PORT || 40000);
const RTC_MAX = Number(process.env.RTC_MAX_PORT || 40200);

function connect() {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(URL);
    const waiters = new Map();
    ws.on('open', () => resolve({
      ws,
      request: (action, payload, expect) => new Promise((res, rej) => {
        const timer = setTimeout(() => rej(new Error(`${action} 超时`)), 8000);
        waiters.set(expect, (m) => { clearTimeout(timer); res(m); });
        ws.send(JSON.stringify({ action, ...payload }));
      }),
    }));
    ws.on('error', reject);
    ws.on('message', (raw) => {
      const msg = JSON.parse(raw.toString());
      const w = waiters.get(msg.action);
      if (w) { waiters.delete(msg.action); w(msg); }
      else if (msg.action === 'error') console.error(`[port-check] 服务端错误: ${msg.message}`);
    });
  });
}

function listeningUdpPorts() {
  try {
    const out = execSync('ss -lun 2>/dev/null', { encoding: 'utf8' });
    return out
      .split('\n')
      .map((line) => {
        const m = line.match(/\s(?:\*|0\.0\.0\.0|\[::\]|[\d.]+):(\d+)\s/);
        return m ? Number(m[1]) : null;
      })
      .filter((p) => p && p >= RTC_MIN && p <= RTC_MAX);
  } catch (_) {
    return [];
  }
}

(async () => {
  const { ws, request } = await connect();

  const created = await request('createProducerTransport', {}, 'producerTransportCreated');
  const cands = created.data.iceCandidates || [];
  const udpCand = cands.find((c) => c.protocol === 'udp');
  if (!udpCand) throw new Error('没有 UDP 候选');
  if (udpCand.port < RTC_MIN || udpCand.port > RTC_MAX) {
    throw new Error(`UDP 候选端口 ${udpCand.port} 不在 ${RTC_MIN}-${RTC_MAX} 区间`);
  }
  console.log(`  ✓ 服务端分配 UDP 候选 ${udpCand.ip}:${udpCand.port}`);
  for (const c of cands) console.log(`      ${c.protocol.toUpperCase()} ${c.ip}:${c.port} (${c.type})`);

  const ports = listeningUdpPorts();
  if (ports.includes(udpCand.port)) {
    console.log(`  ✓ 内核已监听 UDP ${udpCand.port}（ss 可见）`);
  } else {
    console.log(`  ✗ ss 里看不到 ${udpCand.port}，当前区间监听：${ports.join(',') || '无'}`);
    ws.close();
    process.exit(1);
  }

  ws.close();
  console.log('  ✓ 媒体端口校验通过');
  process.exit(0);
})().catch((err) => {
  console.error(`  ✗ ${err.message}`);
  process.exit(1);
});
