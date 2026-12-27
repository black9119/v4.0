#include "RbMeanvc2.h"

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <vector>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#if __has_include(<onnxruntime_c_api.h>)
#include <onnxruntime_c_api.h>
#elif __has_include("onnxruntime_c_api.h")
#include "onnxruntime_c_api.h"
#else
#include <onnxruntime/onnxruntime_c_api.h>
#endif

// ============================================================================
// MeanVC2 streaming ONNX engine (120 ms preset)
//
// Mirrors meanvc2/js/mv2_engine.js, with two mobile-only changes:
//   1) streaming buffers are compacted / ring-buffered (the JS reference grows
//      GrowF32 for the entire call and would leak hundreds of MB on long calls)
//   2) DiT KV cache is capped at the most recent 1024 frames (~10.2 s) so
//      attention cost stays bounded on A12
// ============================================================================

namespace {

constexpr int kSR = 16000;
constexpr int kFFT = 512;
constexpr int kFrameLen = 400;   // 25 ms
constexpr int kFrameHop = 160;   // 10 ms

constexpr int kWindow = 19;
constexpr int kStride = 16;
constexpr int kOffsetInit = 8;
constexpr int kOffsetStep = 4;
// content_160ms.onnx 里 Constant_256 是一张 (1,5000,256) 的位置表，每次 content
// 调用按 offset 切 12 行（offset-8 .. offset+4）。offset 无界增长，跑到表尾以后
// Slice 切出的行数不足 12，紧接着 /Add_10（q·pos_bias_u + k·pos_bias_v）两边
// 形状对不上，ORT 直接抛 "Non-zero status code ... Add node /Add_10"，整通回退原声。
// 上限：8 + 4*n + 4 <= 5000 → n <= 1247（1247 × 160ms ≈ 3.33 分钟），与真机日志
// 3.5 分钟崩掉的时刻吻合。这里按表长反算安全上限，不写死 1247。
#ifdef RB_POS_TABLE_LEN_TEST
// 仅供 Linux harness 用：把上限调小，几秒内就能触发收段路径做回归测试。
constexpr int kPosTableLen = RB_POS_TABLE_LEN_TEST;
#else
constexpr int kPosTableLen = 5000;
#endif
constexpr int kPosWindow = 12;

constexpr int kContentAtt = 6 * 4 * 8 * 128;
constexpr int kContentCnn = 6 * 1 * 256 * 8;

// v4.0.59：kChunk 12 → 20 帧（200ms）。dit_120ms.onnx 导出时把位置窗口固定成
// 272（cache+L），实测每调用成本几乎与 L 无关：x86 ORT 上 L=16 是 148.6ms/调用、
// L=24 只涨到 163.4ms，但单次产出的帧数从 12 变 20 —— 每帧成本 12.38ms → 8.17ms，
// 便宜 34%。也就是说现在每次调用有三成算力花在"表里没用的位置"上，把块加长就是
// 摊薄这份固定开销，不改模型、不改采样轨迹。
constexpr int kChunk = 20;       // 200 ms
constexpr int kBlock = 4;        // 40 ms look-ahead
constexpr int kSteps = 3;
// v4.0.59：kChunk 20 + kBlock 4 = 24，cache 上限压到 244，保证 cache+L = 268
// 不超过导出时的 272 位置窗口（超出会报 dit cache state bad / 广播失败）。
constexpr int kKvMaxFrames = 244;  // ~2.44 s sliding window

constexpr int kNFFT = 640;
constexpr int kHop = 160;
constexpr int kVocCtx = 24;
constexpr int kVocRight = 12;

constexpr int kResTaps = 96;
constexpr float kResFc = 0.16f;  // 7.68 kHz / 48 kHz
constexpr int kOutRing = 48000 * 4; // 4 s @48k

constexpr double kInt16Scale = 32768.0 / 32767.0;

struct Tables {
  double win[400];
  float mel[80 * 256];
  double win64[640];
  double cosT[640];
  double sinT[640];
  float resH[kResTaps];
};

static Tables &getTables() {
  static Tables t;
  static std::once_flag once2;
  std::call_once(once2, []() {
    const double twopi = 6.283185307179586;
    for (int j = 0; j < 400; j++)
      t.win[j] = pow(0.5 - 0.5 * cos(twopi * j / 399.0), 0.85);

    auto melf = [](double hz) { return 1127.0 * log(1.0 + hz / 700.0); };
    double centers[82];
    for (int m = 0; m < 82; m++)
      centers[m] = melf(20.0) + (melf(8000.0) - melf(20.0)) * m / 81.0;
    double fftmel[256];
    for (int k = 0; k < 256; k++) fftmel[k] = melf(k * 16000.0 / 512.0);
    for (int m = 0; m < 80; m++) {
      double l = centers[m], c = centers[m + 1], r = centers[m + 2];
      for (int k = 0; k < 256; k++) {
        double v = std::min((fftmel[k] - l) / (c - l), (r - fftmel[k]) / (r - c));
        t.mel[m * 256 + k] = v > 0 ? (float)v : 0.0f;
      }
    }

    for (int n = 0; n < 640; n++)
      t.win64[n] = 0.5 - 0.5 * cos(twopi * n / 640.0);
    for (int k = 0; k < 640; k++) {
      t.cosT[k] = cos(twopi * k / 640.0);
      t.sinT[k] = sin(twopi * k / 640.0);
    }

    // Blackman-windowed sinc low-pass, same as LLVC's resampler
    const int M = (kResTaps - 1) / 2;
    double sum = 0.0;
    for (int k = 0; k < kResTaps; k++) {
      double x = (double)(k - M);
      double s = fabs(x) < 1e-9 ? 2.0 * kResFc : sin(twopi * kResFc * x) / (M_PI * x);
      double w = 0.42 - 0.5 * cos(twopi * (double)k / (double)(kResTaps - 1)) +
                 0.08 * cos(2.0 * twopi * (double)k / (double)(kResTaps - 1));
      t.resH[k] = (float)(s * w);
      sum += t.resH[k];
    }
    if (sum != 0.0)
      for (int k = 0; k < kResTaps; k++) t.resH[k] = (float)(t.resH[k] / sum);
  });
  return t;
}

static inline float resDot(const float *h, const float *dl, int dlw) {
  float a = 0.0f;
  int idx = (dlw == 0) ? (kResTaps - 1) : (dlw - 1);
  for (int k = 0; k < kResTaps; k++) {
    a += h[k] * dl[idx];
    idx = (idx == 0) ? (kResTaps - 1) : (idx - 1);
  }
  return a;
}

// ---------------- RNG (mulberry32 + Box-Muller, bit-compatible with JS) ----------------
struct Rng {
  uint32_t a = 12345;
  bool spareSet = false;
  double spare = 0.0;

