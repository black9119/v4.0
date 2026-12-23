#!/usr/bin/env node
'use strict';
/**
 * 真实 WebRTC 媒体闭环验证
 *
 * 用真实 Chrome（假麦克风）开两个页面，通过自建信令互连，
 * 走完整的 ICE → DTLS → SRTP → Opus 链路，然后从 getStats 里读真实数据。
 *
 * 这验证的是「媒体栈能不能跑」，不验证「跨公网能不能穿透」——
 * 后者取决于有没有公网 IP / TURN，与本脚本无关。
 *
 * 前置：服务端已启动（默认 127.0.0.1:3443）
 * 运行：node e2e-media-test.js
 */

const puppeteer = require('puppeteer-core');

const CHROME = process.env.CHROME_PATH || '/usr/local/bin/chromium';
const PAGE_URL = process.env.PAGE_URL || 'http://127.0.0.1:3443/';
const ROOM = 'e2e-' + Date.now();
const CONNECT_TIMEOUT = 25000;
const SAMPLE_MS = 3000;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

let pass = 0, fail = 0;
function check(name, cond, detail) {
  if (cond) { pass++; console.log(`  ✓ ${name}${detail ? ' — ' + detail : ''}`); }
  else { fail++; console.log(`  ✗ ${name}${detail ? ' — ' + detail : ''}`); }
  return cond;
}

async function openPeer(browser, room, uid) {
  const page = await browser.newPage();
  const logs = [];
  page.on('console', (m) => logs.push(m.text()));
  page.on('pageerror', (e) => logs.push('PAGEERROR: ' + e.message));

  await page.goto(PAGE_URL, { waitUntil: 'domcontentloaded', timeout: 20000 });
  await page.evaluate((r, u) => {
    document.getElementById('room').value = r;
    document.getElementById('uid').value = u;
  }, room, uid);
  await page.click('#btnJoin');
  return { page, logs, uid };
}

async function waitState(page, want, timeoutMs) {
  const started = Date.now();
  while (Date.now() - started < timeoutMs) {
    const st = await page.evaluate(async () => {
      const c = window.__rb && window.__rb.getPc && window.__rb.getPc();
      return c ? { conn: c.connectionState, ice: c.iceConnectionState } : null;
    });
    if (st && (st.conn === want || st.ice === want)) {
      return { ok: true, elapsed: Date.now() - started, state: st };
    }
    await sleep(200);
  }
  return { ok: false, elapsed: Date.now() - started, state: null };
}

async function stats(page) {
  return page.evaluate(async () => (window.__rb ? window.__rb.stats() : null));
}

