// Mac tests for the MixerAudio boost DSP core (audio/Boost.h).
// Build: clang -DMX_BOOST_TEST -I.. tools/boost-test.c -o /tmp/boost-test && /tmp/boost-test
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../audio/Boost.h"

#define SR 48000.0
#define FRAMES 1024
#define NBUF 94 // about 2 s at 48 kHz

static int failures;

static void report(int ok, int num, const char *fmt, ...) __attribute__((format(printf, 3, 4)));
static void report(int ok, int num, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    printf("%s %d: ", ok ? "PASS" : "FAIL", num);
    vprintf(fmt, ap);
    printf("\n");
    va_end(ap);
    if (!ok) failures++;
}

static AudioBufferList *abl_new(int nbuf, int ch, int frames) {
    AudioBufferList *a = calloc(1, sizeof(AudioBufferList) + (nbuf - 1) * sizeof(AudioBuffer));
    a->mNumberBuffers = nbuf;
    for (int b = 0; b < nbuf; b++) {
        a->mBuffers[b].mNumberChannels = ch;
        a->mBuffers[b].mDataByteSize = frames * ch * 4;
        a->mBuffers[b].mData = calloc(frames * ch, 4);
    }
    return a;
}

static void abl_free(AudioBufferList *a) {
    for (uint32_t b = 0; b < a->mNumberBuffers; b++) free(a->mBuffers[b].mData);
    free(a);
}

// interleaved source (frames x ch) -> ABL: one interleaved buffer, or ch mono buffers
static AudioBufferList *abl_from(int inter, int ch, int frames, const float *src) {
    AudioBufferList *a = inter ? abl_new(1, ch, frames) : abl_new(ch, 1, frames);
    for (int b = 0; b < (int)a->mNumberBuffers; b++) {
        float *x = a->mBuffers[b].mData;
        for (int f = 0; f < frames; f++) {
            if (inter) for (int c = 0; c < ch; c++) x[f * ch + c] = src[f * ch + c];
            else x[f] = src[f * ch + b];
        }
    }
    return a;
}

static void abl_to(const AudioBufferList *a, int inter, int ch, int frames, float *dst) {
    for (int b = 0; b < (int)a->mNumberBuffers; b++) {
        const float *x = a->mBuffers[b].mData;
        for (int f = 0; f < frames; f++) {
            if (inter) for (int c = 0; c < ch; c++) dst[f * ch + c] = x[f * ch + c];
            else dst[f * ch + b] = x[f];
        }
    }
}

// Runs consecutive buffers through the boost with a per-buffer target and limiter params.
// src/dst are frames x ch interleaved.
static bool run_stream_p(int inter, int ch, int nbuf, int frames, const float *src, const float *targets,
                         const MXBoostParams *params, float *dst) {
    MXBoostState st = {0};
    bool all = true;
    for (int k = 0; k < nbuf; k++) {
        const float *s = src + (size_t)k * frames * ch;
        float *d = dst + (size_t)k * frames * ch;
        AudioBufferList *a = abl_from(inter, ch, frames, s);
        if (!mxBoostProcess(&st, a, targets[k], &params[k])) all = false;
        abl_to(a, inter, ch, frames, d);
        abl_free(a);
    }
    return all;
}

static bool run_stream(int inter, int ch, int nbuf, int frames, const float *src, const float *targets, float *dst) {
    MXBoostParams *params = malloc(nbuf * sizeof *params);
    for (int k = 0; k < nbuf; k++) params[k] = mxBoostDefaultParams;
    bool ok = run_stream_p(inter, ch, nbuf, frames, src, targets, params, dst);
    free(params);
    return ok;
}

static float sine_at(double n, float amp) { return (float)(amp * sin(2.0 * M_PI * 1000.0 * n / SR)); }

static void fill_sine(float *x, int nframes, int ch, float amp, double start) {
    for (int f = 0; f < nframes; f++)
        for (int c = 0; c < ch; c++) x[f * ch + c] = sine_at(start + f, amp);
}