  void seed(uint32_t s) {
    a = s;
    spareSet = false;
    spare = 0.0;
  }
  double uniform() {
    a += 0x6D2B79F5u;
    uint32_t t = a;
    t = (t ^ (t >> 15)) * (1u | a);
    t = (t + ((t ^ (t >> 7)) * (61u | t))) ^ t;
    return (double)((t ^ (t >> 14))) / 4294967296.0;
  }
  double gauss() {
    if (spareSet) {
      spareSet = false;
      return spare;
    }
    double u = 0.0, v = 0.0;
    while (u == 0.0) u = uniform();
    v = uniform();
    double m = sqrt(-2.0 * log(u));
    spare = m * sin(2.0 * M_PI * v);
    spareSet = true;
    return m * cos(2.0 * M_PI * v);
  }
};

// ---------------- FFT / fbank / ISTFT ----------------
static void fft512(double *re, double *im) {
  const int n = 512;
  for (int i = 1, j = 0; i < n; i++) {
    int bit = n >> 1;
    for (; j & bit; bit >>= 1) j ^= bit;
    j ^= bit;
    if (i < j) {
      std::swap(re[i], re[j]);
      std::swap(im[i], im[j]);
    }
  }
  for (int len = 2; len <= n; len <<= 1) {
    double ang = -2.0 * M_PI / len;
    double wr = cos(ang), wi = sin(ang);
    for (int i = 0; i < n; i += len) {
      double cr = 1.0, ci = 0.0;
      for (int k = 0; k < len / 2; k++) {
        double ur = re[i + k], ui = im[i + k];
        double xr = re[i + k + len / 2], xi = im[i + k + len / 2];
        double vr = xr * cr - xi * ci;
        double vi = xr * ci + xi * cr;
        re[i + k] = ur + vr;
        im[i + k] = ui + vi;
        re[i + k + len / 2] = ur - vr;
        im[i + k + len / 2] = ui - vi;
        double ncr = cr * wr - ci * wi;
        ci = cr * wi + ci * wr;
        cr = ncr;
      }
    }
  }
}

static void fbankFrame(const float *pcm, size_t off, float *out) {
  const Tables &t = getTables();
  double x[400], re[512], im[512], pw[256];
  const double k = kInt16Scale * 32768.0;
  double mean = 0.0;
  for (int j = 0; j < 400; j++) {
    x[j] = (double)pcm[off + j] * k;
    mean += x[j];
  }
  mean /= 400.0;
  double prev = 0.0;
  for (int j = 0; j < 400; j++) {
    double v = x[j] - mean;
    double y = (j == 0) ? (v - 0.97 * v) : (v - 0.97 * prev);
    prev = v;
    re[j] = y * t.win[j];
    im[j] = 0.0;
  }
  for (int j = 400; j < 512; j++) {
    re[j] = 0.0;
    im[j] = 0.0;
  }
  fft512(re, im);
  for (int b = 0; b < 256; b++) pw[b] = re[b] * re[b] + im[b] * im[b];
  const float eps = 1.1920928955078125e-7f;
  for (int m = 0; m < 80; m++) {
    double s = 0.0;
    const float *base = &t.mel[m * 256];
    for (int b = 0; b < 256; b++) s += pw[b] * base[b];
    out[m] = (float)log(s > eps ? s : eps);
  }
}

static void istftFrame(const float *reBin, const float *imBin, int T, int col, double *out) {
  const Tables &t = getTables();
  const int NNN = 640;
  for (int n = 0; n < NNN; n++) {
    double s = (double)reBin[col] + (double)reBin[320 * T + col] * ((n & 1) ? -1.0 : 1.0);
    double acc = 0.0;
    int idx = 0;
    for (int b = 1; b < 320; b++) {
      idx += n;
      if (idx >= NNN) idx -= NNN;
      acc += (double)reBin[b * T + col] * t.cosT[idx] -
             (double)imBin[b * T + col] * t.sinT[idx];
    }
    s += 2.0 * acc;
    out[n] = (s / NNN) * t.win64[n];
  }
}

struct OrtRunOut {
  OrtValue *v = nullptr;
  ~OrtRunOut() { v = nullptr; }
};

} // namespace

struct rb_meanvc2 {
  const OrtApi *ort = nullptr;
  OrtEnv *ortEnv = nullptr;
  OrtSessionOptions *soContent = nullptr, *soDit = nullptr, *soVoc = nullptr;
  OrtSession *sContent = nullptr, *sDit = nullptr, *sVoc = nullptr;
  OrtMemoryInfo *mem = nullptr;
  int ready = 0;
  int failed = 0;
  char lastErr[512] = {0};

  float spk[256] = {0};
  float gain = 1.0f;
  // v4.0.45：换声可观测性。spkGen 每次成功换声纹自增，ditSinceSpk 记录
  // "新声纹替换后又跑了几块 DiT"——>0 就证明新音色真的在出声，不是只改了变量。
  int spkGen = 0;
  int ditSinceSpk = 0;

  // ---- transport 48k ↔ 16k ----
  float dl[kResTaps] = {0};
  int dlw = 0;
  int decPhase = 0;
  float b16[kSR] = {0};
  int b16N = 0;
  float dl2[kResTaps] = {0};
  int dl2w = 0;
  std::vector<float> ring;
  uint64_t ringW = 0;
  uint64_t ringR = 0;

  // ---- stream core ----
  std::vector<float> pcm; // 16k, from absolute pcmBase
  uint64_t pcmBase = 0;
  uint64_t nFrames = 0;
  std::deque<std::array<float, 80>> fb;
  uint64_t fbBase = 0;

  std::vector<float> att, cnn, attNext, cnnNext;
  uint64_t nContent = 0;   // 段内 content 调用数（决定位置表 offset）
  uint64_t posBase = 0;    // 段起始的绝对帧号：abs = posBase + nContent*kStride
                           // 收段时把 posBase 推到当前绝对帧号，nContent 归零，
                           // 于是位置表从头用、而 fbank 音频索引继续往前走，不丢帧。
  std::deque<std::array<float, 256>> rows;

  std::deque<std::array<float, 256>> cond;
  uint64_t condBase = 0;

  uint64_t ditIndex = 0;
  int ditSteps = 3;        // v4.0.52：DiT 采样步数，运行时可变（3=常态，2=降载）
                           // 换步只在块边界发生，ts 表按步数重新取，状态/cache 不受影响。
  // v4.0.53：vocoder 上下文运行时可变。voc 是单块最大头（真机 10 分钟通话
  // dit 34.8ms / voc 53.1ms），热降频时它先撑不住。左侧历史 24→16、右侧前瞻
  // 12→8 让 mel 窗口从 ~36 帧缩到 ~28 帧，vocoder 的 Run 成本近似随窗口线性下降。
  int vocCtx = kVocCtx;
  int vocRight = kVocRight;
  std::vector<float> kCache, vCache;
  int cacheLen = 0;

  std::deque<std::array<float, 80>> mel;
  uint64_t melBase = 0;
  uint64_t vNext = 0;

  std::vector<double> y, env;
  uint64_t yBase = 0;
  int framesDone = 0;
  int finished = 0;

  Rng rng;

  // stats
  double costSum = 0.0;
  double maxCost = 0.0;
  int blocks = 0;

  // v4.0.51：分段耗时（content / dit / vocoder 各自的 Run 用时），
  // 用来在真机日志里证明"线程到底把哪一段压下来了"。
  double secContentMs = 0.0;
  double secDitMs = 0.0;
  double secVocMs = 0.0;
  int secContentN = 0;
  int secDitN = 0;
  int secVocN = 0;

  // scratch buffers to avoid per-call heap churn
  std::vector<float> condBuf;
  std::vector<float> xBuf, nxBuf;
  std::vector<float> melWin;
};

// v4.0.51：单调毫秒时钟，用于分段计时（content / dit / vocoder）
static inline double rb_now_ms(void) {
  return std::chrono::duration<double, std::milli>(
             std::chrono::steady_clock::now().time_since_epoch())
      .count();
}

static void setErr(rb_meanvc2 *c, const char *fmt, ...) {
  if (!c) return;
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(c->lastErr, sizeof(c->lastErr), fmt, ap);
  va_end(ap);
  c->lastErr[sizeof(c->lastErr) - 1] = 0;
  c->failed = 1;
}

