/**
 * rb_lat_probe —— 端到端延迟打点核心（C99，无依赖）
 *
 * 只做两件事：
 *   1) 在发送端 PCM 里叠一个短促纯音（打点）
 *   2) 在接收端 PCM 里检测这个纯音，报出命中时刻
 *
 * 为什么用纯音而不是时间戳：时间戳塞不进音频流（Zego/WebRTC 都不让你往 payload 里加东西），
 * 而纯音能被真实地"听见"，所以它量的是嘴到耳的全链路，包含所有缓冲。
 *
 * 用法（发送端）：
 *     static rb_lat_tone_t tone;  rb_lat_tone_init(&tone, 48000, 1000.0f);
 *     // 每 1.2s 触发一次，持续 40ms
 *     rb_lat_tone_render(&tone, pcm, frames, amp);   // 在采集回调里叠加（对 PCM 做加法）
 *
 * 用法（接收端）：
 *     static rb_lat_det_t det;  rb_lat_det_init(&det, 48000, 1000.0f);
 *     int hit = rb_lat_det_feed(&det, pcm, frames);  // 返回非 0 表示这一块检测到打点
 *
 * 时间对齐：命中时刻用接收端自己的时钟记，再通过信令做一次 NTP 式校时换算，
 * 得到单程延迟。校时部分不在本文件（依赖各自信令通道）。
 */
#ifndef RB_LAT_PROBE_H
#define RB_LAT_PROBE_H

#include <stddef.h>

/* ---------------- 发送端：打点音 ---------------- */
typedef struct {
    float sr;            /* 采样率，如 48000 */
    float freq;          /* 打点频率，如 1000 / 1400 */
    double phase;        /* 相位累加器 */
    int remain;          /* 剩余要发声的采样数 */
    int total;           /* 一次打点总采样数 */
} rb_lat_tone_t;

void rb_lat_tone_init(rb_lat_tone_t *t, float sr, float freq);
/* 触发一次打点，dur_ms 毫秒 */
void rb_lat_tone_trigger(rb_lat_tone_t *t, float sr, int dur_ms);
/* 把打点叠加进 float PCM（-1..1）。没触发时是纯粹的空操作。 */
void rb_lat_tone_render(rb_lat_tone_t *t, float *pcm, int frames, float amp);
/* 同上，叠加进 int16 PCM */
void rb_lat_tone_render_s16(rb_lat_tone_t *t, short *pcm, int frames, float amp);

/* ---------------- 接收端：检测 ---------------- */
#define RB_LAT_MAX_POWERS 80

typedef struct {
    float sr;
    float freq;
    float c;                          /* 2*cos(2*pi*f/sr) */
    float powers[RB_LAT_MAX_POWERS];
    int   count;                      /* 已填的功率个数（<=80） */
    int   idx;                        /* 环形写指针 */
    double lastHitSec;                /* 上次命中时刻（秒），用于冷却 */
} rb_lat_det_t;

void rb_lat_det_init(rb_lat_det_t *d, float sr, float freq);
/* 喂一块 PCM。blockSec 是该块起始时刻（秒）。返回 1 表示命中。 */
int  rb_lat_det_feed_f32(rb_lat_det_t *d, const float *pcm, int frames, double blockSec);
int  rb_lat_det_feed_s16(rb_lat_det_t *d, const short *pcm, int frames, double blockSec);
/* 当前块的纯音功率（调试用） */
float rb_lat_det_last_power(const rb_lat_det_t *d);

#endif /* RB_LAT_PROBE_H */
