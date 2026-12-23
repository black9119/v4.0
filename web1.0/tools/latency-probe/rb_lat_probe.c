#include "rb_lat_probe.h"
#include <math.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

/* ---------------- 发送端 ---------------- */

void rb_lat_tone_init(rb_lat_tone_t *t, float sr, float freq) {
    memset(t, 0, sizeof(*t));
    t->sr = sr;
    t->freq = freq;
    t->phase = 0.0;
    t->remain = 0;
    t->total = 0;
}

void rb_lat_tone_trigger(rb_lat_tone_t *t, float sr, int dur_ms) {
    t->sr = sr;
    t->total = (int)(sr * dur_ms / 1000.0f);
    t->remain = t->total;
}

void rb_lat_tone_render(rb_lat_tone_t *t, float *pcm, int frames, float amp) {
    if (t->remain <= 0) {
        /* 没在打点时也要推进相位，保持连续，避免下次起音有相位跳变的爆音 */
        double w = 2.0 * M_PI * t->freq / t->sr;
        t->phase = fmod(t->phase + w * frames, 2.0 * M_PI);
        return;
    }
    double w = 2.0 * M_PI * t->freq / t->sr;
    for (int i = 0; i < frames; i++) {
        float env = 1.0f;
        if (t->remain > 0) {
            int done = t->total - t->remain;
            int ramp = (int)(t->sr * 0.004f);          /* 4ms 升降沿，防咔哒 */
            if (ramp < 1) ramp = 1;
            if (done < ramp) env = (float)done / ramp;
            else if (t->remain < ramp) env = (float)t->remain / ramp;
        }
        pcm[i] += (float)(sin(t->phase)) * amp * env;
        t->phase += w;
        if (t->phase > 2.0 * M_PI) t->phase -= 2.0 * M_PI;
        if (t->remain > 0) t->remain--;
    }
}

void rb_lat_tone_render_s16(rb_lat_tone_t *t, short *pcm, int frames, float amp) {
    if (t->remain <= 0) {
        double w = 2.0 * M_PI * t->freq / t->sr;
        t->phase = fmod(t->phase + w * frames, 2.0 * M_PI);
        return;
    }
    float tmp[1024];
    int off = 0;
    while (off < frames) {
        int n = frames - off;
        if (n > 1024) n = 1024;
        for (int i = 0; i < n; i++) tmp[i] = pcm[off + i] / 32768.0f;
        rb_lat_tone_render(t, tmp, n, amp);
        for (int i = 0; i < n; i++) {
            float v = tmp[i] * 32768.0f;
            if (v > 32767.0f) v = 32767.0f;
            if (v < -32768.0f) v = -32768.0f;
            pcm[off + i] = (short)lrintf(v);
        }
        off += n;
        if (t->remain <= 0 && off < frames) {
            /* 这段里打点已经结束，剩下的原样不动 */
            break;
        }
    }
}

/* ---------------- 接收端 ---------------- */

void rb_lat_det_init(rb_lat_det_t *d, float sr, float freq) {
    memset(d, 0, sizeof(*d));
    d->sr = sr;
    d->freq = freq;
    d->c = 2.0f * (float)cos(2.0 * M_PI * freq / sr);
    d->lastHitSec = -1.0;
}

/* 单块：Goertzel 功率 + 总能量。两个都用，靠"占比"排除别的频率和语音 */
static void block_stats(rb_lat_det_t *d, const float *pcm, int frames, float *outTone, float *outTotal) {
    float s1 = 0.0f, s2 = 0.0f, e = 0.0f;
    for (int i = 0; i < frames; i++) {
        float x = pcm[i];
        e += x * x;
        float s0 = x + d->c * s1 - s2;
        s2 = s1;
        s1 = s0;
    }
    float p = s1 * s1 + s2 * s2 - d->c * s1 * s2;
    *outTone = p / ((float)frames * (float)frames);
    *outTotal = e / (float)frames;
}

static int push_and_check(rb_lat_det_t *d, float p, float totalP, double blockSec) {
    d->powers[d->idx] = p;
    d->idx = (d->idx + 1) % RB_LAT_MAX_POWERS;
    if (d->count < RB_LAT_MAX_POWERS) d->count++;

    /* 取 20 分位作为底噪：比均值更抗瞬时干扰 */
    float sorted[RB_LAT_MAX_POWERS];
    memcpy(sorted, d->powers, sizeof(float) * d->count);
    for (int i = 1; i < d->count; i++) {
        float v = sorted[i];
        int j = i - 1;
        while (j >= 0 && sorted[j] > v) { sorted[j + 1] = sorted[j]; j--; }
        sorted[j + 1] = v;
    }
    float floorP = sorted[(int)(d->count * 0.2f)];
    if (floorP < 0.0f) floorP = 0.0f;

    float th = floorP * 8.0f;
    if (th < 3e-6f) th = 3e-6f;

    /* 占该块总能量的比例：纯音很高，别频率/语音漏进来的很低。
       1400Hz 纯音漏到 1000Hz 的占比通常 < 0.02，真打点 > 0.3。 */
    float ratio = totalP > 1e-9f ? p / totalP : 0.0f;
    if (p > th && ratio > 0.12f) {
        if (d->lastHitSec < 0 || (blockSec - d->lastHitSec) > 0.5) {
            d->lastHitSec = blockSec;
            return 1;
        }
    }
    return 0;
}

int rb_lat_det_feed_f32(rb_lat_det_t *d, const float *pcm, int frames, double blockSec) {
    if (frames <= 0) return 0;
    float p = 0.0f, tot = 0.0f;
    block_stats(d, pcm, frames, &p, &tot);
    return push_and_check(d, p, tot, blockSec);
}

int rb_lat_det_feed_s16(rb_lat_det_t *d, const short *pcm, int frames, double blockSec) {
    if (frames <= 0) return 0;
    float s1 = 0.0f, s2 = 0.0f, e = 0.0f;
    for (int i = 0; i < frames; i++) {
        float x = pcm[i] / 32768.0f;
        e += x * x;
        float s0 = x + d->c * s1 - s2;
        s2 = s1;
        s1 = s0;
    }
    float p = (s1 * s1 + s2 * s2 - d->c * s1 * s2) / ((float)frames * (float)frames);
    return push_and_check(d, p, e / (float)frames, blockSec);
}

float rb_lat_det_last_power(const rb_lat_det_t *d) {
    int last = (d->idx - 1 + RB_LAT_MAX_POWERS) % RB_LAT_MAX_POWERS;
    return d->count ? d->powers[last] : 0.0f;
}
