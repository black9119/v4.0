'use strict';
/**
 * P2P 信令中继测试：模拟 A/B 两端走完 加入 → 主叫判定 → offer → answer → ICE 交换 → 挂断
 * 不涉及真实媒体，只验证信令时序和中继方向是否正确
 *
 * 运行前先启动服务端：PUBLIC_IP=127.0.0.1 PORT=3443 npm start
 * 然后：node p2p-test.js
 */

const WebSocket = require('ws');

const URL = process.env.SIGNAL_URL || 'ws://127.0.0.1:3443';
const ROOM = 'test-room-' + Date.now();

function makePeer(name) {
  const ws = new WebSocket(URL);
  const inbox = new Map();   // action -> [msg]
  const all = [];

  ws.on('message', (raw) => {
    const msg = JSON.parse(raw.toString());
    all.push(msg);
    if (!inbox.has(msg.action)) inbox.set(msg.action, []);
    inbox.get(msg.action).push(msg);
  });

  const open = new Promise((res, rej) => { ws.on('open', res); ws.on('error', rej); });

  function send(obj) { ws.send(JSON.stringify(obj)); }

  /** 等待某类消息，支持过滤条件 */
  function waitFor(action, predicate = () => true, timeoutMs = 6000) {
    return new Promise((resolve, reject) => {
      const started = Date.now();
      const tick = () => {
        const list = inbox.get(action) || [];
        const idx = list.findIndex(predicate);
        if (idx >= 0) { const [m] = list.splice(idx, 1); return resolve(m); }
        if (Date.now() - started > timeoutMs) return reject(new Error(`${name}: 等 ${action} 超时`));
        setTimeout(tick, 30);
      };
      tick();
    });
  }

  return { name, ws, open, send, waitFor, all };
}

// 一份形状合法的 SDP（服务端只做透传，不解析内容）
const FAKE_OFFER = [
  'v=0', 'o=- 123 2 IN IP4 127.0.0.1', 's=-', 't=0 0',
  'm=audio 9 UDP/TLS/RTP/SAVPF 111', 'a=mid:0', 'a=sendrecv',
  'a=rtpmap:111 opus/48000/2',
].join('\r\n');

async function main() {
  console.log('\n[1] 两端连接信令');
  const A = makePeer('A');
  const B = makePeer('B');
  await Promise.all([A.open, B.open]);
  console.log('  ✓ A、B 已连接');

  console.log('\n[2] A 先加入房间');
  A.send({ action: 'join', room: ROOM, uid: 'alice' });
  const aJoined = await A.waitFor('joined');
  console.log(`  ✓ A joined, 房间已有 ${aJoined.peers.length} 人, peerId=${aJoined.peerId}`);
  if (aJoined.peers.length !== 0) throw new Error('空房间不该有已有 peer');

  console.log('\n[3] B 后加入，应收到「房内已有 A」+ should-offer');
  B.send({ action: 'join', room: ROOM, uid: 'bob' });
  const bJoined = await B.waitFor('joined');
  const shouldOffer = await B.waitFor('should-offer');
  console.log(`  ✓ B joined, 看到已有 ${bJoined.peers.length} 人（${bJoined.peers.map((p) => p.uid).join(',')}）`);
  console.log(`  ✓ 收到 should-offer，B 作为主叫发起`);
  if (bJoined.peers.length !== 1) throw new Error('B 应看到 1 个已有 peer');
  if (!shouldOffer) throw new Error('B 应收到 should-offer');

  console.log('\n[4] A 侧应收到 peer-joined 通知');
  const pj = await A.waitFor('peer-joined');
  console.log(`  ✓ A 收到 peer-joined: ${pj.peerId}`);

  console.log('\n[5] B → offer → A');
  B.send({ action: 'offer', sdp: FAKE_OFFER });
  const offer = await A.waitFor('offer');
  console.log(`  ✓ A 收到 offer，from=${offer.from}，长度=${offer.sdp.length}`);
  if (!offer.sdp.startsWith('v=0')) throw new Error('SDP 内容被破坏');
  if (offer.from !== 'bob') throw new Error(`from 应为 bob，实际 ${offer.from}`);

  console.log('\n[6] A → answer → B');
  A.send({ action: 'answer', sdp: FAKE_OFFER });
  const answer = await B.waitFor('answer');
  console.log(`  ✓ B 收到 answer，from=${answer.from}`);
  if (answer.from !== 'alice') throw new Error(`from 应为 alice，实际 ${answer.from}`);

  console.log('\n[7] 双向 ICE 候选交换');
  B.send({ action: 'candidate', candidate: { candidate: 'candidate:1 1 udp 2130706431 192.168.1.9 51234 typ host', sdpMid: '0', sdpMLineIndex: 0 } });
  A.send({ action: 'candidate', candidate: { candidate: 'candidate:2 1 udp 2130706431 192.168.1.7 51235 typ host', sdpMid: '0', sdpMLineIndex: 0 } });
  const cAtA = await A.waitFor('candidate');
  const cAtB = await B.waitFor('candidate');
  console.log(`  ✓ A 收到 B 的候选: ${cAtA.candidate.candidate.split(' ')[4]}`);
  console.log(`  ✓ B 收到 A 的候选: ${cAtB.candidate.candidate.split(' ')[4]}`);

  console.log('\n[8] B 挂断，A 应收到 bye');
  B.send({ action: 'bye' });
  const bye = await A.waitFor('bye');
  console.log(`  ✓ A 收到 bye，from=${bye.from}`);

  console.log('\n[9] B 断开连接，A 应收到 peer-left');
  // B 已 bye 出房，这里重新加入再断线，验证掉线通知
  B.send({ action: 'join', room: ROOM, uid: 'bob' });
  await B.waitFor('joined');
  await A.waitFor('peer-joined');
  B.ws.close();
  const left = await A.waitFor('peer-left', () => true, 6000);
  console.log(`  ✓ A 收到 peer-left: ${left.peerId}`);

  A.ws.close();
  console.log('\n=== P2P 信令时序全部通过：主叫判定、双向中继、掉线通知均正确 ===\n');
  process.exit(0);
}

main().catch((err) => {
  console.error('\n=== P2P 信令测试失败 ===');
  console.error(err.message);
  process.exit(1);
});
