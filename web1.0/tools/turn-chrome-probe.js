#!/usr/bin/env node
'use strict';
/**
 * 让真实 Chrome 只做 ICE 收集，把候选和「候选错误」原样打印出来。
 * 用来定位 relay-only 为什么一个候选都没有。
 *
 * 运行：node turn-chrome-probe.js
 */

const puppeteer = require('puppeteer-core');
const CHROME = process.env.CHROME_PATH || '/usr/local/bin/chromium';
const PAGE_URL = process.env.PAGE_URL || 'http://127.0.0.1:3443/';

(async () => {
  const browser = await puppeteer.launch({
    executablePath: CHROME,
    headless: 'new',
    args: ['--no-sandbox', '--disable-dev-shm-usage', '--disable-gpu'],
  });
  const page = await browser.newPage();
  await page.goto(PAGE_URL, { waitUntil: 'domcontentloaded' });

  const result = await page.evaluate(async () => {
    const cfgResp = await fetch('/ice?uid=probe').then((r) => r.json());
    const out = { iceServers: cfgResp.iceServers, policy: cfgResp.iceTransportPolicy, candidates: [], errors: [], states: [] };

    const pc = new RTCPeerConnection({
      iceServers: cfgResp.iceServers,
      iceTransportPolicy: cfgResp.iceTransportPolicy,
    });

    pc.onicecandidate = (e) => {
      if (e.candidate) {
        out.candidates.push({
          type: e.candidate.type,
          protocol: e.candidate.protocol,
          address: e.candidate.address,
          port: e.candidate.port,
        });
      } else {
        out.gatheringDone = true;
      }
    };
    pc.onicecandidateerror = (e) => {
      out.errors.push({ code: e.errorCode, text: e.errorText, url: e.url, address: e.address, port: e.port });
    };
    pc.onicegatheringstatechange = () => out.states.push(pc.iceGatheringState);

    pc.addTransceiver('audio', { direction: 'sendrecv' });
    await pc.setLocalDescription(await pc.createOffer());

    await new Promise((resolve) => {
      const t = setTimeout(resolve, 8000);
      pc.onicegatheringstatechange = () => {
        out.states.push(pc.iceGatheringState);
        if (pc.iceGatheringState === 'complete') { clearTimeout(t); resolve(); }
      };
    });

    out.finalGatheringState = pc.iceGatheringState;
    out.sdpHasRelay = /typ relay/.test(pc.localDescription ? pc.localDescription.sdp : '');
    pc.close();
    return out;
  });

  console.log('ICE 配置策略:', result.policy, '| 服务器数:', result.iceServers.length);
  console.log('收集状态:', result.states.join(' → '), '| 最终:', result.finalGatheringState);
  console.log(`候选 ${result.candidates.length} 条:`);
  for (const c of result.candidates) console.log(`   ${c.protocol}/${c.type} ${c.address}:${c.port}`);
  if (result.errors.length) {
    console.log(`候选错误 ${result.errors.length} 条:`);
    for (const e of result.errors) console.log(`   code=${e.code} ${e.text} ← ${e.url} (${e.address}:${e.port})`);
  } else {
    console.log('候选错误: 无');
  }
  console.log('SDP 里出现 typ relay:', result.sdpHasRelay);

  await browser.close();
})().catch((e) => { console.error(e); process.exit(1); });
