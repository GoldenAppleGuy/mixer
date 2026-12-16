// MixerAudio equalizer (audiomxd, iOS 17+): a 10-band EQ on the final mix of each wrapped media output, before the
// limiter in Boost.h. Pure C below the !MX_BOOST_TEST line too, so tools/eq-test.c can build it on a Mac.
//
// Bands at the ISO octave centres. 31 Hz is a low shelf and 16 kHz a high shelf; the eight between are peaking
// filters (Q 1.41, so neighbouring bands sum smoothly). Gains are +-12 dB. Transposed direct form II, float32, state
// per channel. IIR: no added latency.
//
// A curve change crossfades over one buffer (raised cosine): the old filters and the new ones both run on it (the new
// ones start from the old state) and the output fades from one to the other, so a slider drag doesn't click. A flat curve with
// no preamp leaves the buffer untouched (bit-exact).
#pragma once
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <CoreAudio/CoreAudioTypes.h>

#define MXEQ_BANDS 10
#define MXEQ_MAXCH 8
#define MXEQ_MAXDB 12.0f
static const float mxeqFreqs[MXEQ_BANDS] = {31.25f, 62.5f, 125, 250, 500, 1000, 2000, 4000, 8000, 16000};

typedef struct { float b0, b1, b2, a1, a2; } MXEQBiquad;
// What one output plays with: the bands (already at the output's sample rate) and the preamp as a linear gain.
typedef struct { MXEQBiquad bq[MXEQ_BANDS]; float pre; bool flat; } MXEQCoefs;
typedef struct { float z1, z2; } MXEQZ;
typedef struct { MXEQZ z[MXEQ_MAXCH][MXEQ_BANDS]; } MXEQState;

static inline float mxeqClampDB(float g) { return isfinite(g) ? fminf(fmaxf(g, -MXEQ_MAXDB), MXEQ_MAXDB) : 0.0f; }

// RBJ cookbook filters. Shelves use slope S = 1.
static MXEQBiquad mxeqDesign(int band, float gainDB, double fs) {
    MXEQBiquad q = {1, 0, 0, 0, 0};
    double f0 = mxeqFreqs[band];
    if (!(fs > 1000) || f0 >= fs * 0.45 || fabs(gainDB) < 0.01) return q; // above Nyquist-ish or 0 dB: pass through
    double A = pow(10.0, gainDB / 40.0), w = 2 * M_PI * f0 / fs, cw = cos(w), sw = sin(w);
    double b0, b1, b2, a0, a1, a2;
    if (band == 0 || band == MXEQ_BANDS - 1) {
        double alpha = sw / 2 * sqrt(2.0), sA = 2 * sqrt(A) * alpha;
        if (band == 0) { // low shelf
            b0 = A * ((A + 1) - (A - 1) * cw + sA);
            b1 = 2 * A * ((A - 1) - (A + 1) * cw);
            b2 = A * ((A + 1) - (A - 1) * cw - sA);
            a0 = (A + 1) + (A - 1) * cw + sA;
            a1 = -2 * ((A - 1) + (A + 1) * cw);
            a2 = (A + 1) + (A - 1) * cw - sA;
        } else { // high shelf
            b0 = A * ((A + 1) + (A - 1) * cw + sA);
            b1 = -2 * A * ((A - 1) + (A + 1) * cw);
            b2 = A * ((A + 1) + (A - 1) * cw - sA);
            a0 = (A + 1) - (A - 1) * cw + sA;
            a1 = 2 * ((A - 1) - (A + 1) * cw);
            a2 = (A + 1) - (A - 1) * cw - sA;
        }
    } else { // peaking
        double alpha = sw / (2 * 1.41);
        b0 = 1 + alpha * A;
        b1 = -2 * cw;
        b2 = 1 - alpha * A;
        a0 = 1 + alpha / A;
        a1 = -2 * cw;
        a2 = 1 - alpha / A;
    }
    q.b0 = (float)(b0 / a0); q.b1 = (float)(b1 / a0); q.b2 = (float)(b2 / a0);
    q.a1 = (float)(a1 / a0); q.a2 = (float)(a2 / a0);
    return q;
}

// gains in dB per band, preamp in dB; fs = the output's sample rate
static __attribute__((unused)) void mxeqMakeCoefs(MXEQCoefs *c, const float *gainsDB, float preDB, double fs) {
    bool flat = fabsf(preDB) < 0.01f;
    for (int b = 0; b < MXEQ_BANDS; b++) {
        float g = mxeqClampDB(gainsDB ? gainsDB[b] : 0);
        if (fabsf(g) >= 0.01f) flat = false;
        c->bq[b] = mxeqDesign(b, g, fs);
    }
    c->pre = powf(10.0f, fminf(fmaxf(isfinite(preDB) ? preDB : 0, -24.0f), 12.0f) / 20.0f);
    c->flat = flat;
}

