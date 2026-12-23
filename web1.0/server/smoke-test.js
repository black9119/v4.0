'use strict';
/**
 * 控制面冒烟测试：验证 worker / router / WebRtcTransport / 端口分配是否正常
 * 不涉及真实媒体传输，只验证 SFU 服务端本身能不能在这台机器上跑起来
 *
 * 运行：node smoke-test.js
 */

const mediasoup = require('mediasoup');
const { execSync } = require('child_process');
const { stunProbe } = require('./server');

const RTC_MIN = 40000;
const RTC_MAX = 40200;

const result = { steps: [], ok: false };

function step(name, detail) {
  result.steps.push({ name, ok: true, detail });
  console.log(`  ✓ ${name}${detail ? ' — ' + detail : ''}`);
}

async function main() {
  const t0 = Date.now();

  console.log('\n[1] 环境');
  const nodeV = process.version;
  step('Node', nodeV);
  step('mediasoup', mediasoup.version);

  console.log('\n[2] Worker 启动');
  const worker = await mediasoup.createWorker({
    logLevel: 'warn',
    rtcMinPort: RTC_MIN,
    rtcMaxPort: RTC_MAX,
  });
  step('worker 运行中', `pid=${worker.pid}`);
  worker.on('died', () => { console.error('  ✗ worker died'); });

  console.log('\n[3] Router');
  const router = await worker.createRouter({
    mediaCodecs: [{ kind: 'audio', mimeType: 'audio/opus', clockRate: 48000, channels: 2 }],
  });
  step('router 创建', router.id);

  console.log('\n[4] 公网映射探测（诊断）');
  const mapped = await stunProbe();
  if (mapped) {
    step('UDP 出网可用', `STUN 映射 ${mapped.ip}:${mapped.port}`);
  } else {
    result.steps.push({ name: 'UDP 出网', ok: false, detail: 'STUN 无响应' });
    console.log('  ✗ UDP 出网受限，STUN 无响应');
  }

  console.log('\n[5] WebRtcTransport 创建（模拟真实通话的传输层）');
  const transport = await router.createWebRtcTransport({
    listenInfos: [
      { protocol: 'udp', ip: '0.0.0.0', announcedAddress: '127.0.0.1', portRange: { min: RTC_MIN, max: RTC_MAX } },
      { protocol: 'tcp', ip: '0.0.0.0', announcedAddress: '127.0.0.1', portRange: { min: RTC_MIN, max: RTC_MAX } },
    ],
    initialAvailableOutgoingBitrate: 32000,
    enableSctp: false,
  });
  step('transport 创建', transport.id);
  step('DTLS 角色', transport.dtlsParameters.role);
  step('ICE 候选数', String(transport.iceCandidates.length));
  for (const c of transport.iceCandidates) {
    step(`  ICE 候选 ${c.protocol.toUpperCase()}`, `${c.ip}:${c.port} (${c.type})`);
  }

  const udpOk = transport.iceCandidates.some(
    (c) => c.protocol === 'udp' && c.port >= RTC_MIN && c.port <= RTC_MAX
  );
  if (udpOk) step('UDP 端口落在配置区间', `${RTC_MIN}-${RTC_MAX}`);
  else throw new Error('UDP 候选端口不在配置区间');

  console.log('\n[6] 端口实际监听状态');
  try {
    const out = execSync(`ss -lunp 2>/dev/null | grep -E ':4(0[0-9]{3})' | head -5 || true`).toString().trim();
    step('UDP 监听', out || '（ss 无输出，可能容器内看不到）');
  } catch (_) {
    step('UDP 监听', 'ss 不可用');
  }

  console.log('\n[7] 媒体参数协商能力');
  const caps = router.rtpCapabilities;
  const opus = caps.codecs.find((c) => c.mimeType.toLowerCase() === 'audio/opus');
  step('Opus 编码可用', `pt=${opus.preferredPayloadType}, clock=${opus.clockRate}, ch=${opus.channels}`);

  console.log('\n[8] 资源占用');
  try {
    const mem = execSync(`ps -o rss= -p ${worker.pid} 2>/dev/null || echo 0`).toString().trim();
    step('worker 内存', `${(Number(mem) / 1024).toFixed(1)} MB`);
  } catch (_) {}

  transport.close();
  router.close();
  await worker.close();

  const cost = Date.now() - t0;
  result.ok = true;
  console.log(`\n=== 控制面冒烟测试通过，耗时 ${cost}ms ===\n`);
  console.log('注意：此测试只证明 SFU 服务端进程可正常运行，');
  console.log('真实通话还需要公网可达的 UDP 入口（独立公网IP + 放行端口）。\n');
  process.exit(0);
}

main().catch((err) => {
  console.error('\n=== 冒烟测试失败 ===');
  console.error(err);
  process.exit(1);
});
