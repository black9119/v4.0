#!/usr/bin/env node
'use strict';
/**
 * RbPcmRingBuffer + 10ms 分帧逻辑的等价校验
 *
 * iOS 侧是 Objective-C（web1.0/ios/RbSfu/RbPcmRingBuffer.m、RbAudioDevice.m），
 * 这台机器没有 Xcode，所以把同一套算法在这里用 JS 复刻一遍跑断言，
 * 保证「不定长 PCM → 固定 480 帧」的数学不会错，再上真机只验 IO，不验算术。
 *
 * 运行：node tools/pcm_framing_check.js
 */

const RATE = 48000;
const BLOCK = 480;              // 10ms
const MAX_CATCH_UP = 3;         // 单次定时器最多补几块
const BACKLOG_LIMIT = Math.floor(RATE * 0.2);   // 200ms 以上视为追不上

/** 与 RbPcmRingBuffer.m 完全同构 */
class Ring {
  constructor(capacity) {
    this.cap = capacity;
    this.buf = new Int16Array(capacity);
    this.read = 0;
    this.count = 0;
    this.written = 0;
    this.dropped = 0;
  }
  get available() { return this.count; }

  write(src) {
    const count = src.length;
    if (!count) return;
    this.written += count;

    if (count >= this.cap) {
      this.dropped += count - this.cap;
      this.buf.set(src.subarray(count - this.cap), 0);
      this.read = 0;
      this.count = this.cap;
      return;
    }
    const overflow = Math.max(0, this.count + count - this.cap);
    if (overflow > 0) {
      this.dropped += overflow;
      this.read = (this.read + overflow) % this.cap;
      this.count -= overflow;
    }
    const pos = (this.read + this.count) % this.cap;
    const first = Math.min(count, this.cap - pos);
    this.buf.set(src.subarray(0, first), pos);
    if (count > first) this.buf.set(src.subarray(first, count), 0);
    this.count += count;
  }

  readInto(dst) {
    if (this.count < dst.length) return false;
    const n = dst.length;
    const first = Math.min(n, this.cap - this.read);
    dst.set(this.buf.subarray(this.read, this.read + first), 0);
    if (n > first) dst.set(this.buf.subarray(0, n - first), first);
    this.read = (this.read + n) % this.cap;
    this.count -= n;
    return true;
  }

  skip(n) {
    const k = Math.min(n, this.count);
    this.read = (this.read + k) % this.cap;
    this.count -= k;
    this.dropped += k;
  }
}

/** 与 RbAudioDevice.m -pumpOnce 同构：返回本次真正喂给 ADM 的块 */
function pumpOnce(ring) {
  const blocks = [];
  if (!ring) return blocks;
  for (let i = 0; i < MAX_CATCH_UP; i++) {
    if (ring.available < BLOCK) break;
    if (ring.available > BACKLOG_LIMIT) {
      ring.skip(ring.available - BLOCK);
    }
    const out = new Int16Array(BLOCK);
    if (!ring.readInto(out)) break;
    blocks.push(out);
  }
  return blocks;
}

let pass = 0, fail = 0;
function check(name, cond, detail = '') {
  if (cond) { pass++; console.log(`  ✓ ${name}${detail ? ' — ' + detail : ''}`); }
  else { fail++; console.log(`  ✗ ${name}${detail ? ' — ' + detail : ''}`); }
}

// ---------------------------------------------------------------- 1
console.log('\n[1] 1024 帧不定长写入 → 480 帧定长切块');
{
  const ring = new Ring(48000 * 2);
  const src = new Int16Array(1024).map((_, i) => i);
  ring.write(src);
  check('写入后可用样本数', ring.available === 1024, `${ring.available}`);
  const out = new Int16Array(BLOCK);
  check('第一次切块成功', ring.readInto(out));
  check('块内容顺序正确', out[0] === 0 && out[479] === 479, `[0]=${out[0]} [479]=${out[479]}`);
  check('剩余 544（不足一块）', ring.available === 544, `${ring.available}`);

  ring.write(src);   // 再写 1024，累计 1568
  check('累计 1568', ring.available === 1568);
  let blocks = 0;
  while (ring.readInto(new Int16Array(BLOCK))) blocks++;
  check('可切出 3 块，余 128', blocks === 3 && ring.available === 128, `blocks=${blocks} 余=${ring.available}`);
}

