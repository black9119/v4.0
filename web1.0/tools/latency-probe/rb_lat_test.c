/**
 * rb_lat_probe 自测：在这台机器上直接编译运行，验证打点/检测算法本身对。
 * 编译：gcc -O2 -o t rb_lat_probe.c rb_lat_test.c -lm && ./t
 */
#include "rb_lat_probe.h"
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>

#define SR 48000
#define BLOCK 960          /* 20ms，与 App / Zego 帧长一致 */

static int pass = 0, fail = 0;
static void ck(const char *name, int cond, const char *detail) {
    if (cond) { pass++; printf("  ok   %s%s%s\n", name, detail ? " — " : "", detail ? detail : ""); }
    else { fail++; printf("  FAIL %s%s%s\n", name, detail ? " — " : "", detail ? detail : ""); }
}

/* 生成一段音频：底噪 + 指定时刻的打点 */
static void gen(float *buf, int total, const double *bursts, int nb, float freq, float amp, float noise) {
    memset(buf, 0, sizeof(float) * total);
    unsigned seed = 12345;
    for (int i = 0; i < total; i++) {
        seed = seed * 1103515245u + 12345u;
        float r = ((seed >> 16) & 0x7fff) / 16384.0f - 1.0f;
        buf[i] = r * noise;
    }
    rb_lat_tone_t t;
    rb_lat_tone_init(&t, SR, freq);
    for (int b = 0; b < nb; b++) {
        int start = (int)(bursts[b] * SR);
        int dur = (int)(0.040 * SR);
        rb_lat_tone_trigger(&t, SR, 40);
        /* 只渲染这一段，走和 App 相同的接口 */
        float tmp[4800];
        int n = dur < 4800 ? dur : 4800;
        memset(tmp, 0, sizeof(float) * n);
        rb_lat_tone_render(&t, tmp, n, amp);
        for (int i = 0; i < n && start + i < total; i++) buf[start + i] += tmp[i];
    }
}

int main(void) {
    printf("rb_lat_probe 自测（sr=%d, block=%d=20ms）\n\n", SR, BLOCK);

    /* --- 1. 命中时刻准确 --- */
    {
        int total = SR * 3;
        float *buf = malloc(sizeof(float) * total);
        double bursts[2] = { 0.5, 1.5 };
        gen(buf, total, bursts, 2, 1000.0f, 0.5f, 0.002f);

        rb_lat_det_t d; rb_lat_det_init(&d, SR, 1000.0f);
        double hits[8]; int nh = 0;
        for (int off = 0; off + BLOCK <= total; off += BLOCK) {
            if (rb_lat_det_feed_f32(&d, buf + off, BLOCK, (double)off / SR)) {
                if (nh < 8) hits[nh++] = (double)off / SR;
            }
        }
        char detail[128];
        snprintf(detail, sizeof(detail), "命中 %d 次: %.3fs %.3fs", nh, nh > 0 ? hits[0] : -1, nh > 1 ? hits[1] : -1);
        int okCount = (nh == 2);
        ck("命中次数 = 打点次数", okCount, detail);
        int err0 = nh > 0 ? (int)fabs(hits[0] - 0.5) * 1000 : 9999;
        int err1 = nh > 1 ? (int)fabs(hits[1] - 1.5) * 1000 : 9999;
        snprintf(detail, sizeof(detail), "误差 %dms / %dms（一个块 = 20ms）", err0, err1);
        ck("命中时刻误差 <= 20ms", err0 <= 20 && err1 <= 20, detail);
        free(buf);
    }

    /* --- 2. 静音+噪声不应误报 --- */
    {
        int total = SR * 4;
        float *buf = malloc(sizeof(float) * total);
        gen(buf, total, NULL, 0, 1000.0f, 0.0f, 0.01f);
        rb_lat_det_t d; rb_lat_det_init(&d, SR, 1000.0f);
        int nh = 0;
        for (int off = 0; off + BLOCK <= total; off += BLOCK)
            nh += rb_lat_det_feed_f32(&d, buf + off, BLOCK, (double)off / SR);
        char detail[64]; snprintf(detail, sizeof(detail), "误报 %d 次", nh);
        ck("纯噪声无假命中", nh == 0, detail);
        free(buf);
    }

    /* --- 3. 频率选择性：发 1400 测 1000 不该命中 --- */
    {
        int total = SR * 3;
        float *buf = malloc(sizeof(float) * total);
        double bursts[2] = { 0.5, 1.5 };
        gen(buf, total, bursts, 2, 1400.0f, 0.5f, 0.002f);
        rb_lat_det_t d; rb_lat_det_init(&d, SR, 1000.0f);
        int nh = 0;
        for (int off = 0; off + BLOCK <= total; off += BLOCK)
            nh += rb_lat_det_feed_f32(&d, buf + off, BLOCK, (double)off / SR);
        char detail[64]; snprintf(detail, sizeof(detail), "串台命中 %d 次", nh);
        ck("只认自己的频率（1400→1000 不触发）", nh == 0, detail);
        free(buf);
    }

    /* --- 4. s16 路径与 f32 一致 --- */
    {
        int total = SR * 2;
        short *s = malloc(sizeof(short) * total);
        float *f = malloc(sizeof(float) * total);
        double bursts[1] = { 0.8 };
        gen(f, total, bursts, 1, 1000.0f, 0.5f, 0.002f);
        for (int i = 0; i < total; i++) s[i] = (short)lrintf(f[i] * 32767.0f);

        rb_lat_det_t d; rb_lat_det_init(&d, SR, 1000.0f);
        int nh = 0; double hit = -1;
        for (int off = 0; off + BLOCK <= total; off += BLOCK) {
            if (rb_lat_det_feed_s16(&d, s + off, BLOCK, (double)off / SR)) { nh++; hit = (double)off / SR; }
        }
        char detail[96]; snprintf(detail, sizeof(detail), "命中 %d 次，时刻 %.3fs（期望 0.8s）", nh, hit);
        ck("s16 路径可用", nh == 1 && fabs(hit - 0.8) <= 0.02, detail);
        free(s); free(f);
    }

    /* --- 5. 打点叠加不破坏原始音频（无触发时逐样本相等） --- */
    {
        float buf[960], ref[960];
        for (int i = 0; i < 960; i++) { buf[i] = ref[i] = (float)sin(i * 0.01) * 0.3f; }
        rb_lat_tone_t t; rb_lat_tone_init(&t, SR, 1000.0f);
        rb_lat_tone_render(&t, buf, 960, 0.5f);
        int same = (memcmp(buf, ref, sizeof(buf)) == 0);
        ck("未触发时是空操作（不改变一帧样本）", same, NULL);
    }

    printf("\n通过 %d / 失败 %d\n", pass, fail);
    return fail ? 1 : 0;
}