static float frame_peak(const float *y, int frames, int ch) {
    float p = 0;
    for (int i = 0; i < frames * ch; i++) if (fabsf(y[i]) > p) p = fabsf(y[i]);
    return p;
}

// Shared checks for the limited sine tests: every sample under the ceiling, per-buffer peak at the ceiling after 0.5 s.
static void limit_checks(int num, const char *what, const float *y, int ch, float ceiling) {
    float worst = 0, dev = 0;
    int cnt = 0;
    for (int k = 0; k < NBUF; k++) {
        float p = frame_peak(y + (size_t)k * FRAMES * ch, FRAMES, ch);
        if (p > worst) worst = p;
        if (k * FRAMES >= 0.5 * SR) {
            float d = fabsf(p - ceiling) / ceiling;
            if (d > dev) dev = d;
            cnt++;
        }
    }
    report(worst <= ceiling + 1e-6f && dev <= 0.005f, num,
           "%s: max|y|=%.6f (ceiling %.6f), worst per-buffer deviation after 0.5 s=%.4f%% over %d buffers",
           what, worst, ceiling, dev * 100, cnt);
}

static void test1(void) {
    int n = NBUF * FRAMES;
    float *x = malloc(n * 4), *y = malloc(n * 4), *t = malloc(NBUF * 4);
    fill_sine(x, n, 1, 0.5f, 0);
    for (int k = 0; k < NBUF; k++) t[k] = 1.0f;
    run_stream(0, 1, NBUF, FRAMES, x, t, y);
    float maxd = 0;
    for (int i = 0; i < n; i++) if (fabsf(y[i] - x[i]) > maxd) maxd = fabsf(y[i] - x[i]);
    report(maxd == 0.0f, 1, "target 1.0, sine 0.5, %d frames: max|y-x|=%g", n, maxd);
    free(x); free(y); free(t);
}

static void test2(void) {
    int n = NBUF * FRAMES;
    float *x = malloc(n * 4), *y = malloc(n * 4), *t = malloc(NBUF * 4);
    fill_sine(x, n, 1, 0.9f, 0);
    for (int k = 0; k < NBUF; k++) t[k] = 2.0f;
    run_stream(0, 1, NBUF, FRAMES, x, t, y);
    limit_checks(2, "target 2.0, sine 0.9, mono planar", y, 1, mxBoostDefaultParams.ceiling);
    free(x); free(y); free(t);
}

static void test3(void) {
    int n = NBUF * FRAMES;
    float *x = malloc(n * 4), *y = malloc(n * 4), *t = malloc(NBUF * 4);
    fill_sine(x, n, 1, 0.3f, 0);
    for (int k = 0; k < NBUF; k++) t[k] = 1.5f;
    run_stream(0, 1, NBUF, FRAMES, x, t, y);
    float maxd = 0;
    for (int i = FRAMES; i < n; i++) {
        float d = fabsf(y[i] - 1.5f * x[i]);
        if (d > maxd) maxd = d;
    }
    report(maxd <= 1e-6f, 3, "target 1.5, sine 0.3: from buffer 2 on max|y-1.5x|=%g (first buffer ramps 1.0->1.5)", maxd);
    free(x); free(y); free(t);
}

// silence buffer, then a buffer whose first 10 samples are 2.0; optional sine 0.5 after the burst
static float *burst_stream(int nbuf, int with_sine, float **keep_x) {
    int n = nbuf * FRAMES;
    float *x = calloc(n, 4);
    for (int i = 0; i < 10; i++) x[FRAMES + i] = 2.0f;
    if (with_sine) for (int i = FRAMES + 10; i < n; i++) x[i] = sine_at(i, 0.5f);
    *keep_x = x;
    return x;
}

static void test4(void) {
    int nbuf = 2;
    float *x, *t = malloc(nbuf * 4), *y = malloc(nbuf * FRAMES * 4);
    burst_stream(nbuf, 0, &x);
    t[0] = t[1] = 1.0f;
    run_stream(0, 1, nbuf, FRAMES, x, t, y);
    float mx = frame_peak(y, nbuf * FRAMES, 1);
    float T = mxBoostDefaultParams.ceiling;
    report(mx <= T + 1e-6f && mx > 0.88f, 4, "target 1.0, silence then 10 samples at 2.0: max|y|=%.6f (ceiling %.6f)", mx, T);
    free(x); free(t); free(y);
}