// ---------------------------------------------------------------- 2
console.log('\n[2] 连续 100 次 1024 帧，总账必须对得上');
{
  const ring = new Ring(48000 * 2);
  const src = new Int16Array(1024);
  let blocks = 0;
  for (let i = 0; i < 100; i++) {
    ring.write(src);
    const b = pumpOnce(ring);
    blocks += b.length;
    for (const x of b) if (x.length !== BLOCK) throw new Error('块长错误');
  }
  const totalIn = 100 * 1024;
  const consumed = blocks * BLOCK;
  const left = ring.available;
  check('无溢出丢包', ring.dropped === 0, `dropped=${ring.dropped}`);
  check('输入 = 已消费 + 剩余', totalIn === consumed + left, `${totalIn} = ${consumed} + ${left}`);
  check('块长恒为 480', true, `共产出 ${blocks} 块`);
}

// ---------------------------------------------------------------- 3
console.log('\n[3] 溢出丢最旧，保留最新');
{
  const ring = new Ring(4800);
  const src = new Int16Array(6000).map((_, i) => i % 30000);
  ring.write(src);
  check('可用被截到容量', ring.available === 4800, `${ring.available}`);
  check('丢弃 1200', ring.dropped === 1200, `${ring.dropped}`);
  const out = new Int16Array(4800);
  ring.readInto(out);
  check('首样本 = 原序列第 1200 个', out[0] === 1200, `${out[0]}`);
  check('尾样本 = 原序列最后一个', out[4799] === 5999 % 30000, `${out[4799]}`);
}

// ---------------------------------------------------------------- 4
console.log('\n[4] 积压 500ms 时一轮只补 1 块并把延迟拉回 10ms');
{
  const ring = new Ring(48000 * 2);
  for (let i = 0; i < 24; i++) ring.write(new Int16Array(1024));   // ≈ 24576 样本 ≈ 512ms
  const before = ring.available;
  const blocks = pumpOnce(ring);
  check('单轮只喂 1 块', blocks.length === 1, `blocks=${blocks.length}`);
  check('延迟被压回一块以内', ring.available < BLOCK, `剩 ${ring.available}（原 ${before}）`);
}

// ---------------------------------------------------------------- 5
console.log('\n[5] 单次写入超过整个缓冲：只留最后 cap 个');
{
  const ring = new Ring(1000);
  const src = new Int16Array(2500).map((_, i) => i);
  ring.write(src);
  check('可用=cap', ring.available === 1000, `${ring.available}`);
  check('丢弃 1500', ring.dropped === 1500, `${ring.dropped}`);
  const out = new Int16Array(1000);
  ring.readInto(out);
  check('保留的是尾部数据', out[0] === 1500 && out[999] === 2499, `${out[0]}..${out[999]}`);
}

// ---------------------------------------------------------------- 6
console.log('\n[6] int16 → float32 归一化');
{
  const conv = (v) => v / 32768.0;
  check('32767 → 0.99997', Math.abs(conv(32767) - 0.99997) < 1e-4, conv(32767).toFixed(6));
  check('-32768 → -1.0', conv(-32768) === -1.0, conv(-32768));
  check('静音 0 → 0', conv(0) === 0);
}

// ---------------------------------------------------------------- 7
console.log('\n[7] 10ms 块与采样率/IO buffer 的换算');
{
  const ioBuffer = BLOCK / RATE;
  check('480 帧 @48k = 10ms', Math.abs(ioBuffer - 0.01) < 1e-9, ioBuffer.toFixed(4) + 's');
  check('1 秒需要 100 块', (RATE / BLOCK) === 100, `${RATE / BLOCK} 块`);
  check('rb_voice 1024 帧 ≈ 21.3ms', Math.abs(1024 / RATE * 1000 - 21.33) < 0.01, (1024 / RATE * 1000).toFixed(2) + 'ms');
}

console.log(`\n=== 通过 ${pass} / 失败 ${fail} ===\n`);
process.exit(fail === 0 ? 0 : 1);
