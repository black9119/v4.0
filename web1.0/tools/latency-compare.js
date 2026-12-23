#!/usr/bin/env node
'use strict';
/**
 * 两条链路并排对比：P2P 直连 vs SFU 转发（同机、同打点法）
 *
 * 运行：node latency-compare.js p2p
 *       node latency-compare.js sfu
 *       DURATION=25000 node latency-compare.js sfu
 */
const puppeteer = require('puppeteer-core');

const CHROME = process.env.CHROME_PATH || '/usr/local/bin/chromium';
const BASE = process.env.PAGE_URL || 'http://127.0.0.1:3443';
const MODE = (process.argv[2] || 'p2p').toLowerCase();
const DURATION = Number(process.env.DURATION || 26000);
const PAGE = MODE === 'sfu' ? '/latency-sfu.html' : '/latency.html';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function openPeer(browser, freq, uid, room) {
  const page = await browser.newPage();
  const logs = [];
  page.on('console', (m) => logs.push(m.text()));
  page.on('pageerror', (e) => logs.push('PAGEERROR: ' + e.message));
  await page.goto(`${BASE}${PAGE}?silent=1&freq=${freq}`, { waitUntil: 'domcontentloaded' });
  await page.evaluate((r, u) => {
    document.getElementById('room').value = r;
    document.getElementById('uid').value = u;
  }, room, uid);
  await page.click('#btnJoin');
  return { page, logs, uid };
}

(async () => {
  const room = MODE + '-' + Date.now();
  console.log(`\n[${MODE.toUpperCase()}] 页面 ${PAGE}，房间 ${room}，测量 ${DURATION / 1000}s\n`);

  const browser = await puppeteer.launch({
    executablePath: CHROME,
    headless: 'new',
    args: [
      '--no-sandbox', '--disable-dev-shm-usage', '--disable-gpu',
      '--use-fake-ui-for-media-stream', '--use-fake-device-for-media-stream',
      '--autoplay-policy=no-user-gesture-required', '--mute-audio',
    ],
  });

  try {
    const A = await openPeer(browser, 1000, 'alice', room);
    await sleep(1200);
    const B = await openPeer(browser, 1400, 'bob', room);

    const deadline = Date.now() + 30000;
    let connected = false;
    while (Date.now() < deadline) {
      const s = await B.page.evaluate(() => (window.__lat ? window.__lat.summary() : { n: 0 }));
      if (s.n > 0) { connected = true; break; }
      await sleep(1000);
    }
    if (!connected) {
      console.log('链路没通，B 端日志：');
      console.log(B.logs.slice(-12).join('\n'));
      console.log('A 端日志：');
      console.log(A.logs.slice(-6).join('\n'));
      process.exitCode = 1;
      return;
    }
    console.log('链路已通，正式采集…');

    await sleep(DURATION);

    const [sa, sb] = await Promise.all([
      A.page.evaluate(() => window.__lat.summary()),
      B.page.evaluate(() => window.__lat.summary()),
    ]);
    const fmt = (t, s) =>
      `${t}: 中位 ${s.median} ms | 最小 ${s.min} | P95 ${s.p95} | 最大 ${s.max} | n=${s.n} | NetEq ${s.neteqMs}ms | RTT ${s.rttMs}ms`;
    console.log('\n' + fmt('A→B', sb));
    console.log(fmt('B→A', sa));
  } finally {
    await browser.close();
  }
})();