static void test5(void) {
    int nbuf = 32;
    float *x, *t = malloc(nbuf * 4), *y = malloc((size_t)nbuf * FRAMES * 4);
    burst_stream(nbuf, 1, &x);
    for (int k = 0; k < nbuf; k++) t[k] = 1.0f;
    run_stream(0, 1, nbuf, FRAMES, x, t, y);
    int from = FRAMES + 24000, to = from + 480;
    float minLim = 2.0f;
    int cnt = 0;
    for (int i = from; i < to; i++) {
        if (fabsf(x[i]) <= 0.01f) continue;
        float lim = y[i] / x[i];
        if (lim < minLim) minLim = lim;
        cnt++;
    }
    report(cnt > 0 && minLim > 0.99f, 5, "500 ms after burst (10 ms window): min lim=%.5f over %d samples with |x|>0.01", minLim, cnt);
    free(x); free(t); free(y);
}

static void test6(void) {
    int ch = 2;
    int n = NBUF * FRAMES;
    float *x = malloc((size_t)n * ch * 4), *y = malloc((size_t)n * ch * 4), *t = malloc(NBUF * 4);
    fill_sine(x, n, ch, 0.9f, 0);
    for (int k = 0; k < NBUF; k++) t[k] = 2.0f;
    run_stream(1, ch, NBUF, FRAMES, x, t, y);
    limit_checks(6, "interleaved 2ch, target 2.0, sine 0.9", y, ch, mxBoostDefaultParams.ceiling);
    free(x); free(y); free(t);
}

static void test7(void) {
    int nbuf = 6;
    int n = nbuf * FRAMES;
    float *x = malloc(n * 4), *y = malloc(n * 4), *t = malloc(nbuf * 4);
    fill_sine(x, n, 1, 0.2f, 0);
    for (int k = 0; k < nbuf; k++) t[k] = k < 4 ? 1.0f : 2.0f; // switch at buffer 4
    run_stream(0, 1, nbuf, FRAMES, x, t, y);
    int base = 4 * FRAMES;
    float maxStep = 0;
    int valid = 0, mono = 1;
    for (int i = base; i + 1 < base + FRAMES; i++) {
        if (fabsf(x[i]) <= 0.01f || fabsf(x[i + 1]) <= 0.01f) continue;
        float r0 = y[i] / x[i], r1 = y[i + 1] / x[i + 1];
        float step = fabsf(r1 - r0);
        if (step > maxStep) maxStep = step;
        if (r1 < r0 - 1e-6f) mono = 0;
        valid++;
    }
    float limit = 1.0f / 1024 + 1e-5f;
    report(valid > 0 && maxStep <= limit && mono, 7,
           "switch 1.0->2.0 inside buffer 4: max step of y/x=%.6f (limit %.6f), monotonic=%s, %d frame pairs",
           maxStep, limit, mono ? "yes" : "no", valid);
    free(x); free(y); free(t);
}

static void test8(void) {
    AudioBufferList *a = abl_new(2, 1, FRAMES);
    float *s0 = a->mBuffers[0].mData, *s1 = a->mBuffers[1].mData;
    for (int i = 0; i < FRAMES; i++) { s0[i] = sine_at(i, 0.5f); s1[i] = sine_at(i, 0.5f); }
    s1[500] = NAN;
    AudioBufferList *copy = abl_new(2, 1, FRAMES);
    memcpy(copy->mBuffers[0].mData, s0, FRAMES * 4);
    memcpy(copy->mBuffers[1].mData, s1, FRAMES * 4);
    MXBoostState st = {0};
    bool ok = mxBoostProcess(&st, a, 2.0f, &mxBoostDefaultParams);
    int same = memcmp(a->mBuffers[0].mData, copy->mBuffers[0].mData, FRAMES * 4) == 0 &&
               memcmp(a->mBuffers[1].mData, copy->mBuffers[1].mData, FRAMES * 4) == 0;
    report(!ok && same, 8, "NaN in one sample: returned %s, buffer %s", ok ? "true" : "false", same ? "byte-identical" : "MODIFIED");
    abl_free(a); abl_free(copy);
}