static void ortErr(rb_meanvc2 *c, OrtStatus *st, const char *where) {
  if (!st) return;
  const char *msg = c->ort ? c->ort->GetErrorMessage(st) : "ort error";
  setErr(c, "%s: %s", where, msg ? msg : "unknown");
  if (c->ort) c->ort->ReleaseStatus(st);
}

static OrtValue *makeTensor(rb_meanvc2 *c, void *data, size_t bytes, const int64_t *dims,
                            size_t ndims, ONNXTensorElementDataType type, const char *tag) {
  OrtValue *v = nullptr;
  OrtStatus *st = c->ort->CreateTensorWithDataAsOrtValue(
      c->mem, data, bytes, dims, ndims, type, &v);
  if (st) {
    ortErr(c, st, tag);
    return nullptr;
  }
  return v;
}

static bool ortSessionCreate(rb_meanvc2 *c, const std::string &path,
                             OrtSessionOptions **soOut, OrtSession **sessOut,
                             const char *tag, int intraThreads) {
  OrtStatus *st = c->ort->CreateSessionOptions(soOut);
  if (st) {
    ortErr(c, st, "CreateSessionOptions");
    return false;
  }
  // v4.0.51：会话内线程数按会话区分，不再三个会话一律单线程。
  // XR 真机（iPhone11,8 / A12）实测：单线程时 DiT 3 步 + vocoder + content 合计
  // 单块 17~18ms（RTF 0.88），只剩 12% 余量；通话几十秒后系统一降频就翻到
  // 24~26ms（RTF 1.2 以上），队列见底 → 每秒二十多次断流 → A 端咔咔。
  // 同机 5.0 侧把 DiT/vocoder 各起 2 线程后单块 11ms（RTF 0.56~0.70），余量 30%+。
  // DiT 是每次 3 步的 CFM 采样、vocoder 是纯卷积上采样，两者都能从 2 线程受益；
  // content 只有 7~8ms 且调用频繁，保持单线程，别和采集回调抢核。
  OrtStatus *trainSt = c->ort->SetIntraOpNumThreads(*soOut, intraThreads > 0 ? intraThreads : 1);
  if (trainSt) c->ort->ReleaseStatus(trainSt);
  trainSt = c->ort->SetInterOpNumThreads(*soOut, 1);
  if (trainSt) c->ort->ReleaseStatus(trainSt);
  trainSt = c->ort->SetSessionGraphOptimizationLevel(*soOut, ORT_ENABLE_ALL);
  if (trainSt) c->ort->ReleaseStatus(trainSt);
  st = c->ort->CreateSession(c->ortEnv, path.c_str(), *soOut, sessOut);
  if (st) {
    ortErr(c, st, tag);
    return false;
  }
  return true;
}

static bool readSpeaker(rb_meanvc2 *c, const char *modelsDir, const char *voiceId, float *dst) {
  std::string id = voiceId ? voiceId : "";
  if (id.rfind("mv_", 0) == 0) id = id.substr(3);
  if (id.empty()) {
    setErr(c, "empty voice id");
    return false;
  }
  std::string path = std::string(modelsDir) + "/spk_" + id + ".f32";
  FILE *f = fopen(path.c_str(), "rb");
  if (!f) {
    setErr(c, "speaker vector missing: %s", path.c_str());
    return false;
  }
  float tmp[256];
  size_t got = fread(tmp, sizeof(float), 256, f);
  fclose(f);
  if (got != 256) {
    setErr(c, "speaker vector bad size: %s (%zu floats)", path.c_str(), got);
    return false;
  }
  double nrm = 0.0;
  for (int i = 0; i < 256; i++) {
    if (!std::isfinite(tmp[i])) {
      setErr(c, "speaker vector has NaN/Inf: %s", path.c_str());
      return false;
    }
    nrm += (double)tmp[i] * tmp[i];
  }
  if (nrm < 1e-12) {
    setErr(c, "speaker vector all zero: %s", path.c_str());
    return false;
  }
  memcpy(dst, tmp, 256 * sizeof(float));
  return true;
}

static bool loadSpeaker(rb_meanvc2 *c, const char *modelsDir, const char *voiceId) {
  return readSpeaker(c, modelsDir, voiceId, c->spk);
}

static inline uint64_t condTotal(const rb_meanvc2 *c) {
  return c->condBase + (uint64_t)c->cond.size();
}
static inline uint64_t melTotal(const rb_meanvc2 *c) {
  return c->melBase + (uint64_t)c->mel.size();
}

static void resetTransport(rb_meanvc2 *c) {
  memset(c->dl, 0, sizeof(c->dl));
  memset(c->dl2, 0, sizeof(c->dl2));
  c->dlw = 0;
  c->dl2w = 0;
  c->decPhase = 0;
  c->b16N = 0;
  c->ringW = 0;
  c->ringR = 0;
}

static void resetStream(rb_meanvc2 *c) {
  c->pcm.clear();
  c->pcm.shrink_to_fit();
  c->pcmBase = 0;
  c->nFrames = 0;
  c->fb.clear();
  c->fbBase = 0;
  memset(c->att.data(), 0, c->att.size() * sizeof(float));
  memset(c->cnn.data(), 0, c->cnn.size() * sizeof(float));
  c->nContent = 0;
  c->posBase = 0;
  c->rows.clear();
  c->cond.clear();
  c->condBase = 0;
  c->ditIndex = 0;
  c->kCache.clear();
  c->vCache.clear();
  c->cacheLen = 0;
  c->mel.clear();
  c->melBase = 0;
  c->vNext = 0;
  c->y.clear();
  c->env.clear();
  c->yBase = 0;
  c->framesDone = 0;
  c->finished = 0;
  c->rng.seed(12345);
}

static void ringPush(rb_meanvc2 *c, float v) {
  if (c->ringW - c->ringR >= (uint64_t)kOutRing) c->ringR++;
  c->ring[(size_t)(c->ringW % (uint64_t)kOutRing)] = v;
  c->ringW++;
}

static void emit16To48(rb_meanvc2 *c, const float *samples, int n) {
#ifdef RB_MV2_TEST_RAW16
  for (int i = 0; i < n; i++) ringPush(c, samples[i]);
  return;
#endif
  const Tables &t = getTables();
  for (int i = 0; i < n; i++) {
    float sm = samples[i];
    for (int j = 0; j < 3; j++) {
      c->dl2[c->dl2w] = (j == 0) ? sm : 0.0f;
      c->dl2w = (c->dl2w + 1) % kResTaps;
      float v = resDot(t.resH, c->dl2, c->dl2w) * 3.0f * c->gain;
      ringPush(c, v);
    }
  }
}

// emit absolute sample block [a,b) from y/env (no state advance)
static bool emitRangeAbs(rb_meanvc2 *c, uint64_t a, uint64_t b) {
  if (b <= a) return true;
  if (a < c->yBase) return false;
  size_t start = (size_t)(a - c->yBase);
  size_t len = (size_t)(b - a);
  if (start + len > c->y.size() || start + len > c->env.size()) return false;
  float out[256];
  size_t done = 0;
  while (done < len) {
    size_t m = std::min((size_t)160, len - done);
    for (size_t i = 0; i < m; i++) {
      double e = c->env[start + done + i];
      out[i] = e > 1e-8 ? (float)(c->y[start + done + i] / e) : 0.0f;
    }
    emit16To48(c, out, (int)m);
    done += m;
  }
  return true;
}

