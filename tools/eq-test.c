// Mac tests for the MixerAudio equalizer DSP core (audio/EQ.h).
// Build: clang -O2 -I.. tools/eq-test.c -o /tmp/eq-test && /tmp/eq-test
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../audio/EQ.h"

static int failures;
static void report(int ok, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
static void report(int ok, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    printf("%s: ", ok ? "PASS" : "FAIL");
    vprintf(fmt, ap);
    printf("\n");
    va_end(ap);
    if (!ok) failures++;
}

static AudioBufferList *abl_new(int ch, int frames) {
    AudioBufferList *a = calloc(1, sizeof(AudioBufferList));
    a->mNumberBuffers = 1;
    a->mBuffers[0].mNumberChannels = ch;
    a->mBuffers[0].mDataByteSize = frames * ch * 4;
    a->mBuffers[0].mData = calloc(frames * ch, 4);
    return a;
}

// RMS gain (dB) of a sine at f through curve c, measured after the filters settle
static double measure(const MXEQCoefs *c, double f, double fs) {
    const int frames = 512, total = (int)(fs * 1.5);
    AudioBufferList *a = abl_new(2, frames);
    MXEQState st;
    memset(&st, 0, sizeof st);
    double in2 = 0, out2 = 0;
    for (int n0 = 0; n0 < total; n0 += frames) {
        float *x = a->mBuffers[0].mData;
        for (int i = 0; i < frames; i++) x[2 * i] = x[2 * i + 1] = (float)(0.25 * sin(2 * M_PI * f * (n0 + i) / fs));
        float inb[1024];
        memcpy(inb, x, sizeof(float) * 2 * frames);
        mxeqRun(&st, a, frames, c, c);
        if (n0 > total / 2)
            for (int i = 0; i < frames; i++) { in2 += inb[2 * i] * inb[2 * i]; out2 += (double)x[2 * i] * x[2 * i]; }
    }
    free(a->mBuffers[0].mData); free(a);
    return 10 * log10(out2 / in2);
}

int main(void) {
    const double rates[3] = {44100, 48000, 96000};
    float flat[MXEQ_BANDS] = {0};

    // 1. flat curve, no preamp: bit-exact
    {
        MXEQCoefs c; mxeqMakeCoefs(&c, flat, 0, 48000);
        AudioBufferList *a = abl_new(2, 512);
        float *x = a->mBuffers[0].mData, ref[1024];
        for (int i = 0; i < 1024; i++) x[i] = ref[i] = (float)((rand() / (double)RAND_MAX) * 2 - 1);
        MXEQState st; memset(&st, 0, sizeof st);
        mxeqRun(&st, a, 512, &c, &c);
        report(c.flat && memcmp(x, ref, sizeof ref) == 0, "flat curve is bit-exact passthrough");
    }

    // 2. response: measured sines match the design curve within 0.1 dB, and a peaking band hits its gain at its centre
    float curves[3][MXEQ_BANDS] = {
        {6, 4, 2, 0, -2, -3, 0, 2, 4, 6},
        {12, 0, 0, 0, 0, 0, 0, 0, 0, 0},
        {-12, 12, -12, 12, -12, 12, -12, 12, -12, 12},
    };
    for (int r = 0; r < 3; r++) {
        double fs = rates[r], worst = 0;
        for (int k = 0; k < 3; k++) {
            MXEQCoefs c; mxeqMakeCoefs(&c, curves[k], -3, fs);
            for (double f = 40; f < fs * 0.4; f *= 1.37) {
                double d = fabs(measure(&c, f, fs) - mxeqResponseDB(&c, f, fs));
                if (d > worst) worst = d;
            }
        }
        report(worst < 0.1, "%.0f Hz: measured response within %.3f dB of the design (limit 0.1)", fs, worst);
        for (int b = 1; b < MXEQ_BANDS - 1; b++) {
            if (mxeqFreqs[b] > fs * 0.45) continue;
            float one[MXEQ_BANDS] = {0}; one[b] = 9;
            MXEQCoefs c; mxeqMakeCoefs(&c, one, 0, fs);
            double g = mxeqResponseDB(&c, mxeqFreqs[b], fs);
            if (fabs(g - 9) > 0.05) report(0, "%.0f Hz: band %d centre gain %.2f dB, want 9", fs, b, g);
        }
    }
    report(failures == 0, "peaking bands reach their gain at their centre frequency");

    // 3. stability: every band at +12 then -12 dB, 10 s of noise, output stays finite and bounded
    for (int sign = -1; sign <= 1; sign += 2) {
        float g[MXEQ_BANDS];
        for (int b = 0; b < MXEQ_BANDS; b++) g[b] = 12.0f * sign;
        MXEQCoefs c; mxeqMakeCoefs(&c, g, 0, 48000);
        AudioBufferList *a = abl_new(2, 512);
        MXEQState st; memset(&st, 0, sizeof st);
        float peak = 0; bool finite = true;
        for (int n = 0; n < 48000 * 10; n += 512) {
            float *x = a->mBuffers[0].mData;
            for (int i = 0; i < 1024; i++) x[i] = (float)((rand() / (double)RAND_MAX) * 2 - 1) * 0.1f;
            mxeqRun(&st, a, 512, &c, &c);
            for (int i = 0; i < 1024; i++) { if (!isfinite(x[i])) finite = false; if (fabsf(x[i]) > peak) peak = fabsf(x[i]); }
        }
        report(finite && peak < 20, "all bands %+d dB: stable over 10 s (peak %.2f)", 12 * sign, peak);
    }

    // 4. a curve change mid-stream doesn't click. A click is a sharp corner in the waveform: compare the largest
    //    second difference |x[i+1] - 2x[i] + x[i-1]| while the curve flips with each curve's own steady value
    //    (a slow settle of the new filters is a smooth swell, not a corner).
    {
        float g2[MXEQ_BANDS] = {12, 12, 12, 12, 0, 0, 0, 0, 0, 0};
        MXEQCoefs c1, c2; mxeqMakeCoefs(&c1, flat, 0, 48000); mxeqMakeCoefs(&c2, g2, -6, 48000);
        float worst[2] = {0, 0}; // [0] steady (both curves alone), [1] flipping
        for (int mode = 0; mode < 3; mode++) {
            AudioBufferList *a = abl_new(1, 256);
            MXEQState st; memset(&st, 0, sizeof st);
            float x1 = 0, x2 = 0;
            const MXEQCoefs *cur = mode == 1 ? &c2 : &c1;
            for (int n0 = 0, k = 0; n0 < 96000; n0 += 256, k++) {
                float *x = a->mBuffers[0].mData;
                for (int i = 0; i < 256; i++) x[i] = (float)(0.3 * sin(2 * M_PI * 200 * (n0 + i) / 48000.0));
                const MXEQCoefs *next = mode == 2 ? ((k / 10) % 2 ? &c2 : &c1) : cur;
                mxeqRun(&st, a, 256, cur, next);
                cur = next;
                for (int i = 0; i < 256; i++) {
                    float d2 = fabsf(x[i] - 2 * x1 + x2);
                    x2 = x1; x1 = x[i];
                    if (n0 + i < 9600) continue; // past the start
                    float *w = &worst[mode == 2];
                    if (d2 > *w) *w = d2;
                }
            }
            free(a->mBuffers[0].mData); free(a);
        }
        report(worst[1] < worst[0] * 2, "curve changes crossfade: sharpest corner %.5f while flipping vs %.5f steady", worst[1], worst[0]);
    }

    // 5. more channels than the state holds: untouched, reported
    {
        float g[MXEQ_BANDS] = {6};
        MXEQCoefs c; mxeqMakeCoefs(&c, g, 0, 48000);
        AudioBufferList *a = abl_new(MXEQ_MAXCH + 1, 64);
        float *x = a->mBuffers[0].mData;
        for (int i = 0; i < 64 * (MXEQ_MAXCH + 1); i++) x[i] = 0.5f;
        MXEQState st; memset(&st, 0, sizeof st);
        bool ok = mxeqRun(&st, a, 64, &c, &c);
        bool same = true;
        for (int i = 0; i < 64 * (MXEQ_MAXCH + 1); i++) if (x[i] != 0.5f) same = false;
        report(!ok && same, "%d channels: refused and untouched", MXEQ_MAXCH + 1);
    }

    // 6. preamp alone: exact gain
    {
        MXEQCoefs c; mxeqMakeCoefs(&c, flat, -6, 48000);
        double g = measure(&c, 1000, 48000);
        report(fabs(g + 6) < 0.01, "preamp -6 dB measures %.3f dB", g);
    }

    printf("%s\n", failures ? "SOME TESTS FAILED" : "ALL PASSED");
    return failures != 0;
}