static void test9(void) {
    AudioBufferList *a = abl_new(2, 1, FRAMES);
    a->mBuffers[1].mDataByteSize = (FRAMES - 24) * 4; // 1000 frames against 1024
    float *s0 = a->mBuffers[0].mData, *s1 = a->mBuffers[1].mData;
    for (int i = 0; i < FRAMES; i++) s0[i] = sine_at(i, 0.5f);
    for (int i = 0; i < FRAMES - 24; i++) s1[i] = sine_at(i, 0.5f);
    float *c0 = malloc(FRAMES * 4), *c1 = malloc(FRAMES * 4);
    memcpy(c0, s0, FRAMES * 4);
    memcpy(c1, s1, FRAMES * 4);
    MXBoostState st = {0};
    bool ok = mxBoostProcess(&st, a, 2.0f, &mxBoostDefaultParams);
    int same = memcmp(s0, c0, FRAMES * 4) == 0 && memcmp(s1, c1, (FRAMES - 24) * 4) == 0;
    report(!ok && same, 9, "mismatched frames (1024 vs 1000): returned %s, buffers %s", ok ? "true" : "false", same ? "untouched" : "MODIFIED");
    free(a->mBuffers[0].mData); free(a->mBuffers[1].mData); free(a); free(c0); free(c1);
}

static void test10(void) {
    MXBoostParams p = mxBoostMakeParams(true, 80, -3.0f);
    int n = NBUF * FRAMES;
    float *x = malloc(n * 4), *y = malloc(n * 4), *t = malloc(NBUF * 4);
    fill_sine(x, n, 1, 0.9f, 0);
    for (int k = 0; k < NBUF; k++) t[k] = 2.0f;
    MXBoostParams *pb = malloc(NBUF * sizeof *pb);
    for (int k = 0; k < NBUF; k++) pb[k] = p;
    run_stream_p(0, 1, NBUF, FRAMES, x, t, pb, y);
    limit_checks(10, "ceiling -3 dB, target 2.0, sine 0.9", y, 1, powf(10.0f, -3.0f / 20.0f));
    free(x); free(y); free(t); free(pb);
}

static void test11(void) {
    MXBoostParams p = mxBoostMakeParams(true, 80, -0.3f);
    int n = NBUF * FRAMES;
    float *x = malloc(n * 4), *y = malloc(n * 4), *t = malloc(NBUF * 4);
    fill_sine(x, n, 1, 0.9f, 0);
    for (int k = 0; k < NBUF; k++) t[k] = 2.0f;
    MXBoostParams *pb = malloc(NBUF * sizeof *pb);
    for (int k = 0; k < NBUF; k++) pb[k] = p;
    run_stream_p(0, 1, NBUF, FRAMES, x, t, pb, y);
    limit_checks(11, "ceiling -0.3 dB, target 2.0, sine 0.9", y, 1, powf(10.0f, -0.3f / 20.0f));
    free(x); free(y); free(t); free(pb);
}

// Mean limiter gain over the window [from, to) of samples with |x| > 0.01, and the minimum.
static void lim_window(const float *x, const float *y, int from, int to, float *mean, float *min) {
    double sum = 0;
    int cnt = 0;
    float mn = 2.0f;
    for (int i = from; i < to; i++) {
        if (fabsf(x[i]) <= 0.01f) continue;
        float lim = y[i] / x[i];
        sum += lim;
        if (lim < mn) mn = lim;
        cnt++;
    }
    *mean = cnt ? (float)(sum / cnt) : 0;
    *min = cnt ? mn : 0;
}