static bool addFrame(rb_meanvc2 *c, int f, const double *fr) {
  const Tables &t = getTables();
  uint64_t start = (uint64_t)f * kHop;
  if (start < c->yBase) return false;
  size_t pos = (size_t)(start - c->yBase);
  size_t need = pos + kNFFT;
  if (c->y.size() < need) {
    c->y.resize(need, 0.0);
    c->env.resize(need, 0.0);
  }
  for (int n = 0; n < kNFFT; n++) {
    c->y[pos + n] += fr[n];
    c->env[pos + n] += t.win64[n] * t.win64[n];
  }
  c->framesDone = f + 1;
  if (f >= 2) {
    if (!emitRangeAbs(c, (uint64_t)f * kHop, (uint64_t)(f + 1) * kHop)) return false;
  }
  uint64_t newBase = (uint64_t)(f + 1) * kHop;
  if (newBase > c->yBase) {
    size_t drop = (size_t)(newBase - c->yBase);
    if (drop > c->y.size()) drop = c->y.size();
    c->y.erase(c->y.begin(), c->y.begin() + (std::ptrdiff_t)drop);
    c->env.erase(c->env.begin(), c->env.begin() + (std::ptrdiff_t)drop);
    c->yBase += drop;
  }
  return true;
}

static void emitCond(rb_meanvc2 *c) {
  while (c->rows.size() >= 2) {
    std::array<float, 256> a = c->rows[0];
    std::array<float, 256> b = c->rows[1];
    for (int j = 0; j < 4; j++) {
      float w = (float)j * 0.25f;
      float w0 = 1.0f - w;
      std::array<float, 256> r;
      for (int k = 0; k < 256; k++) r[k] = a[k] * w0 + b[k] * w;
      c->cond.push_back(r);
    }
    c->rows.pop_front();
  }
}

static bool runContent(rb_meanvc2 *c) {
  int64_t iAbs = (int64_t)(c->posBase + c->nContent * kStride);
  if (iAbs < (int64_t)c->fbBase) {
    setErr(c, "fbank underflow");
    return false;
  }
  size_t iLocal = (size_t)(iAbs - (int64_t)c->fbBase);
  if (iLocal + kWindow > c->fb.size()) {
    setErr(c, "fbank shortage");
    return false;
  }
  float fbIn[kWindow * 80];
  for (int k = 0; k < kWindow; k++)
    memcpy(fbIn + k * 80, c->fb[iLocal + k].data(), 80 * sizeof(float));

  int64_t offsetVal = kOffsetInit + kOffsetStep * (int64_t)c->nContent;
  int64_t dFb[3] = {1, kWindow, 80};
  int64_t dAtt[4] = {6, 4, 8, 128};
  int64_t dCnn[4] = {6, 1, 256, 8};

  OrtValue *in[4] = {nullptr, nullptr, nullptr, nullptr};
  OrtValue *out[3] = {nullptr, nullptr, nullptr};
  bool ok = false;

  in[0] = makeTensor(c, fbIn, sizeof(fbIn), dFb, 3, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, "content.fbank");
  if (!in[0]) goto done;
  in[1] = makeTensor(c, &offsetVal, sizeof(offsetVal), nullptr, 0,
                     ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, "content.offset");
  if (!in[1]) goto done;
  in[2] = makeTensor(c, c->att.data(), c->att.size() * sizeof(float), dAtt, 4,
                     ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, "content.att");
  if (!in[2]) goto done;
  in[3] = makeTensor(c, c->cnn.data(), c->cnn.size() * sizeof(float), dCnn, 4,
                     ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, "content.cnn");
  if (!in[3]) goto done;

  {
    static const char *inNames[4] = {"fbank", "offset", "att_cache", "cnn_cache"};
    static const char *outNames[3] = {"bn", "att_cache_out", "cnn_cache_out"};
    double _tSec = rb_now_ms();
    OrtStatus *st = c->ort->Run(c->sContent, nullptr, inNames, (const OrtValue *const *)in, 4,
                                outNames, 3, out);
    c->secContentMs += rb_now_ms() - _tSec;
    c->secContentN++;
    if (st) {
      ortErr(c, st, "content.Run");
      goto done;
    }
  }
  {
    float *bn = nullptr, *na = nullptr, *nc = nullptr;
    if (c->ort->GetTensorMutableData(out[0], (void **)&bn)) {
      setErr(c, "content.GetData bn"); goto done;
    }
    if (c->ort->GetTensorMutableData(out[1], (void **)&na)) {
      setErr(c, "content.GetData att"); goto done;
    }
    if (c->ort->GetTensorMutableData(out[2], (void **)&nc)) {
      setErr(c, "content.GetData cnn"); goto done;
    }
    memcpy(c->attNext.data(), na, kContentAtt * sizeof(float));
    memcpy(c->cnnNext.data(), nc, kContentCnn * sizeof(float));
    for (int r = 0; r < 4; r++) {
      std::array<float, 256> row;
      memcpy(row.data(), bn + r * 256, 256 * sizeof(float));
      c->rows.push_back(row);
    }
    memcpy(c->att.data(), c->attNext.data(), kContentAtt * sizeof(float));
    memcpy(c->cnn.data(), c->cnnNext.data(), kContentCnn * sizeof(float));
    ok = true;
  }

done:
  for (int i = 0; i < 4; i++)
    if (in[i]) c->ort->ReleaseValue(in[i]);
  for (int i = 0; i < 3; i++)
    if (out[i]) c->ort->ReleaseValue(out[i]);
  if (!ok) return false;
  c->nContent++;
  emitCond(c);
  uint64_t nextStart = c->posBase + c->nContent * kStride;
  while (c->fbBase < nextStart && !c->fb.empty()) {
    c->fb.pop_front();
    c->fbBase++;
  }
  return true;
}

static bool runVocRun(rb_meanvc2 *c, int w0, int w1, int from, int to) {
  int T = w1 - w0;
  if (T <= 0 || from >= to) return true;
  c->melWin.resize((size_t)80 * T);
  for (int t = 0; t < T; t++) {
    int absF = w0 + t;
    if ((uint64_t)absF < c->melBase) {
      setErr(c, "mel underflow");
      return false;
    }
    size_t local = (size_t)((uint64_t)absF - c->melBase);
    if (local >= c->mel.size()) {
      setErr(c, "mel shortage");
      return false;
    }
    const auto &row = c->mel[local];
    for (int ch = 0; ch < 80; ch++) c->melWin[(size_t)ch * T + t] = row[ch];
  }

  int64_t dMel[3] = {1, 80, T};
  OrtValue *in[1] = {nullptr};
  OrtValue *out[2] = {nullptr, nullptr};
  bool ok = false;
  in[0] = makeTensor(c, c->melWin.data(), c->melWin.size() * sizeof(float), dMel, 3,
                     ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, "vocoder.mel");
  if (!in[0]) goto done;
  {
    static const char *inNames[1] = {"mel"};
    static const char *outNames[2] = {"real", "imag"};
    double _tVoc = rb_now_ms();
    OrtStatus *st = c->ort->Run(c->sVoc, nullptr, inNames, (const OrtValue *const *)in, 1,
                                outNames, 2, out);
    c->secVocMs += rb_now_ms() - _tVoc;
    c->secVocN++;
    if (st) {
      ortErr(c, st, "vocoder.Run");
      goto done;
    }
  }
  {
    float *re = nullptr, *im = nullptr;
    if (c->ort->GetTensorMutableData(out[0], (void **)&re) ||
        c->ort->GetTensorMutableData(out[1], (void **)&im)) {
      setErr(c, "vocoder.GetData");
      goto done;
    }
    double fr[kNFFT];
    for (int f = from; f < to; f++) {
      int col = f - w0;
      istftFrame(re, im, T, col, fr);
      if (!addFrame(c, f, fr)) {
        setErr(c, "istft addFrame failed f=%d (yBase=%llu)", f,
               (unsigned long long)c->yBase);
        goto done;
      }
    }
    ok = true;
  }
done:
  if (in[0]) c->ort->ReleaseValue(in[0]);
  if (out[0]) c->ort->ReleaseValue(out[0]);
  if (out[1]) c->ort->ReleaseValue(out[1]);
  return ok;
}

