// 第二轮：模型层健壮性/泄漏面。检查 create/destroy 反复、非法 voiceId、
// 24 个声纹全量热切、以及长时间静音后的状态一致性。
#include "RbMeanvc2.h"

#include <cmath>
#include <cstdio>
#include <cstring>
#include <dirent.h>
#include <string>
#include <vector>

static const char *kDir = "/home/user/v4work/assets/meanvc2";
static int gFail = 0;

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
  printf("== 模型层健壮性/泄漏面 ==\n");
  // R1：非法 voiceId / 空目录不能崩、不能返回 ready
  {
    rb_meanvc2 *a = rb_meanvc2_create(kDir, "mv_不存在");
    printf("%-30s ready=%d err=%s\n", "R1 非法 voiceId", rb_meanvc2_is_ready(a),
           a ? rb_meanvc2_last_error(a) : "-");
    if (a && rb_meanvc2_is_ready(a)) { printf("  !! 非法声纹却 ready\n"); gFail++; }
    rb_meanvc2_destroy(a);
    rb_meanvc2 *b = rb_meanvc2_create("/tmp/无此目录", "mv_huge");
    printf("%-30s ready=%d\n", "R1b 目录不存在", b ? rb_meanvc2_is_ready(b) : -1);
    if (b && rb_meanvc2_is_ready(b)) gFail++;
    rb_meanvc2_destroy(b);
    rb_meanvc2_destroy(NULL); // 必须安全
  }
  // R2：create/destroy 30 次不涨内存（ONNX 会话与张量都要释放）
  {
    long r0 = rssKB();
    for (int i = 0; i < 30; i++) {
      rb_meanvc2 *c = rb_meanvc2_create(kDir, "mv_huge");
      if (!c || !rb_meanvc2_is_ready(c)) { printf("  !! 第%d次创建失败\n", i); gFail++; break; }
      std::vector<float> in(960, 0.05f), out(1920);
      rb_meanvc2_process(c, in.data(), 960, out.data(), 1920);
      rb_meanvc2_destroy(c);
    }
    long r1 = rssKB();
    printf("%-30s RSS %ld→%ldMB (+%ldMB)\n", "R2 创建/销毁 x30", r0 / 1024, r1 / 1024,
           (r1 - r0) / 1024);
    if (r1 - r0 > 120 * 1024) { printf("  !! 会话没释放干净\n"); gFail++; }
  }
  // R3：24 个声纹全量热切，每切一次跑 1 秒
  {
    rb_meanvc2 *c = rb_meanvc2_create(kDir, "mv_huge");
    std::vector<std::string> spk;
    DIR *d = opendir(kDir);
    struct dirent *e;
    while (d && (e = readdir(d))) {
      std::string n = e->d_name;
      if (n.size() > 8 && n.compare(0, 4, "spk_") == 0 &&
          n.compare(n.size() - 4, 4, ".f32") == 0)
        spk.push_back("mv_" + n.substr(4, n.size() - 8));
    }
    if (d) closedir(d);
    std::vector<float> in(960), out(1920);
    long long ph = 0;
    int ok = 0, bad = 0;
    std::vector<float> rmsList;
    for (auto &v : spk) {
      if (!rb_meanvc2_set_speaker(c, kDir, v.c_str())) { printf("  !! 切 %s 失败\n", v.c_str()); bad++; continue; }
      double acc = 0; long cnt = 0;
      for (int i = 0; i < 50; i++) {
        for (int k = 0; k < 960; k++) {
          double t = (double)(ph++) / 48000.0;
          in[k] = (float)(0.28 * sin(2 * M_PI * 210 * t) + 0.09 * sin(4 * M_PI * 210 * t));
        }
        int n = rb_meanvc2_process(c, in.data(), 960, out.data(), 1920);
        for (int k = 0; k < n; k++) { acc += (double)out[k] * out[k]; cnt++; }
      }
      if (!rb_meanvc2_is_ready(c)) { printf("  !! 切 %s 后引擎失效\n", v.c_str()); bad++; break; }
      double r = cnt ? sqrt(acc / cnt) : 0;
      rmsList.push_back((float)r);
      if (r > 1e-3) ok++; else { printf("  !! %s 输出接近静音 rms=%.5f\n", v.c_str(), r); }
    }
    printf("%-30s 声纹=%zu 有声=%d 异常=%d\n", "R3 全量热切", spk.size(), ok, bad);
    if (bad || ok < (int)spk.size()) gFail++;
    rb_meanvc2_destroy(c);
  }
  // R4：长时间静音后立刻说话，状态要能起来（不哑）
  {
    rb_meanvc2 *c = rb_meanvc2_create(kDir, "mv_huge");
    std::vector<float> in(960, 0.0f), out(1920);
    for (int i = 0; i < 400; i++) rb_meanvc2_process(c, in.data(), 960, out.data(), 1920);
    long long ph = 0;
    double acc = 0; long cnt = 0;
    for (int i = 0; i < 60; i++) {
      for (int k = 0; k < 960; k++) {
        double t = (double)(ph++) / 48000.0;
        in[k] = (float)(0.3 * sin(2 * M_PI * 200 * t));
      }
      int n = rb_meanvc2_process(c, in.data(), 960, out.data(), 1920);
      for (int k = 0; k < n; k++) { acc += (double)out[k] * out[k]; cnt++; }
    }
    double r = cnt ? sqrt(acc / cnt) : 0;
    printf("%-30s 8s静音后说话 rms=%.4f 存活=%d\n", "R4 静音后恢复", r,
           rb_meanvc2_is_ready(c));
    if (r < 1e-3 || !rb_meanvc2_is_ready(c)) gFail++;
    rb_meanvc2_destroy(c);
  }
  // R5：pending/partial 一致性（不能为负、不能超过内部上限）
  {
    rb_meanvc2 *c = rb_meanvc2_create(kDir, "mv_huge");
    std::vector<float> in(960, 0.05f), out(1920);
    int negPend = 0, bigPend = 0;
    for (int i = 0; i < 200; i++) {
      rb_meanvc2_process(c, in.data(), 960, out.data(), 1920);
      int p = rb_meanvc2_pending(c), q = rb_meanvc2_partial(c);
      if (p < 0) negPend++;
      if (p > 48000 * 4) bigPend++;
      (void)q;
    }
    printf("%-30s 负值=%d 超限=%d\n", "R5 pending 一致性", negPend, bigPend);
    if (negPend || bigPend) gFail++;
    rb_meanvc2_destroy(c);
  }
  printf("== 结果：%s ==\n", gFail ? "有失败项" : "全部通过");
  return gFail ? 2 : 0;
}
