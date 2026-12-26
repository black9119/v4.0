#ifndef rb_meanvc2_h
#define rb_meanvc2_h

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// MeanVC2 端侧流式变声（ONNX Runtime，iOS 18+）。
///
/// 与网页版 meanvc2/js/mv2_engine.js 的 120ms 预设逐步对齐：
///   16k 单声道
///   → kaldi fbank 80 维（400 窗 / 160 hop / 512 FFT）
///   → FastU2++ content encoder（19 帧窗、stride 16、带 att/cnn cache）
///   → 4× 因果分段线性上采样 cond(256)
///   → DiT mean-flow（12 帧块 + 4 帧前瞻，3 步 t=1→0，KV cache 跨块）
///   → Vocos vocoder（流式左右上下文窗口）
///   → ISTFT n_fft=640 / hop=160
/// 引擎对外仍是 48k 单声道 float（内部 48k↔16k 抗混叠重采样），
/// 由 RbVoicePlugin 的异步工作线程持续喂入并取回处理结果。
typedef struct rb_meanvc2 rb_meanvc2;

/// 平台是否支持（只在 iOS 18 及以上启用 ONNX Runtime）
int rb_meanvc2_platform_supported(void);

/// 是否已成功装载（会话创建 + 冒烟推理通过）
int rb_meanvc2_is_ready(rb_meanvc2 *ctx);

/// 创建并装载。modelsDir 目录下必须有：
///   content_160ms.onnx / dit_120ms.onnx / vocoder.onnx
///   spk_<voiceShort>.f32（1024 字节 = 256 个小端 float32）
/// voiceId 形如 mv_yuqian；也兼容直接传短名 yuqian。
rb_meanvc2 *rb_meanvc2_create(const char *modelsDir, const char *voiceId);

/// 输入 48k 单声道 float，输出 48k 单声道 float，返回写出样本数。
/// 内部环形缓冲；还没产出时返回 0（正常流式延迟）。
/// in48 传 NULL 且 frames<=0 时只排空环形缓冲。
int rb_meanvc2_process(rb_meanvc2 *ctx, const float *in48, int frames,
                       float *out48, int outCap);

/// 环形缓冲里还有多少 48k 样本可读
int rb_meanvc2_pending(rb_meanvc2 *ctx);

/// 还没形成一帧 fbank 的 16k 样本数
int rb_meanvc2_partial(rb_meanvc2 *ctx);

/// 结束当前语句：补齐剩余 DiT / vocoder 并输出尾部。之后需要 reset 才能复用。
int rb_meanvc2_flush(rb_meanvc2 *ctx);

/// 换时钟域（蓝牙 HFP 接通/断开）时调用：丢重采样状态与输出环，
/// 避免旧采样率的数据在新格式下被放出来。
void rb_meanvc2_reset_ring(rb_meanvc2 *ctx);

/// 清空流式状态（不销毁 ONNX 会话），换通话时调用。
void rb_meanvc2_reset(rb_meanvc2 *ctx);

/// 轻量恢复：只清流式状态与失败标记，**不动 transport（48k 输出环/重采样）**。
/// 推理偶发失败后先用它续命——全量 reset 会把已合成但还没被取走的音频一起丢掉，
/// 表现就是自愈瞬间一声断掉。必须与 process 互斥。
void rb_meanvc2_recover(rb_meanvc2 *ctx);

/// content 位置表还能跑多少次（每次 160ms）。到 0 之前必须 segment_reset，
/// 否则 Slice 越过表尾，/Add_10 形状错、content.Run 失败、整通退原声。
int rb_meanvc2_pos_left(rb_meanvc2 *ctx);

/// 收段：把 content 位置表回绕（位置计数 + att/cnn + DiT KV 复位），
/// pcm/cond/mel 保留，音频时间轴不打断、不留空洞。必须与 process 互斥。
int rb_meanvc2_segment_reset(rb_meanvc2 *ctx);

void rb_meanvc2_destroy(rb_meanvc2 *ctx);

/// 输出增益（默认 1.0；在 16k→48k 插值后乘）
void rb_meanvc2_set_gain(rb_meanvc2 *ctx, float gain);

/// 通话中热切音色：只读取并替换 256 维声纹，清空 DiT KV cache，
/// 不重建 ONNX 会话、不打断 content/fbank 流。返回 1 成功，0 失败。
/// 调用方必须和 rb_meanvc2_process 互斥（原生侧用 _engLock 串行化）。
int rb_meanvc2_set_speaker(rb_meanvc2 *ctx, const char *modelsDir, const char *voiceId);

/// v4.0.45：热切可观测性。
/// spk_gen 每次成功换声纹自增；dit_since_spk 表示换了之后又合成过多少块 DiT
/// （>0 = 新音色确实在出声，而不是只改了个变量）；spk_checksum 是声纹前 8 维的
/// 加权指纹，日志里对一下就知道"到底换成哪一条向量了"。
int rb_meanvc2_spk_gen(rb_meanvc2 *ctx);
int rb_meanvc2_dit_since_spk(rb_meanvc2 *ctx);
float rb_meanvc2_spk_checksum(rb_meanvc2 *ctx);

/// 推理耗时统计（毫秒），blocks 为 process 调用次数
void rb_meanvc2_stats(rb_meanvc2 *ctx, double *avgMs, double *maxMs, int *blocks);

/// v4.0.51：分段耗时（累计毫秒 + 调用次数），reset!=0 时清零。
/// 插件每 3 秒取一次并清，日志里就是"3 秒窗口 content=x ms×n dit=… voc=…"。
void rb_meanvc2_sections(rb_meanvc2 *ctx, double *contentMs, int *contentN,
                         double *ditMs, int *ditN, double *vocMs, int *vocN,
                         int reset);
void rb_meanvc2_reset_stats(rb_meanvc2 *ctx);

/// v4.0.52：运行时切换 DiT 采样步数（2=降载档 / 3=常态）。只在块边界调用。
int rb_meanvc2_set_steps(rb_meanvc2 *ctx, int steps);

/// v4.0.53：运行时切换 vocoder 上下文（左侧历史帧 / 右侧前瞻帧，夹到 12..24 / 6..12）。
/// 热降频时缩小窗口换算力；只在块边界调用。返回实际生效的左侧帧数。
int rb_meanvc2_set_voc_ctx(rb_meanvc2 *ctx, int left, int right);

/// 最近一次错误描述（创建/推理失败时用于日志）
const char *rb_meanvc2_last_error(rb_meanvc2 *ctx);

#ifdef __cplusplus
}
#endif

#endif