static bool vocPump(rb_meanvc2 *c, bool flush) {
  int T = (int)melTotal(c);
  int target = flush ? T : std::max(0, T - c->vocRight);
  if (target <= (int)c->vNext) return true;
  int from = (int)c->vNext;
  int w0 = std::max(0, from - c->vocCtx);
  if (!runVocRun(c, w0, T, from, target)) return false;
  c->vNext = (uint64_t)target;
  if (!flush) {
    // v4.0.54：固定按最大窗口（kVocCtx=24 帧）保留历史帧，而不是按当前 vocCtx 保留。
    // 4.0.53 热档切换时 vocCtx 会在运行中变化，若按旧值（24）裁剪、新窗口只要 16 帧
    // 也没问题；但反向（16→24 回升）时窗口会伸到已被裁掉的帧上，runVocRun 直接报
    // "mel underflow" → 整块丢弃 → 自愈重置 → 断流爆发（真机 08:35:54 那次）。
    // 多留 8 帧 mel 只有 8×80 个 float（2.5KB），换的是切档永远不会再越界。
    int keepFrom = std::max(0, (int)c->vNext - kVocCtx);
    while ((int)c->melBase < keepFrom && !c->mel.empty()) {
      c->mel.pop_front();
      c->melBase++;
    }
  }
  return true;
}

static bool extractCache(rb_meanvc2 *c, OrtValue *kv, std::vector<float> &dst, int *lenOut) {
  OrtTensorTypeAndShapeInfo *info = nullptr;
  OrtStatus *st = c->ort->GetTensorTypeAndShape(kv, &info);
  if (st) {
    ortErr(c, st, "cache.shape");
    return false;
  }
  size_t nd = 0;
  st = c->ort->GetDimensionsCount(info, &nd);
  if (st) {
    ortErr(c, st, "cache.rank");
    c->ort->ReleaseTensorTypeAndShapeInfo(info);
    return false;
  }
  int64_t dims[8] = {0};
  if (nd > 8) nd = 8;
  st = c->ort->GetDimensions(info, dims, nd);
  if (st) {
    ortErr(c, st, "cache.dims");
    c->ort->ReleaseTensorTypeAndShapeInfo(info);
    return false;
  }
  c->ort->ReleaseTensorTypeAndShapeInfo(info);
  if (nd != 5) {
    setErr(c, "cache rank=%zu", nd);
    return false;
  }
  // [4, 1, 2, P, 64]：8 个 (层/头组) 各 P 个位置，每个位置 64 维
  if (dims[0] != 4 || dims[1] != 1 || dims[2] != 2 || dims[4] != 64 || dims[3] < 0) {
    setErr(c, "cache unexpected dims [%lld,%lld,%lld,%lld,%lld]",
           (long long)dims[0], (long long)dims[1], (long long)dims[2],
           (long long)dims[3], (long long)dims[4]);
    return false;
  }
  int P = (int)dims[3];
  float *data = nullptr;
  st = c->ort->GetTensorMutableData(kv, (void **)&data);
  if (st) {
    ortErr(c, st, "cache.data");
    return false;
  }
  if (P > 0 && !data) {
    setErr(c, "cache data null P=%d", P);
    return false;
  }
  // 滑动窗口：只保留最近 kKvMaxFrames 个位置。缓存里的 key 已按各自原始位置
  // 做过旋转编码，丢掉最旧的位置不会影响相对位置关系和因果 mask。
  int keep = P > kKvMaxFrames ? kKvMaxFrames : P;
  const size_t groups = 8;
  const size_t d = 64;
  dst.resize(groups * (size_t)keep * d);
  for (size_t g = 0; g < groups; g++) {
    const float *src = P > 0 ? data + (g * (size_t)P + (size_t)(P - keep)) * d : data;
    if (keep > 0) memcpy(dst.data() + g * (size_t)keep * d, src, (size_t)keep * d * sizeof(float));
  }
  *lenOut = keep;
  return true;
}

