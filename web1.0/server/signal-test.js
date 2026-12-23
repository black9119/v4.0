'use strict';
/**
 * 信令链路测试：模拟两个端（A 说话 / B 收听）走完
 * 握手 → 创建生产传输 → DTLS 连接 → 注册音频源 → 创建消费传输 → 订阅音频
 * 不产生真实音频流，只验证服务端信令与转发关系是否正确建立
 *
 * 运行前先启动服务端：PUBLIC_IP=127.0.0.1 npm start
 * 然后：node signal-test.js
 */

const WebSocket = require('ws');
const crypto = require('crypto');

const URL = process.env.SIGNAL_URL || 'ws://127.0.0.1:3443';

function makePeer(name) {
  const ws = new WebSocket(URL);
  const pending = new Map();
  const state = { name, peerId: null, routerCaps: null };

  ws.on('message', (raw) => {
    const msg = JSON.parse(raw.toString());
    if (msg.action === 'welcome') state.peerId = msg.peerId;
    if (msg.action === 'error') console.error(`[${name}] server error: ${msg.message}`);
    const waiter = pending.get(msg.action);
    if (waiter) {
      pending.delete(msg.action);
      waiter(msg);
    }
  });

  const open = new Promise((res, rej) => {
    ws.on('open', res);
    ws.on('error', rej);
  });

  function request(action, payload = {}, expect) {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`${name}: ${action} 超时`)), 8000);
      pending.set(expect, (msg) => {
        clearTimeout(timer);
        resolve(msg);
      });
      ws.send(JSON.stringify({ action, ...payload }));
    });
  }

  return { name, ws, open, request, state };
}

// 伪造一份合法的 DTLS 参数（不会真正完成握手，只验证服务端能接收并登记）
function fakeDtls() {
  return {
    role: 'auto',
    fingerprints: [{ algorithm: 'sha-256', value: crypto.randomBytes(32).toString('hex').toUpperCase().match(/../g).join(':') }],
  };
}

// 伪造一份 Opus RTP 参数（结构合法即可，服务端只做登记转发）
function fakeOpusRtpParameters() {
  return {
    mid: '0',
    codecs: [{
      mimeType: 'audio/opus',
      payloadType: 111,
      clockRate: 48000,
      channels: 2,
      parameters: { useinbandfec: 1, minptime: 10 },
      rtcpFeedback: [{ type: 'transport-cc' }],
    }],
    headerExtensions: [
      { uri: 'urn:ietf:params:rtp-hdrext:sdes:mid', id: 1, encrypt: false, parameters: {} },
      { uri: 'urn:ietf:params:rtp-hdrext:ssrc-audio-level', id: 10, encrypt: false, parameters: {} },
      { uri: 'http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01', id: 3, encrypt: false, parameters: {} },
    ],
    encodings: [{ ssrc: 11111111, dtx: true }],
    rtcp: { cname: 'smoke', reducedSize: true, mux: true },
  };
}

async function main() {
  console.log('\n[1] 建立两条 WebSocket 连接（模拟 A、B 两端）');
  const A = makePeer('A');
  const B = makePeer('B');
  await Promise.all([A.open, B.open]);
  await new Promise((r) => setTimeout(r, 300));
  console.log(`  ✓ A peerId=${A.state.peerId}`);
  console.log(`  ✓ B peerId=${B.state.peerId}`);

  console.log('\n[2] 拉取 Router RTP 能力');
  const capsA = await A.request('getRouterRtpCapabilities', {}, 'routerRtpCapabilities');
  const capsB = await B.request('getRouterRtpCapabilities', {}, 'routerRtpCapabilities');
  const opus = capsA.data.codecs.find((c) => c.mimeType.toLowerCase() === 'audio/opus');
  console.log(`  ✓ A 拿到能力，Opus pt=${opus.preferredPayloadType}`);
  console.log(`  ✓ B 拿到能力，编码数=${capsB.data.codecs.length}`);
  A.state.routerCaps = capsA.data;
  B.state.routerCaps = capsB.data;

  console.log('\n[3] A 建立生产传输（上行，用于发送变声后的音频）');
  const pt = await A.request('createProducerTransport', {}, 'producerTransportCreated');
  console.log(`  ✓ transport=${pt.data.id}`);
  console.log(`  ✓ ICE 候选 ${pt.data.iceCandidates.length} 个: ${pt.data.iceCandidates.map((c) => `${c.protocol}:${c.ip}:${c.port}`).join(', ')}`);

  console.log('\n[4] A 完成 DTLS 连接');
  await A.request('connectProducerTransport', { dtlsParameters: fakeDtls() }, 'producerTransportConnected');
  console.log('  ✓ 已连接');

  console.log('\n[5] A 注册音频源（对应端侧 CoreML 变声后的 PCM → Opus 编码 → produce）');
  const produced = await A.request(
    'produce',
    { kind: 'audio', rtpParameters: fakeOpusRtpParameters() },
    'produced'
  );
  console.log(`  ✓ producerId=${produced.data.id}`);

  console.log('\n[6] B 建立消费传输（下行，用于接收 A 的语音）');
  const ct = await B.request('createConsumerTransport', {}, 'consumerTransportCreated');
  console.log(`  ✓ transport=${ct.data.id}`);
  await B.request('connectConsumerTransport', { dtlsParameters: fakeDtls() }, 'consumerTransportConnected');
  console.log('  ✓ 已连接');

  console.log('\n[7] B 订阅 A 的音频源');
  const consumed = await B.request(
    'consume',
    { producerId: produced.data.id, rtpCapabilities: capsB.data },
    'consumed'
  );
  console.log(`  ✓ consumerId=${consumed.data.id}, kind=${consumed.data.kind}`);

  console.log('\n[8] 心跳');
  const pong = await A.request('ping', { ts: Date.now() }, 'pong');
  console.log(`  ✓ pong 往返 ${Date.now() - pong.ts}ms`);

  A.ws.close();
  B.ws.close();

  console.log('\n=== 信令链路全部通过：抓流 → 转发 → 订阅 的关系已在服务端建立 ===\n');
  process.exit(0);
}

main().catch((err) => {
  console.error('\n=== 信令测试失败 ===');
  console.error(err.message);
  process.exit(1);
});
