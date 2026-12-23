#!/usr/bin/env node
'use strict';
/**
 * 端到端延迟测量（本机闭环，真实 Chrome + 真实 WebRTC 媒体链路）
 *
 * 两个页面各发一个不同频率的短音（1000Hz / 1400Hz），对端在播放链路上检测到达时刻，
 * 量出来的是「嘴到耳」：采集 → 编码 → 网络 → 抖动缓冲 → 解码 → 播放。
 *
 * 运行：node latency-test.js
 * 参数：ROOM=xxx DURATION=25000 node latency-test.js
 */

const puppeteer = require('puppeteer-core');

const CHROME = process.env.CHROME_PATH || '/usr/local/bin/chromium';
const BASE = process.env.PAGE_URL || 'http://127.0.0.1:3443';
const ROOM = process.env.ROOM || 'lat-' + Date.now();
const DURATION = Number(process.env.DURATION || 26000);

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function openPeer(browser, freq, uid) {
  const page = await browser.newPage();
  const logs = [];
  page.on('console', (m) => logs.push(m.text()));
  page.on('pageerror', (e) => logs.push('PAGEERROR: ' + e.message));
  await page.goto(`${BASE}/latency.html?silent=1&freq=${freq}`, { waitUntil: 'domcontentloaded' });
  await page.evaluate((r, u) => {
    document.getElementById('room').value = r;
    document.getElementById('uid').value = u;
  }, ROOM, uid);
  await page.click('#btnJoin');
  return { page, logs, uid };
}

(async () => {
  console.log(`\n房间 ${ROOM}，测量时长 ${DURATION / 1000}s\n`);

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

  try {
    const A = await openPeer(browser, 1000, 'alice');
    await sleep(500);
    const B = await openPeer(browser, 1400, 'bob');

    // 等链路通（出现第一个样本即视为通）
    const deadline = Date.now() + 25000;
    let connected = false;
    while (Date.now() < deadline) {
      const s = await B.page.evaluate(() => (window.__lat ? window.__lat.summary() : { n: 0 }));
      if (s.n > 0) { connected = true; break; }
      await sleep(1000);
    }
    console.log(connected ? '链路已通，开始采集样本…' : '等待中（还没样本）');

    await sleep(DURATION);

    const [sa, sb] = await Promise.all([
      A.page.evaluate(() => (window.__lat ? window.__lat.summary() : { n: 0 })),
      B.page.evaluate(() => (window.__lat ? window.__lat.summary() : { n: 0 })),
    ]);

    console.log('\n=== A 侧（发 1000Hz，测 1400Hz）===');
    console.log(JSON.stringify(sa, null, 2));
    console.log('\n=== B 侧（发 1400Hz，测 1000Hz）===');
    console.log(JSON.stringify(sb, null, 2));

    const both = [sa, sb].filter((s) => s.n > 0);
    if (!both.length) {
      console.log('\n没有拿到样本。A 日志尾部:');
      console.log(A.logs.slice(-12).join('\n'));
      console.log('B 日志尾部:');
      console.log(B.logs.slice(-12).join('\n'));
      process.exitCode = 1;
    } else {
      const med = both.reduce((a, s) => a + s.median, 0) / both.length;
      console.log(`\n【结论】单程嘴到耳延迟（不含变声算法缓冲）中位 ≈ ${med.toFixed(1)} ms`);
      console.log('        含 MeanVC2 算法缓冲 230ms 后的整通延迟 ≈ ' + (med + 230).toFixed(0) + ' ms');
    }
  } finally {
    await browser.close();
  }
})().catch((e) => { console.error(e); process.exit(1); });