static bool runDitChunk(rb_meanvc2 *c, int start, int end, int emitN) {
  int L = end - start;
  if (L <= 0 || emitN <= 0) return true;
  // cond frames [start,end) must be resident
  uint64_t condTot = condTotal(c);
  if ((uint64_t)end > condTot || (uint64_t)start < c->condBase) {
    setErr(c, "cond range missing [%d,%d) base=%llu total=%llu", start, end,
           (unsigned long long)c->condBase, (unsigned long long)condTot);
    return false;
  }
  {
    size_t expect = (size_t)8 * (size_t)c->cacheLen * 64;
    if (c->cacheLen < 0 || c->kCache.size() != expect || c->vCache.size() != expect) {
      setErr(c, "dit cache state bad len=%d k=%zu v=%zu", c->cacheLen,
             c->kCache.size(), c->vCache.size());
      return false;
    }
  }
  c->xBuf.assign((size_t)L * 80, 0.0f);
  c->nxBuf.assign((size_t)L * 80, 0.0f);
  c->condBuf.assign((size_t)L * 256, 0.0f);
  for (int i = 0; i < L; i++) {
    size_t local = (size_t)((uint64_t)(start + i) - c->condBase);
    memcpy(c->condBuf.data() + (size_t)i * 256, c->cond[local].data(), 256 * sizeof(float));
  }
  for (size_t i = 0; i < c->xBuf.size(); i++) c->xBuf[i] = (float)c->rng.gauss();

  // v4.0.52：步数运行时可变。3 步 = 1 → 2/3 → 1/3 → 0（原采样轨迹，音质基线）；
  // 2 步 = 1 → 0.5 → 0（等距半步，热机/RTF 超实时时的降载档，单块省约 1/3 DiT 时间）。
  int steps = c->ditSteps;
  if (steps < 2) steps = 2;
  if (steps > 3) steps = 3;
  float ts[4];
  if (steps == 3) {
    ts[0] = 1.0f; ts[1] = 2.0f / 3.0f; ts[2] = 1.0f / 3.0f; ts[3] = 0.0f;
  } else {
    ts[0] = 1.0f; ts[1] = 0.5f; ts[2] = 0.0f; ts[3] = 0.0f;
  }
  std::vector<float> cur = c->xBuf;
  std::vector<float> nextCacheK, nextCacheV;
  int nextCacheLen = c->cacheLen;
  bool haveNewCache = false;

  for (int step = 0; step < steps; step++) {
    int64_t dX[3] = {1, L, 80};
    int64_t dT[1] = {1};
    int64_t dCond[3] = {1, L, 256};
    int64_t dSpk[2] = {1, 256};
    int64_t dK[5] = {4, 1, 2, c->cacheLen, 64};
    float tVal = ts[step];
    float rVal = ts[step + 1];
    int64_t offsetVal = start;
    static float dummy = 0.0f;
    void *kPtr = c->kCache.empty() ? (void *)&dummy : (void *)c->kCache.data();
    void *vPtr = c->vCache.empty() ? (void *)&dummy : (void *)c->vCache.data();
    size_t kBytes = c->kCache.size() * sizeof(float);

    OrtValue *in[8] = {nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr};
    OrtValue *out[3] = {nullptr, nullptr, nullptr};
    bool ok = false;
    in[0] = makeTensor(c, cur.data(), cur.size() * sizeof(float), dX, 3,
                       ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, "dit.x");
    if (!in[0]) goto done;
    in[1] = makeTensor(c, &tVal, sizeof(float), dT, 1,
                       ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, "dit.t");
    if (!in[1]) goto done;
    in[2] = makeTensor(c, &rVal, sizeof(float), dT, 1,
                       ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, "dit.r");
    if (!in[2]) goto done;
    in[3] = makeTensor(c, c->condBuf.data(), c->condBuf.size() * sizeof(float), dCond, 3,
                       ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, "dit.cond");
    if (!in[3]) goto done;
    in[4] = makeTensor(c, c->spk, sizeof(c->spk), dSpk, 2,
                       ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, "dit.spk");
    if (!in[4]) goto done;
    in[5] = makeTensor(c, &offsetVal, sizeof(offsetVal), nullptr, 0,
                       ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, "dit.offset");
    if (!in[5]) goto done;
    in[6] = makeTensor(c, kPtr, kBytes, dK, 5, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, "dit.k");
    if (!in[6]) goto done;
    in[7] = makeTensor(c, vPtr, kBytes, dK, 5, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, "dit.v");
    if (!in[7]) goto done;

    {
      static const char *inNames[8] = {"x", "t", "r", "cond", "spk", "offset", "k_cache", "v_cache"};
      static const char *outNames[3] = {"u", "k_cache_out", "v_cache_out"};
      double _tDit = rb_now_ms();
      OrtStatus *st = c->ort->Run(c->sDit, nullptr, inNames, (const OrtValue *const *)in, 8,
                                  outNames, 3, out);
      c->secDitMs += rb_now_ms() - _tDit;
      c->secDitN++;
      if (st) {
        ortErr(c, st, "dit.Run");
        goto done;
      }
    }
    {
      float *u = nullptr;
      if (c->ort->GetTensorMutableData(out[0], (void **)&u)) {
        setErr(c, "dit.GetData u");
        goto done;
      }
      float dt = ts[step] - ts[step + 1];
      for (size_t j = 0; j < cur.size(); j++) c->nxBuf[j] = cur[j] - dt * u[j];
      cur = c->nxBuf;
      if (step == steps - 1) {
        int lenK = 0, lenV = 0;
        if (!extractCache(c, out[1], nextCacheK, &lenK)) goto done;
        if (!extractCache(c, out[2], nextCacheV, &lenV)) goto done;
        if (lenK != lenV) {
          setErr(c, "dit cache len mismatch %d/%d", lenK, lenV);
          goto done;
        }
        nextCacheLen = lenK;
        haveNewCache = true;
      }
      ok = true;
    }
  done:
    for (int i = 0; i < 8; i++)
      if (in[i]) c->ort->ReleaseValue(in[i]);
    for (int i = 0; i < 3; i++)
      if (out[i]) c->ort->ReleaseValue(out[i]);
    if (!ok) return false;
  }

  if (!haveNewCache) return false;
  c->kCache.swap(nextCacheK);
  c->vCache.swap(nextCacheV);
  c->cacheLen = nextCacheLen;
  c->ditSinceSpk++; // v4.0.45：换声后已用新声纹合成过几块

  int nEmit = std::min(emitN, L);
  for (int f = 0; f < nEmit; f++) {
    std::array<float, 80> row;
    for (int ch = 0; ch < 80; ch++) {
      float v = cur[(size_t)f * 80 + ch];
      row[ch] = (v + 1.0f) * 0.5f;
    }
    c->mel.push_back(row);
  }
  c->ditIndex++;
  int nextStart = (int)(c->ditIndex * kChunk);
  while ((int)c->condBase < nextStart && !c->cond.empty()) {
    c->cond.pop_front();
    c->condBase++;
  }
  return true;
}

static bool pump(rb_meanvc2 *c) {
  if (c->finished || c->failed) return false;
  while ((c->posBase + c->nContent * kStride + kWindow) <= c->nFrames) {
    if (!runContent(c)) return false;
  }
  while (true) {
    int start = (int)(c->ditIndex * kChunk);
    int need = start + kChunk + kBlock;
    if ((int)condTotal(c) < need) break;
    if (!runDitChunk(c, start, start + kChunk + kBlock, kChunk)) return false;
  }
  if (!vocPump(c, false)) return false;
  return true;
}

static bool feed16(rb_meanvc2 *c, const float *samples, int n) {
  if (n <= 0) return true;
  if (c->failed || c->finished) return false;
  c->pcm.insert(c->pcm.end(), samples, samples + n);
  while (c->nFrames * kFrameHop + kFrameLen <= c->pcmBase + c->pcm.size()) {
    size_t off = (size_t)(c->nFrames * kFrameHop - c->pcmBase);
    std::array<float, 80> row;
    fbankFrame(c->pcm.data(), off, row.data());
    c->fb.push_back(row);
    c->nFrames++;
  }
  uint64_t keepFrom = c->nFrames * kFrameHop;
  if (keepFrom > c->pcmBase) {
    size_t drop = (size_t)std::min<uint64_t>(keepFrom - c->pcmBase, c->pcm.size());
    c->pcm.erase(c->pcm.begin(), c->pcm.begin() + (std::ptrdiff_t)drop);
    c->pcmBase += drop;
  }
  return pump(c);
}

// ---------------- public C API ----------------

extern "C" {

int rb_meanvc2_platform_supported(void) {
#ifdef __APPLE__
  static int cached = -1;
  if (cached >= 0) return cached;
  int ok = 0;
  if (@available(iOS 18.0, *)) ok = 1;
  cached = ok;
  return cached;
#else
  return 1;
#endif
}

int rb_meanvc2_is_ready(rb_meanvc2 *ctx) {
  return (ctx && ctx->ready && !ctx->failed) ? 1 : 0;
}

rb_meanvc2 *rb_meanvc2_create(const char *modelsDir, const char *voiceId) {
  if (!modelsDir || !*modelsDir) return nullptr;
  getTables();
  rb_meanvc2 *c = new rb_meanvc2();
  c->att.assign(kContentAtt, 0.0f);
  c->cnn.assign(kContentCnn, 0.0f);
  c->attNext.assign(kContentAtt, 0.0f);
  c->cnnNext.assign(kContentCnn, 0.0f);
  c->ring.assign(kOutRing, 0.0f);
  c->rng.seed(12345);

  c->ort = OrtGetApiBase()->GetApi(ORT_API_VERSION);
  if (!c->ort) {
    setErr(c, "OrtGetApiBase failed");
    return c;
  }
  OrtStatus *st = c->ort->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "rb_meanvc2", &c->ortEnv);
  if (st) { ortErr(c, st, "CreateEnv"); return c; }
  st = c->ort->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &c->mem);
  if (st) { ortErr(c, st, "CreateCpuMemoryInfo"); return c; }

  std::string dir = modelsDir;
  // v4.0.52：三个会话一律单线程。XR 真机实测（同一台机、同一套模型）：
  //   v4.0.50 单线程 单块 17ms / RTF 0.84；v4.0.51 开 2 线程 单块 21.6ms / RTF 1.12。
  // A12 只有 2 个大核，ORT 的 2 个 intra-op 线程在 Run 之间自旋等活，把 Zego 采集
  // 与播放线程一起挤下大核 —— 结果"并行"反而慢 25%，还让 ring 周期性见底。
  if (!ortSessionCreate(c, dir + "/content_160ms.onnx", &c->soContent, &c->sContent,
                        "load content_160ms.onnx", 1))
    return c;
  if (!ortSessionCreate(c, dir + "/dit_120ms.onnx", &c->soDit, &c->sDit,
                        "load dit_120ms.onnx", 1))
    return c;
  if (!ortSessionCreate(c, dir + "/vocoder.onnx", &c->soVoc, &c->sVoc,
                        "load vocoder.onnx", 1))
    return c;
  if (!loadSpeaker(c, modelsDir, voiceId)) return c;

  // smoke-run the whole chain with 370 ms of zeros. 37*160=5920 samples @16k
  // yields 35 fbank frames: content runs twice -> 28 cond frames -> DiT runs
  // two chunks (6 steps) -> vocoder runs once, so all three ONNX sessions
  // actually execute their input signatures and warm graph/memory pools.
  // (The old 35*160 smoke only reached content: cond=12 < 16, so DiT and
  // vocoder were never validated until the first real call.)
  c->ready = 1;
  c->failed = 0;
  {
    std::vector<float> zeros(37 * kFrameHop, 0.0f);
    if (!feed16(c, zeros.data(), (int)zeros.size())) {
      char keep[512];
      snprintf(keep, sizeof(keep), "%s", c->lastErr[0] ? c->lastErr : "unknown");
      setErr(c, "smoke run failed: %s", keep);
      c->ready = 0;
      c->failed = 1;
      return c;
    }
  }
  resetStream(c);
  resetTransport(c);
  c->failed = 0;
  c->lastErr[0] = 0;
  c->ready = 1;
  return c;
}