static void test12(void) {
    int nbuf = 80;
    int n = nbuf * FRAMES;
    int burstEnd = FRAMES + 10; // burst at the start of buffer 1
    float *x = calloc(n, 4), *y = malloc(n * 4), *t = malloc(nbuf * 4);
    for (int i = 0; i < 10; i++) x[FRAMES + i] = 2.0f;
    for (int i = FRAMES + 10; i < n; i++) x[i] = sine_at(i, 0.5f);
    for (int k = 0; k < nbuf; k++) t[k] = 1.0f;
    const float rel[3] = {30, 80, 200};
    const char *name[3] = {"punchy 30 ms", "normal 80 ms", "gentle 200 ms"};
    float at20[3], at100[3], min15[3];
    for (int r = 0; r < 3; r++) {
        MXBoostParams p = mxBoostMakeParams(true, rel[r], -1.0f);
        MXBoostParams *pb = malloc(nbuf * sizeof *pb);
        for (int k = 0; k < nbuf; k++) pb[k] = p;
        run_stream_p(0, 1, nbuf, FRAMES, x, t, pb, y);
        free(pb);
        float mean, mn;
        lim_window(x, y, burstEnd + 960, burstEnd + 1440, &mean, &mn); // 20-30 ms after the burst
        at20[r] = mean;
        lim_window(x, y, burstEnd + 4800, burstEnd + 6240, &mean, &mn); // 100-130 ms after the burst
        at100[r] = mean;
        lim_window(x, y, burstEnd + 72000, burstEnd + 72480, &mean, &min15[r]); // 1.5 s after the burst
    }
    for (int r = 0; r < 3; r++)
        printf("  %s: mean lim 20-30 ms after burst=%.4f, 100-130 ms=%.4f, min lim 1.5 s after=%.5f\n",
               name[r], at20[r], at100[r], min15[r]);
    int ordered = at20[0] > at20[1] && at20[1] > at20[2];
    int recovered = min15[0] > 0.99f && min15[1] > 0.99f && min15[2] > 0.99f;
    report(ordered && recovered, 12, "release 30/80/200 ms, lim 20-30 ms after burst: punchy %.4f > normal %.4f > gentle %.4f; all > 0.99 by 1.5 s: %s",
           at20[0], at20[1], at20[2], recovered ? "yes" : "no");
    free(x); free(y); free(t);
}

static void test13(void) {
    MXBoostParams p = mxBoostMakeParams(false, 80, -1.0f);
    int n = NBUF * FRAMES;
    float *x = malloc(n * 4), *y = malloc(n * 4), *t = malloc(NBUF * 4);
    fill_sine(x, n, 1, 0.9f, 0);
    for (int k = 0; k < NBUF; k++) t[k] = 2.0f;
    MXBoostParams *pb = malloc(NBUF * sizeof *pb);
    for (int k = 0; k < NBUF; k++) pb[k] = p;
    run_stream_p(0, 1, NBUF, FRAMES, x, t, pb, y);
    float maxd = 0, peak = 0;
    for (int i = FRAMES; i < n; i++) {
        float d = fabsf(y[i] - 2.0f * x[i]);
        if (d > maxd) maxd = d;
    }
    peak = frame_peak(y, n, 1);
    report(maxd <= 1e-6f, 13, "limit off, target 2.0, sine 0.9: from buffer 2 on max|y-2.0x|=%g, peak |y|=%.6f (not limited)", maxd, peak);
    free(x); free(y); free(t); free(pb);
}

static void test14(void) {
    int nbuf = 6;
    int n = nbuf * FRAMES;
    float *x = malloc(n * 4), *y = malloc(n * 4), *t = malloc(nbuf * 4);
    fill_sine(x, n, 1, 0.9f, 0);
    for (int k = 0; k < nbuf; k++) t[k] = 2.0f;
    MXBoostParams *pb = malloc(nbuf * sizeof *pb);
    for (int k = 0; k < nbuf; k++) pb[k] = mxBoostMakeParams(k >= 3, 80, -1.0f); // limiter switched on at buffer 3
    run_stream_p(0, 1, nbuf, FRAMES, x, t, pb, y);
    float worst = 0;
    for (int i = 3 * FRAMES; i < n; i++) if (fabsf(y[i]) > worst) worst = fabsf(y[i]);
    float ceiling = pb[nbuf - 1].ceiling; // -1 dB as the setting computes it (0.891251; the literal default is 0.891)
    float offPeak = frame_peak(y, 3 * FRAMES, 1);
    report(worst <= ceiling + 1e-6f && offPeak > 1.5f, 14, "limit off->on at buffer 3, target 2.0: peak before %.6f, max|y| after on %.6f (ceiling %.6f)",
           offPeak, worst, ceiling);
    free(x); free(y); free(t); free(pb);
}


