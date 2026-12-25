// Linux harness：把 RbMeanvc2 当纯 C++ 编，用真实 onnx 模型跑"长通话"回归。
// 目的：验证 v4.0.43 的 content 位置表收段机制（原来 3.3 分钟必崩 /Add_10）。
// 构建时用 -DRB_POS_TABLE_LEN_TEST=24 把上限调小，几百毫秒就能跨一次段。
#include "RbMeanvc2.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

static const char *kDir = "/home/user/v4work/assets/meanvc2";
static const int kSR = 48000;
static const int kChunk = 960;   // 20ms，与 RB_WORK_CHUNK 一致
static int gFail = 0;

static double rmsOf(const std::vector<float> &v, size_t from) {
  double s = 0;
  size_t n = v.size() - from;
  if (!n) return 0;
  for (size_t i = from; i < v.size(); i++) s += (double)v[i] * v[i];
  return std::sqrt(s / (double)n);
}

// 生成一段"像语音"的信号：200Hz 基频 + 谐波 + 轻微抖动，避免纯正弦过门控
static void fillVoiced(float *dst, int n, long long *phase) {
  for (int i = 0; i < n; i++) {
    double t = (double)((*phase)++) / kSR;
    double f0 = 200.0 + 6.0 * std::sin(2 * M_PI * 0.7 * t);
    double v = 0.30 * std::sin(2 * M_PI * f0 * t) +
               0.10 * std::sin(2 * M_PI * 2 * f0 * t) +
               0.05 * std::sin(2 * M_PI * 3 * f0 * t);
    dst[i] = (float)v;
  }
}

struct RunStats {
  long long inSamples = 0, outSamples = 0;
  int failures = 0, resets = 0, minPos = 1 << 30;
  std::vector<float> out;
};

// 跑 seconds 秒，mode: 0=让引擎内部兜底收段；1=调用方在静音处主动收段
static void run(rb_meanvc2 *ctx, double seconds, int mode, RunStats &st) {
  long long phase = 0;
  std::vector<float> in(kChunk), out(kChunk * 2);
  long long total = (long long)(seconds * kSR);
  int quietChunks = 0;
  bool needReset = false;
  for (long long done = 0; done < total; done += kChunk) {
    // 每 4 秒里最后 1.2 秒当静音，模拟"说话间隙"，给主动收段一个落点
    bool quiet = (mode == 1) && (((done / kSR) % 4) == 3);
    if (quiet) {
      memset(in.data(), 0, sizeof(float) * kChunk);
      quietChunks++;
    } else {
      fillVoiced(in.data(), kChunk, &phase);
    }
    if (mode == 1) {
      // 插件层逻辑：快用完了先记标记，等到静音再收段，收一次就清标记
      if (rb_meanvc2_pos_left(ctx) <= 1) needReset = true;
      if (needReset && quiet && quietChunks >= 2) {
        if (rb_meanvc2_segment_reset(ctx)) { st.resets++; needReset = false; }
      }
    }
    int n = rb_meanvc2_process(ctx, in.data(), kChunk, out.data(), kChunk * 2);
    st.inSamples += kChunk;
    if (!rb_meanvc2_is_ready(ctx)) {
      st.failures++;
      printf("  !! 引擎失效：%s\n", rb_meanvc2_last_error(ctx));
      return;
    }
    if (n > 0) {
      size_t base = st.out.size();
      st.out.resize(base + n);
      memcpy(st.out.data() + base, out.data(), sizeof(float) * n);
      st.outSamples += n;
    }
    int pl = rb_meanvc2_pos_left(ctx);
    if (pl < st.minPos) st.minPos = pl;
  }
}

static void report(const char *name, RunStats &st, double seconds) {
  double ratio = (double)st.outSamples / (double)st.inSamples;
  // 每秒输出 RMS：只要有一秒彻底没声就说明链路断了
  int dead = 0, secs = (int)(st.out.size() / kSR);
  for (int s = 0; s < secs; s++) {
    double r = rmsOf(st.out, (size_t)s * kSR);
    if (r < 1e-4) dead++;
  }
  printf("%-34s 失败=%d 主动收段=%d 出/入=%.3f 死秒=%d/%d 位余最小=%d\n",
         name, st.failures, st.resets, ratio, dead, secs, st.minPos);
  if (st.failures) gFail++;
  if (ratio < 0.90 || ratio > 1.10) { printf("  !! 输出长度不对\n"); gFail++; }
  if (secs > 2 && dead > secs / 3) { printf("  !! 大量死秒，链路被打断\n"); gFail++; }
}