int rb_meanvc2_set_speaker(rb_meanvc2 *ctx, const char *modelsDir, const char *voiceId) {
  if (!ctx || !ctx->ready || ctx->failed) return 0;
  if (!modelsDir || !*modelsDir) return 0;
  float tmp[256];
  if (!readSpeaker(ctx, modelsDir, voiceId, tmp)) return 0;
  memcpy(ctx->spk, tmp, sizeof(ctx->spk));
  // 换音色后丢掉旧音色的 DiT 注意力缓存，避免旧音色在 KV cache 里残留；
  // content/fbank/cond/vocoder 的流式状态保留，下一块（约 120ms）即用新声纹。
  ctx->kCache.clear();
  ctx->vCache.clear();
  ctx->cacheLen = 0;
  ctx->spkGen++;      // v4.0.45：换声代际 +1
  ctx->ditSinceSpk = 0; // 从这一刻起，DiT 出的每一块都是新音色
  ctx->lastErr[0] = 0;
  return 1;
}

// v4.0.45：热切可观测性——换声次数 / 换声后已合成块数 / 声纹指纹。
int rb_meanvc2_spk_gen(rb_meanvc2 *ctx) { return ctx ? ctx->spkGen : 0; }
int rb_meanvc2_dit_since_spk(rb_meanvc2 *ctx) { return ctx ? ctx->ditSinceSpk : 0; }
float rb_meanvc2_spk_checksum(rb_meanvc2 *ctx) {
  if (!ctx) return 0.0f;
  float s = 0.0f;
  for (int i = 0; i < 8; i++) s += ctx->spk[i] * (float)(i + 1);
  return s;
}

// 位置表还能跑多少次 content（每次 160ms）。0 = 必须收段，否则下一次
// Slice 就越过 (1,5000,256) 表尾，/Add_10 形状错。
int rb_meanvc2_pos_left(rb_meanvc2 *ctx) {
  if (!ctx) return 0;
  const int64_t maxCalls = (int64_t)((kPosTableLen - kPosWindow) / kOffsetStep);
  int64_t left = maxCalls - (int64_t)ctx->nContent;
  return left > 0 ? (int)left : 0;
}

// 收段：把 content 位置表回绕，音频时间轴不打断。
// 只复位"跟着位置走"的状态——位置计数、content 的 att/cnn 缓存、DiT KV——
// pcm / cond / mel / y / ditIndex 全部保留，所以不会有"入队了但没合成"的那
// 最多 120ms 被丢掉（第一版是 flush+resetStream，实测每段丢 ~108ms，等于
// 每 3.3 分钟在说话中间挖一个洞）。transport（48k 环、重采样状态）本来就不动。
// 调用方必须与 process 互斥（原生侧持 _engLock）。
static void segmentRewind(rb_meanvc2 *c) {
  // 音频绝对帧号继续往前走，只把"段内位置"归零：位置表从头用，
  // fbank/cond 索引靠 posBase 接着算，所以既不越界也不丢帧。
  c->posBase += c->nContent * kStride;
  c->nContent = 0;                                   // offset 回到 kOffsetInit
  memset(c->att.data(), 0, c->att.size() * sizeof(float));
  memset(c->cnn.data(), 0, c->cnn.size() * sizeof(float));
  c->kCache.clear();
  c->vCache.clear();
  c->cacheLen = 0;
}

int rb_meanvc2_segment_reset(rb_meanvc2 *ctx) {
  if (!ctx || !ctx->ready) return 0;
  if (ctx->finished) {
    // 已经 flush 收过尾的流，尾巴都输出完了，没有待合成音频，直接开新流
    // （否则 finished 一直挂着，后续 process 恒返回 0，等于整通哑掉）。
    resetStream(ctx);
  } else {
    segmentRewind(ctx); // 进行中：只回绕位置，pcm/cond/mel 保留，不留空洞
  }
  ctx->failed = 0;
  ctx->lastErr[0] = 0;
  return 1;
}

int rb_meanvc2_process(rb_meanvc2 *ctx, const float *in48, int frames,
                       float *out48, int outCap) {
  if (!ctx || !ctx->ready || ctx->failed) return 0;
  if (!out48 || outCap <= 0) return 0;
  if (frames > 0 && !in48) return 0;

  // 位置表兜底：调用方忘了按 pos_left 收段也不能让它越界——越界就是
  // /Add_10 形状错、content.Run 失败、整通退原声。这里强制收段重置。
  if (frames > 0 && !ctx->finished && rb_meanvc2_pos_left(ctx) <= 0) {
    ctx->lastErr[0] = 0;
    rb_meanvc2_segment_reset(ctx);
  }

  auto t0 = std::chrono::steady_clock::now();
  const Tables &t = getTables();

  // 已 flush 的流不再接收输入，但仍允许把 ring 里的尾巴取完
  if (frames > 0 && !ctx->finished) {
    int pos = 0;
    while (pos < frames) {
      // 4800@48k = 100ms -> 1600@16k 样本，远小于 b16[16k]；
      // 单次传入超大 frames（如整段 1s 以上）也不会把 b16 写越界。
      int take = std::min(frames - pos, 4800);
      for (int i = 0; i < take; i++) {
        float s = in48[pos + i];
        // 输入保险：Zego 上一级链路偶发 NaN/Inf 或超幅值，喂进 ORT 之后
        // 会在图里扩散成整通静音，或者在 Add 这类节点上直接报错。这里夹一遍，
        // 代价是每个样本两个比较。
        if (!std::isfinite(s)) s = 0.0f;
        if (s > 4.0f) s = 4.0f;
        else if (s < -4.0f) s = -4.0f;
        ctx->dl[ctx->dlw] = s;
        ctx->dlw = (ctx->dlw + 1) % kResTaps;
        if (++ctx->decPhase >= 3) {
          ctx->decPhase = 0;
          float s = resDot(t.resH, ctx->dl, ctx->dlw);
          ctx->b16[ctx->b16N++] = s;
        }
      }
      pos += take;
      if (ctx->b16N > 0) {
        int n = ctx->b16N;
        ctx->b16N = 0;
        if (!feed16(ctx, ctx->b16, n)) {
          // 推理失败已写入 lastErr/failed；先把 ring 里已有样本吐给调用方，
          // 后续调用返回 0（由上层读 is_ready/last_error 处理）。
          break;
        }
      }
    }
  }

  int avail = (int)(ctx->ringW - ctx->ringR);
  int m = std::min(avail, outCap);
  if (m > 0) {
    for (int i = 0; i < m; i++) {
      out48[i] = ctx->ring[(size_t)(ctx->ringR % (uint64_t)kOutRing)];
      ctx->ringR++;
    }
  }
  if (ctx->ringW == ctx->ringR) {
    ctx->ringW = 0;
    ctx->ringR = 0;
  }

  double ms = std::chrono::duration<double, std::milli>(
                  std::chrono::steady_clock::now() - t0)
                  .count();
  ctx->costSum += ms;
  if (ms > ctx->maxCost) ctx->maxCost = ms;
  ctx->blocks++;
  return m;
}