// Response of a curve at frequency f (dB), for tests and the UI
static __attribute__((unused)) double mxeqResponseDB(const MXEQCoefs *c, double f, double fs) {
    double w = 2 * M_PI * f / fs, mag = 20 * log10(c->pre);
    for (int b = 0; b < MXEQ_BANDS; b++) {
        const MXEQBiquad *q = &c->bq[b];
        double cr = cos(w), ci = -sin(w), c2r = cos(2 * w), c2i = -sin(2 * w); // z^-1, z^-2
        double nr = q->b0 + q->b1 * cr + q->b2 * c2r, ni = q->b1 * ci + q->b2 * c2i;
        double dr = 1 + q->a1 * cr + q->a2 * c2r, di = q->a1 * ci + q->a2 * c2i;
        mag += 10 * log10((nr * nr + ni * ni) / (dr * dr + di * di));
    }
    return mag;
}

static inline float mxeqTick(const MXEQCoefs *c, MXEQZ *z, float x) {
    for (int b = 0; b < MXEQ_BANDS; b++) {
        const MXEQBiquad *q = &c->bq[b];
        float y = q->b0 * x + z[b].z1;
        z[b].z1 = q->b1 * x - q->a1 * y + z[b].z2;
        z[b].z2 = q->b2 * x - q->a2 * y;
        x = y;
    }
    return x * c->pre;
}

static __attribute__((unused)) uint32_t mxeqChannels(const AudioBufferList *abl) {
    uint32_t n = 0;
    for (uint32_t b = 0; b < abl->mNumberBuffers; b++) n += abl->mBuffers[b].mNumberChannels;
    return n;
}

// Flush tiny state values (denormals) so a long silence doesn't make the filters slow.
static inline void mxeqFlush(MXEQState *st, uint32_t chans) {
    for (uint32_t ch = 0; ch < chans; ch++)
        for (int b = 0; b < MXEQ_BANDS; b++) {
            if (fabsf(st->z[ch][b].z1) < 1e-20f) st->z[ch][b].z1 = 0;
            if (fabsf(st->z[ch][b].z2) < 1e-20f) st->z[ch][b].z2 = 0;
        }
}

// Runs the EQ in place. from = the curve the last buffer used, to = this one's (the same pointer when unchanged).
// A change crossfades across this buffer. Caller checks the layout (mxBoostLayout) and samples (mxBoostSamplesOK).
// Returns false (untouched) when there are more channels than the state holds.
static __attribute__((unused)) bool mxeqRun(MXEQState *st, AudioBufferList *abl, uint32_t frames, const MXEQCoefs *from, const MXEQCoefs *to) {
    uint32_t chans = mxeqChannels(abl);
    if (chans == 0 || chans > MXEQ_MAXCH || !to) return false;
    bool fade = from && from != to; // the caller passes the same pointer while the curve is unchanged
    if (!fade && to->flat) { // nothing to do; the state starts clean next time
        memset(st, 0, sizeof *st);
        return true;
    }
    uint32_t chBase = 0;
    for (uint32_t b = 0; b < abl->mNumberBuffers; b++) {
        uint32_t ch = abl->mBuffers[b].mNumberChannels;
        float *x = (float *)abl->mBuffers[b].mData;
        for (uint32_t c = 0; c < ch; c++) {
            MXEQZ *zNew = st->z[chBase + c];
            if (!fade) {
                for (uint32_t i = 0; i < frames; i++) x[i * ch + c] = mxeqTick(to, zNew, x[i * ch + c]);
                continue;
            }
            MXEQZ zOld[MXEQ_BANDS];
            memcpy(zOld, zNew, sizeof zOld); // the new filters start from where the old ones are,
            for (int k = 0; k < MXEQ_BANDS; k++) { // except a band that is now flat: it holds nothing
                const MXEQBiquad *q = &to->bq[k];
                if (q->b0 == 1 && q->b1 == 0 && q->b2 == 0 && q->a1 == 0 && q->a2 == 0) zNew[k].z1 = zNew[k].z2 = 0;
            }
            for (uint32_t i = 0; i < frames; i++) {
                float in = x[i * ch + c];
                float t = 0.5f - 0.5f * cosf((float)M_PI * (float)(i + 1) / (float)frames); // smooth start and end
                float a = from->flat ? in : mxeqTick(from, zOld, in);
                float bb = mxeqTick(to, zNew, in);
                x[i * ch + c] = a + (bb - a) * t;
            }
        }
        chBase += ch;
    }
    mxeqFlush(st, chans);
    return true;
}