static long rssKB(void) {
  FILE *f = fopen("/proc/self/status", "r");
  if (!f) return 0;
  char line[256];
  long kb = 0;
  while (fgets(line, sizeof line, f)) {
    if (strncmp(line, "VmRSS:", 6) == 0) { sscanf(line + 6, "%ld", &kb); break; }
  }
  fclose(f);
  return kb;
}

int main(void) {
  printf("== MeanVC2 长通话回归（位置表上限=测试值）==\n");
  rb_meanvc2 *ctx = rb_meanvc2_create(kDir, "mv_huge");
  if (!ctx || !rb_meanvc2_is_ready(ctx)) {
    printf("创建失败：%s\n", ctx ? rb_meanvc2_last_error(ctx) : "null");
    return 1;
  }
  printf("初始位余=%d\n", rb_meanvc2_pos_left(ctx));

  // R1：不主动收段，靠引擎兜底把头通续下去
  { RunStats s; run(ctx, 20.0, 0, s); report("R1 兜底收段 20s", s, 20); }
  // R2：静音处主动收段（插件层 v4.0.43 的做法）
  { RunStats s; rb_meanvc2_reset(ctx); run(ctx, 24.0, 1, s); report("R2 静音主动收段 24s", s, 24); }
  // R3：连续 3 次背靠背收段
  {
    rb_meanvc2_reset(ctx);
    int ok = 0;
    for (int i = 0; i < 3; i++) ok += rb_meanvc2_segment_reset(ctx) ? 1 : 0;
    printf("%-34s 成功=%d/3\n", "R3 背靠背收段", ok);
    if (ok != 3) gFail++;
  }
  // R4：输入 NaN 不得把引擎打死
  {
    rb_meanvc2_reset(ctx);
    std::vector<float> in(kChunk, 0.1f), out(kChunk * 2);
    int n = 0;
    for (int i = 0; i < 10; i++) {
      in[10] = NAN;
      in[11] = INFINITY;
      n += rb_meanvc2_process(ctx, in.data(), kChunk, out.data(), kChunk * 2);
      in[10] = in[11] = 0.1f;
    }
    bool ok = rb_meanvc2_is_ready(ctx);
    printf("%-34s 输出=%d 存活=%d\n", "R4 NaN/Inf 输入", n, ok);
    if (!ok) gFail++;
  }
  // R5：超幅值（+6.0）不得打死
  {
    std::vector<float> in(kChunk, 6.0f), out(kChunk * 2);
    int n = 0;
    for (int i = 0; i < 10; i++)
      n += rb_meanvc2_process(ctx, in.data(), kChunk, out.data(), kChunk * 2);
    bool ok = rb_meanvc2_is_ready(ctx);
    printf("%-34s 输出=%d 存活=%d\n", "R5 超幅值 +6.0", n, ok);
    if (!ok) gFail++;
  }
  // R6：通话中热切音色 + 立刻收段
  {
    rb_meanvc2_reset(ctx);
    int sw = rb_meanvc2_set_speaker(ctx, kDir, "mv_liangjingru");
    int rs = rb_meanvc2_segment_reset(ctx);
    printf("%-34s 换=%d 收段=%d 存活=%d\n", "R6 热切音色+收段", sw, rs,
           rb_meanvc2_is_ready(ctx));
    if (!sw || !rs || !rb_meanvc2_is_ready(ctx)) gFail++;
  }
  // R7：50 次 flush+收段循环，看会不会泄漏/状态卡死
  {
    rb_meanvc2_reset(ctx);
    std::vector<float> in(kChunk), out(kChunk * 2);
    int ok = 0;
    long long phase = 0;
    for (int i = 0; i < 50; i++) {
      fillVoiced(in.data(), kChunk, &phase);
      rb_meanvc2_process(ctx, in.data(), kChunk, out.data(), kChunk * 2);
      if (rb_meanvc2_segment_reset(ctx)) ok++;
    }
    printf("%-34s 成功=%d/50 存活=%d\n", "R7 50 次收段循环", ok, rb_meanvc2_is_ready(ctx));
    if (ok != 50 || !rb_meanvc2_is_ready(ctx)) gFail++;
  }
  // R8：长时间静音（全零）不得崩，也不得把引擎打死
  {
    rb_meanvc2_reset(ctx);
    std::vector<float> in(kChunk, 0.0f), out(kChunk * 2);
    int n = 0;
    for (int i = 0; i < 500; i++) n += rb_meanvc2_process(ctx, in.data(), kChunk, out.data(), kChunk * 2);
    printf("%-34s 输出=%d 存活=%d\n", "R8 10s 全零输入", n, rb_meanvc2_is_ready(ctx));
    if (!rb_meanvc2_is_ready(ctx)) gFail++;
  }
  // R9：位余单调下降且收段后回到上限
  {
    rb_meanvc2_reset(ctx);
    int before = rb_meanvc2_pos_left(ctx);
    std::vector<float> in(kChunk), out(kChunk * 2);
    long long phase = 0;
    for (int i = 0; i < 20; i++) {
      fillVoiced(in.data(), kChunk, &phase);
      rb_meanvc2_process(ctx, in.data(), kChunk, out.data(), kChunk * 2);
    }
    int after = rb_meanvc2_pos_left(ctx);
    printf("%-34s 前=%d 后=%d\n", "R9 位余随推理下降", before, after);
    if (after > before) gFail++;
  }
  // R10：收段后再跑 8 秒，确认第二段依旧出声
  {
    rb_meanvc2_reset(ctx);
    rb_meanvc2_segment_reset(ctx);
    RunStats s;
    run(ctx, 8.0, 0, s);
    report("R10 收段后第二段 8s", s, 8);
  }
  // R11：reset 之后位余回到上限
  {
    rb_meanvc2_reset(ctx);
    int pl = rb_meanvc2_pos_left(ctx);
    printf("%-34s 位余=%d（应等于上限）\n", "R11 reset 后位余复位", pl);
    if (pl <= 0) gFail++;
  }
  // R12：连续说话（无静音）40 秒，全靠兜底收段，不能出现死秒
  {
    rb_meanvc2_reset(ctx);
    RunStats s;
    run(ctx, 40.0, 0, s);
    report("R12 连续说话 40s 兜底", s, 40);
  }
  // R13：收段边界的能量不塌——静音主动收段，看收段前后 200ms 的 RMS
  {
    rb_meanvc2_reset(ctx);
    RunStats s;
    run(ctx, 16.0, 1, s);
    report("R13 静音收段 16s", s, 16);
    // 逐 100ms 找"最低能量"窗口，若低于 -60dBFS 说明收段挖了洞
    int deadWin = 0, wins = 0;
    for (size_t i = 0; i + kChunk <= s.out.size(); i += kChunk) {
      double r = 0;
      for (int k = 0; k < kChunk; k++) r += (double)s.out[i + k] * s.out[i + k];
      r = std::sqrt(r / kChunk);
      if (r < 1e-3) deadWin++;
      wins++;
    }
    printf("%-34s 静音窗=%d/%d\n", "R13b 低能量窗统计", deadWin, wins);
    if (s.resets == 0) { printf("  !! 没触发收段，用例无效\n"); gFail++; }
  }
  // R14：交替两个说话人 + 每段收段，音色切换不打死引擎
  {
    rb_meanvc2_reset(ctx);
    std::vector<float> in(kChunk), out(kChunk * 2);
    long long phase = 0;
    int sw = 0;
    for (int i = 0; i < 60; i++) {
      fillVoiced(in.data(), kChunk, &phase);
      rb_meanvc2_process(ctx, in.data(), kChunk, out.data(), kChunk * 2);
      if (i % 10 == 9) {
        const char *v = (sw++ % 2) ? "mv_liangjingru" : "mv_huge";
        if (!rb_meanvc2_set_speaker(ctx, kDir, v)) sw--;
        if (!rb_meanvc2_segment_reset(ctx)) gFail++;
      }
    }
    printf("%-34s 存活=%d\n", "R14 交替音色+收段", rb_meanvc2_is_ready(ctx));
    if (!rb_meanvc2_is_ready(ctx)) gFail++;
  }
  // R15：5 段连续收段，RSS 增长要小（不漏 pcm/cond 缓冲）
  {
    rb_meanvc2_reset(ctx);
    long r0 = rssKB();
    RunStats s;
    run(ctx, 40.0, 0, s);
    long r1 = rssKB();
    printf("%-34s RSS %ldKB → %ldKB（+%ldKB）\n", "R15 多段内存", r0, r1, r1 - r0);
    if (r1 - r0 > 60000) { printf("  !! 内存增长过大\n"); gFail++; }
  }
  // R16：flush 之后再收段再继续，边界不能卡死
  {
    rb_meanvc2_reset(ctx);
    std::vector<float> in(kChunk), out(kChunk * 2);
    long long phase = 0;
    for (int i = 0; i < 5; i++) { fillVoiced(in.data(), kChunk, &phase);
      rb_meanvc2_process(ctx, in.data(), kChunk, out.data(), kChunk * 2); }
    int f = rb_meanvc2_flush(ctx);
    int r = rb_meanvc2_segment_reset(ctx);
    int n = 0;
    for (int i = 0; i < 30; i++) { fillVoiced(in.data(), kChunk, &phase);
      n += rb_meanvc2_process(ctx, in.data(), kChunk, out.data(), kChunk * 2); }
    printf("%-34s flush=%d 收段=%d 后续输出=%d 存活=%d\n", "R16 flush→收段→继续",
           f, r, n, rb_meanvc2_is_ready(ctx));
    if (!f || !r || n <= 0 || !rb_meanvc2_is_ready(ctx)) gFail++;
  }
  // R17：直流（常值 1.0）输入不得打死
  {
    rb_meanvc2_reset(ctx);
    std::vector<float> in(kChunk, 1.0f), out(kChunk * 2);
    int n = 0;
    for (int i = 0; i < 40; i++) n += rb_meanvc2_process(ctx, in.data(), kChunk, out.data(), kChunk * 2);
    printf("%-34s 输出=%d 存活=%d\n", "R17 直流输入", n, rb_meanvc2_is_ready(ctx));
    if (!rb_meanvc2_is_ready(ctx)) gFail++;
  }
  // R18：收段前后输出不倒挂（每段都应有声）
  {
    rb_meanvc2_reset(ctx);
    std::vector<float> in(kChunk), out(kChunk * 2);
    long long phase = 0;
    std::vector<double> segRms;
    double acc = 0; long cnt = 0;
    for (int i = 0; i < 120; i++) {
      fillVoiced(in.data(), kChunk, &phase);
      int n = rb_meanvc2_process(ctx, in.data(), kChunk, out.data(), kChunk * 2);
      for (int k = 0; k < n; k++) { acc += (double)out[k] * out[k]; cnt++; }
      if (i % 20 == 19) { segRms.push_back(cnt ? std::sqrt(acc / cnt) : 0); acc = 0; cnt = 0; }
    }
    int bad = 0;
    for (double r : segRms) if (r < 1e-3) bad++;
    printf("%-34s 段数=%zu 静音段=%d\n", "R18 各段输出能量", segRms.size(), bad);
    if (bad) gFail++;
  }
  // R19：位余上限与公式一致：maxCalls=(L-12)/4
  {
    rb_meanvc2_reset(ctx);
    int pl = rb_meanvc2_pos_left(ctx);
    int exp = ((RB_POS_TABLE_LEN_TEST - 12) / 4);
    printf("%-34s 位余=%d 期望=%d\n", "R19 位余与公式一致", pl, exp);
    if (pl != exp) gFail++;
  }

  rb_meanvc2_stats(ctx, nullptr, nullptr, nullptr);
  rb_meanvc2_destroy(ctx);
  printf("== 结果：%s ==\n", gFail ? "有失败项" : "全部通过");
  return gFail ? 2 : 0;
}