int rb_meanvc2_pending(rb_meanvc2 *ctx) {
  return ctx ? (int)(ctx->ringW - ctx->ringR) : 0;
}

int rb_meanvc2_partial(rb_meanvc2 *ctx) {
  if (!ctx) return 0;
  return (int)(ctx->pcm.size() + (size_t)ctx->b16N);
}

int rb_meanvc2_flush(rb_meanvc2 *ctx) {
  if (!ctx || !ctx->ready || ctx->failed || ctx->finished) return 0;
  ctx->finished = 1;
  while ((int)(ctx->ditIndex * kChunk) < (int)condTotal(ctx)) {
    int start = (int)(ctx->ditIndex * kChunk);
    int mid = std::min(start + kChunk, (int)condTotal(ctx));
    int end = std::min(mid + kBlock, (int)condTotal(ctx));
    if (!runDitChunk(ctx, start, end, mid - start)) return 0;
  }
  if (!vocPump(ctx, true)) return 0;
  int T = (int)melTotal(ctx);
  if (T >= 1) {
    if (!emitRangeAbs(ctx, (uint64_t)T * kHop, (uint64_t)(T + 1) * kHop)) return 0;
  }
  return 1;
}

void rb_meanvc2_reset_ring(rb_meanvc2 *ctx) {
  if (!ctx) return;
  resetTransport(ctx);
}

void rb_meanvc2_reset(rb_meanvc2 *ctx) {
  if (!ctx) return;
  resetStream(ctx);
  resetTransport(ctx);
  ctx->failed = 0;
  ctx->lastErr[0] = 0;
}

void rb_meanvc2_recover(rb_meanvc2 *ctx) {
  if (!ctx) return;
  // 只清模型内部流状态，保留 transport：推理偶发失败时，已经合成但还没被
  // 延迟线取走的那点音频不该跟着一起丢（全量 reset 会丢，听感是自愈处一断）。
  resetStream(ctx);
  ctx->failed = 0;
  ctx->lastErr[0] = 0;
}

void rb_meanvc2_destroy(rb_meanvc2 *ctx) {
  if (!ctx) return;
  if (ctx->ort) {
    if (ctx->sContent) ctx->ort->ReleaseSession(ctx->sContent);
    if (ctx->sDit) ctx->ort->ReleaseSession(ctx->sDit);
    if (ctx->sVoc) ctx->ort->ReleaseSession(ctx->sVoc);
    if (ctx->soContent) ctx->ort->ReleaseSessionOptions(ctx->soContent);
    if (ctx->soDit) ctx->ort->ReleaseSessionOptions(ctx->soDit);
    if (ctx->soVoc) ctx->ort->ReleaseSessionOptions(ctx->soVoc);
    if (ctx->mem) ctx->ort->ReleaseMemoryInfo(ctx->mem);
    if (ctx->ortEnv) ctx->ort->ReleaseEnv(ctx->ortEnv);
  }
  delete ctx;
}

void rb_meanvc2_set_gain(rb_meanvc2 *ctx, float gain) {
  if (!ctx) return;
  if (gain < 0.6f) gain = 0.6f;
  if (gain > 2.4f) gain = 2.4f;
  ctx->gain = gain;
}

void rb_meanvc2_stats(rb_meanvc2 *ctx, double *avgMs, double *maxMs, int *blocks) {
  if (!ctx) {
    if (avgMs) *avgMs = 0;
    if (maxMs) *maxMs = 0;
    if (blocks) *blocks = 0;
    return;
  }
  if (avgMs) *avgMs = ctx->blocks > 0 ? ctx->costSum / ctx->blocks : 0.0;
  if (maxMs) *maxMs = ctx->maxCost;
  if (blocks) *blocks = ctx->blocks;
}

// v4.0.51：取分段耗时（累计毫秒 + 调用次数），reset!=0 时清零。
// 插件侧每 3 秒取一次并清，就得到"3 秒窗口内 content/dit/vocoder 各自多少 ms"。
void rb_meanvc2_sections(rb_meanvc2 *ctx, double *contentMs, int *contentN,
                         double *ditMs, int *ditN, double *vocMs, int *vocN,
                         int reset) {
  if (!ctx) {
    if (contentMs) *contentMs = 0;
    if (contentN) *contentN = 0;
    if (ditMs) *ditMs = 0;
    if (ditN) *ditN = 0;
    if (vocMs) *vocMs = 0;
    if (vocN) *vocN = 0;
    return;
  }
  if (contentMs) *contentMs = ctx->secContentMs;
  if (contentN) *contentN = ctx->secContentN;
  if (ditMs) *ditMs = ctx->secDitMs;
  if (ditN) *ditN = ctx->secDitN;
  if (vocMs) *vocMs = ctx->secVocMs;
  if (vocN) *vocN = ctx->secVocN;
  if (reset) {
    ctx->secContentMs = 0.0;
    ctx->secDitMs = 0.0;
    ctx->secVocMs = 0.0;
    ctx->secContentN = 0;
    ctx->secDitN = 0;
    ctx->secVocN = 0;
  }
}

void rb_meanvc2_reset_stats(rb_meanvc2 *ctx) {
  if (!ctx) return;
  ctx->costSum = 0.0;
  ctx->maxCost = 0.0;
  ctx->blocks = 0;
}

const char *rb_meanvc2_last_error(rb_meanvc2 *ctx) {
  if (!ctx) return "";
  return ctx->lastErr;
}


// v4.0.52：降载档切换。steps 只能是 2 或 3；越界按 3 处理。
int rb_meanvc2_set_steps(rb_meanvc2 *ctx, int steps) {
  if (!ctx) return 3;
  int v = (steps == 2) ? 2 : 3;
  ctx->ditSteps = v;
  return v;
}

// v4.0.53：运行时切换 vocoder 上下文（左侧历史帧 / 右侧前瞻帧）。
// 只改窗口尺寸，不动 mel 队列与 vNext，下一次 vocPump 自然按新窗口取。
// 调用方只在块边界调用，避免同一块内窗口尺寸变化。
int rb_meanvc2_set_voc_ctx(rb_meanvc2 *ctx, int left, int right) {
  if (!ctx) return kVocCtx;
  int l = left, r = right;
  if (l < 12) l = 12;
  if (l > 24) l = 24;
  if (r < 6) r = 6;
  if (r > 12) r = 12;
  ctx->vocCtx = l;
  ctx->vocRight = r;
  return l;
}
} // extern "C"