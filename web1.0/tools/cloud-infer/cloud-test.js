#!/usr/bin/env node
'use strict';
/**
 * 云侧推理 端到端延迟测量
 *
 * 页面自己发 1000Hz 打点音 → 上行到网关 → Python 跑真实 ONNX 链 → 回来播放，
 * 播放侧检测到达时刻。量的是「本机采集 → 上行 → 云推理 → 下行 → 播放」全程。
 *
 * 运行：DURATION=30000 node cloud-test.js
 */
const puppeteer = require('puppeteer-core');

const CHROME = process.env.CHROME_PATH || '/usr/local/bin/chromium';
const PAGE = process.env.PAGE_URL || 'http://127.0.0.1:3500/';
const DURATION = Number(process.env.DURATION || 30000);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

(async () => {
  console.log(`\n云侧推理测量，页面 ${PAGE}，时长 ${DURATION / 1000}s\n`);
  const browser = await puppeteer.launch({
    executablePath: CHROME,
    headless: 'new',
    args: [
      '--no-sandbox', '--disable-dev-shm-usage', '--disable-gpu',
      '--autoplay-policy=no-user-gesture-required', '--mute-audio',
    ],
  });

  try {
    const page = await browser.newPage();
    page.on('pageerror', (e) => console.log('PAGEERROR', e.message));
    page.on('console', (m) => { if (m.type() === 'error') console.log('CONSOLE', m.text()); });
    await page.goto(PAGE, { waitUntil: 'domcontentloaded' });
    await page.click('#btnStart');
    console.log('已开始，等首块推理（模型加载约 1~2s）…');

    const deadline = Date.now() + 30000;
    let first = false;
    while (Date.now() < deadline) {
      const s = await page.evaluate(() => (window.__cloud ? window.__cloud.summary() : { n: 0 }));
      if (s.n > 0) { first = true; break; }
      await sleep(1000);
    }
    console.log(first ? '检测到首个样本，开始正式采集…' : '仍未出现样本（链路没通）');

    await sleep(DURATION);

    const summary = await page.evaluate(() => window.__cloud.summary());
    const stats = await (await fetch(new URL('/stats', PAGE).toString())).json();
    console.log('\n=== 结果 ===');
    console.log('端到端延迟: 中位 ' + summary.median + ' ms | 最小 ' + summary.min +
                ' | P95 ' + summary.p95 + ' | 最大 ' + summary.max + ' | 样本 ' + summary.n);
    console.log('播放欠载次数: ' + summary.underruns);
    console.log('服务端单块推理: 均值 ' + stats.avgMs + ' ms | 最大 ' + stats.maxMs +
                ' ms | 块数 ' + stats.chunks + ' | 实时倍率 ' + stats.realtimeFactor);
    await page.click('#btnStop');
  } finally {
    await browser.close();
  }
})();