// Loudness: a quiet bed (0.4 sine) with 0.95 transients every 10 ms, boosted 2x. The soft clipper keeps the bed loud
// where the limiter alone turns everything down after each transient.
static void loud_signal(float *x, int n) {
    for (int i = 0; i < n; i++) x[i] = sine_at(i, 0.4f) + ((i % 480) < 24 ? 0.55f : 0.0f);
}
static double rms_after(const float *y, int n, int from) {
    double s = 0;
    for (int i = from; i < n; i++) s += (double)y[i] * y[i];
    return sqrt(s / (n - from));
}
static void test15(void) {
    int n = NBUF * FRAMES;
    float *x = malloc(n * 4), *a = malloc(n * 4), *b = malloc(n * 4), *t = malloc(NBUF * 4);
    loud_signal(x, n);
    for (int k = 0; k < NBUF; k++) t[k] = 2.0f;
    MXBoostParams p = mxBoostMakeParams(true, 80, -1.0f), q = p;
    q.knee = mxBoostKnee(50);
    MXBoostParams *pa = malloc(NBUF * sizeof *pa), *pb = malloc(NBUF * sizeof *pb);
    for (int k = 0; k < NBUF; k++) { pa[k] = p; pb[k] = q; }
    run_stream_p(0, 1, NBUF, FRAMES, x, t, pa, a);
    run_stream_p(0, 1, NBUF, FRAMES, x, t, pb, b);
    double ra = rms_after(a, n, (int)(0.5 * SR)), rb = rms_after(b, n, (int)(0.5 * SR));
    float pk = frame_peak(b, n, 1);
    report(pk <= p.ceiling + 1e-6f && rb > ra * 1.3, 15, "loudness 50%%: peak %.4f (ceiling %.4f), RMS %.4f vs limiter only %.4f (+%.1f dB)",
           pk, p.ceiling, rb, ra, 20 * log10(rb / ra));
    free(x); free(a); free(b); free(t); free(pa); free(pb);
}
static void test16(void) {
    // below the knee nothing changes: a 0.5 sine at 100% with loudness 50% (knee 0.7 x 0.891 = 0.624) is untouched
    int n = 8 * FRAMES;
    float *x = malloc(n * 4), *y = malloc(n * 4), *t = malloc(8 * 4);
    fill_sine(x, n, 1, 0.5f, 0);
    for (int k = 0; k < 8; k++) t[k] = 1.0f;
    MXBoostParams p = mxBoostMakeParams(true, 80, -1.0f);
    p.knee = mxBoostKnee(50);
    MXBoostParams pb[8];
    for (int k = 0; k < 8; k++) pb[k] = p;
    run_stream_p(1, 1, 8, FRAMES, x, t, pb, y);
    float d = 0;
    for (int i = 0; i < n; i++) if (fabsf(y[i] - x[i]) > d) d = fabsf(y[i] - x[i]);
    report(d == 0 && mxBoostKnee(0) == 0, 16, "loudness below the knee: max change %.9f; 0%% is off", d);
    free(x); free(y); free(t);
}

int main(void) {
    test1();
    test2();
    test3();
    test4();
    test5();
    test6();
    test7();
    test8();
    test9();
    test10();
    test11();
    test12();
    test13();
    test14();
    test15();
    test16();
    printf("%s (%d failure%s)\n", failures ? "FAILED" : "ALL PASSED", failures, failures == 1 ? "" : "s");
    return failures ? 1 : 0;
}