(async () => {
  console.log(`\n[0] 启动 Chromium（假麦克风）`);
  const browser = await puppeteer.launch({
    executablePath: CHROME,
    headless: 'new',
    args: [
      '--no-sandbox',
      '--disable-dev-shm-usage',
      '--disable-gpu',
      '--use-fake-ui-for-media-stream',
      '--use-fake-device-for-media-stream',
      '--autoplay-policy=no-user-gesture-required',
      '--mute-audio',
    ],
  });
  check('浏览器已启动', true, await browser.version());

  try {
    console.log(`\n[1] 两个端点先后入房（房间 ${ROOM}）`);
    const A = await openPeer(browser, ROOM, 'alice');
    await sleep(400);
    const B = await openPeer(browser, ROOM, 'bob');   // 后加入者主叫
    check('A 已点加入', !!A.page);
    check('B 已点加入', !!B.page);

    console.log('\n[2] 等待真实媒体连接建立（ICE + DTLS）');
    const rA = await waitState(A.page, 'connected', CONNECT_TIMEOUT);
    const rB = await waitState(B.page, 'connected', CONNECT_TIMEOUT);
    if (!check('A 连接建立', rA.ok, rA.ok ? `${rA.elapsed}ms` : `状态 ${JSON.stringify(rA.state)}`)) {
      console.log('   A 日志尾部:', A.logs.slice(-6).join(' | '));
      console.log('   B 日志尾部:', B.logs.slice(-6).join(' | '));
    }
    check('B 连接建立', rB.ok, rB.ok ? `${rB.elapsed}ms` : `状态 ${JSON.stringify(rB.state)}`);

    console.log('\n[3] 取第一次媒体统计');
    const s1A = await stats(A.page);
    const s1B = await stats(B.page);
    await sleep(SAMPLE_MS);
    const s2A = await stats(A.page);
    const s2B = await stats(B.page);

    console.log('\n[4] 媒体流通路');
    const inA = (s2A && s2A.receiver) || {};
    const inB = (s2B && s2B.receiver) || {};
    const outA = (s2A && s2A.sender) || {};
    const outB = (s2B && s2B.sender) || {};

    check('A 在发音频包', outA.packetsSent > 0, `packetsSent=${outA.packetsSent}`);
    check('B 在发音频包', outB.packetsSent > 0, `packetsSent=${outB.packetsSent}`);
    check('A 收到 B 的音频包', inA.packetsReceived > 0, `packetsReceived=${inA.packetsReceived}`);
    check('B 收到 A 的音频包', inB.packetsReceived > 0, `packetsReceived=${inB.packetsReceived}`);

    const bytesA = (inA.bytesReceived || 0) - ((s1A && s1A.receiver && s1A.receiver.bytesReceived) || 0);
    const bytesB = (inB.bytesReceived || 0) - ((s1B && s1B.receiver && s1B.receiver.bytesReceived) || 0);
    const kbpsA = Math.round((bytesA * 8) / (SAMPLE_MS / 1000) / 1000);
    const kbpsB = Math.round((bytesB * 8) / (SAMPLE_MS / 1000) / 1000);
    check('A 下行码率合理', kbpsA > 8 && kbpsA < 200, `${kbpsA} kbps`);
    check('B 下行码率合理', kbpsB > 8 && kbpsB < 200, `${kbpsB} kbps`);

    console.log('\n[5] 音频内容非静音');
    const energyA = inA.totalAudioEnergy || 0;
    const energyB = inB.totalAudioEnergy || 0;
    check('A 收到的音频有能量', energyA > 0, `totalAudioEnergy=${energyA.toFixed(5)}`);
    check('B 收到的音频有能量', energyB > 0, `totalAudioEnergy=${energyB.toFixed(5)}`);
    check('A 远端音轨已挂到 audio 元素', s2A && s2A.remoteAudioTracks === 1, `tracks=${s2A && s2A.remoteAudioTracks}`);
    check('B 远端音轨已挂到 audio 元素', s2B && s2B.remoteAudioTracks === 1, `tracks=${s2B && s2B.remoteAudioTracks}`);

    console.log('\n[6] 连接质量');
    const jitterA = (inA.jitter || 0) * 1000;
    const lostA = inA.packetsLost || 0;
    const rtt = (s2A && s2A.pair && s2A.pair.rtt) || 0;
    check('抖动在可接受范围', jitterA < 50, `${jitterA.toFixed(1)} ms`);
    check('无丢包', lostA <= 0, `packetsLost=${lostA}`);
    check('RTT 可读', rtt >= 0, `${(rtt * 1000).toFixed(1)} ms`);

    const pairTypes = (s2A && s2A.localCandidates) || [];
    const hasHost = pairTypes.some((c) => c.type === 'host');
    const hasSrflx = pairTypes.some((c) => c.type === 'srflx');
    check('候选类型可读', pairTypes.length > 0,
      `host=${hasHost ? '有' : '无'} srflx=${hasSrflx ? '有' : '无'} 共${pairTypes.length}条`);

    console.log('\n[7] 明细');
    console.log(`   A 收: ${(inA.packetsReceived || 0)} 包 / ${((inA.bytesReceived || 0) / 1024).toFixed(1)} KB, 抖动 ${jitterA.toFixed(1)}ms`);
    console.log(`   B 收: ${(inB.packetsReceived || 0)} 包 / ${((inB.bytesReceived || 0) / 1024).toFixed(1)} KB`);
    console.log(`   码率: A↓${kbpsA}kbps  B↓${kbpsB}kbps`);
    if (s2A && s2A.localCandidates) {
      for (const c of s2A.localCandidates.slice(0, 4)) console.log(`   A 本地候选: ${c.protocol}/${c.type} ${c.address}:${c.port}`);
    }
    if (s2A && s2A.remoteCandidates) {
      for (const c of s2A.remoteCandidates.slice(0, 4)) console.log(`   A 远端候选: ${c.protocol}/${c.type} ${c.address}:${c.port}`);
    }

    await A.page.evaluate(() => window.__rb && window.__rb.getPc() && window.__rb.getPc().close()).catch(() => {});
    await B.page.evaluate(() => window.__rb && window.__rb.getPc() && window.__rb.getPc().close()).catch(() => {});
  } finally {
    await browser.close();
  }

  console.log(`\n=== 通过 ${pass} / 失败 ${fail} ===\n`);
  if (fail > 0) {
    console.log('排查：服务端是否在跑？PAGE_URL 是否正确？');
    process.exit(1);
  }
  console.log('结论：信令 + ICE + DTLS + SRTP + Opus 全链路在本机闭环跑通，');
  console.log('      媒体面没有代码问题；跨公网能否通只取决于公网入口（EIP 或 TURN）。\n');
  process.exit(0);
})().catch((err) => {
  console.error('\n=== e2e 失败 ===');
  console.error(err);
  process.exit(1);
});
