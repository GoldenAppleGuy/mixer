// MixerAudio output boost (audiomxd on iOS 17+, mediaserverd on iOS 14 and 15). Per-app duck above 1.0 and master boost both reach the final mix as
// float32 and can go over full scale, so every boosted output goes through a peak limiter with a -1 dBFS ceiling.
// The DSP core below is pure C and builds on macOS (define MX_BOOST_TEST for the Mac test in tools/boost-test.c).
// The iOS part (guarded by !MX_BOOST_TEST) must be included after blog(), MIXDIR and MXFind.h / substrate.h.
#pragma once
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <CoreAudio/CoreAudioTypes.h>
#include "EQ.h"

typedef struct { float env; int hold; float g; int primed; } MXBoostState;
#define MXB_HOLD 240            // default hold: 5 ms at 48 kHz

// ceiling: linear limiter ceiling (-1 dBFS by default: headroom for AAC to AirPods); rel: envelope release per frame
// hold: frames the envelope stays at a peak before releasing
// knee: the Loudness stage, a soft clipper before the limiter. Samples below knee x ceiling pass unchanged, above it
// they bend smoothly toward the ceiling (tanh), so loud passages keep their level instead of the limiter turning the
// whole mix down. 0 (or >= 1) = off.
typedef struct { float ceiling, rel; bool limit; int hold; float knee; } MXBoostParams;
static const MXBoostParams mxBoostDefaultParams __attribute__((unused)) = {0.891f, 0.99973962f, true, MXB_HOLD}; // 80 ms release

// dB below full scale -> linear ceiling; release time in ms at 48 kHz -> per-frame envelope coefficient
static __attribute__((unused)) MXBoostParams mxBoostMakeParams(bool limit, float releaseMs, float ceilingDB) {
    MXBoostParams p = {powf(10.0f, ceilingDB / 20.0f), expf(-1.0f / (releaseMs / 1000.0f * 48000.0f)), limit, MXB_HOLD};
    return p;
}

typedef struct { float minLim; uint32_t limited; } MXBoostStats;

// Loudness amount (0-100 %) -> knee as a fraction of the ceiling: 0 % off, 50 % 0.7, 100 % 0.4
static __attribute__((unused)) float mxBoostKnee(float percent) {
    if (!(percent > 0)) return 0;
    return 1.0f - 0.006f * fminf(percent, 100.0f);
}

static inline float mxbSoft(float x, float c, float k) {
    float t = k * c, a = fabsf(x);
    if (a <= t) return x;
    float y = t + (c - t) * tanhf((a - t) / (c - t));
    return copysignf(y, x);
}

// Every buffer b has ch_b = mNumberChannels (>= 1) and frames_b = mDataByteSize / (4 * ch_b); all frames must match.
static __attribute__((unused)) bool mxBoostLayout(const AudioBufferList *abl, uint32_t *frames) {
    if (!abl || abl->mNumberBuffers == 0) return false;
    uint32_t n = 0;
    for (uint32_t b = 0; b < abl->mNumberBuffers; b++) {
        const AudioBuffer *buf = &abl->mBuffers[b];
        if (buf->mNumberChannels < 1 || !buf->mData) return false;
        uint32_t bytes = 4 * buf->mNumberChannels;
        if (buf->mDataByteSize % bytes) return false;
        uint32_t f = buf->mDataByteSize / bytes;
        if (b == 0) n = f;
        else if (f != n) return false;
    }
    *frames = n;
    return true;
}

static __attribute__((unused)) bool mxBoostSamplesOK(const AudioBufferList *abl) {
    for (uint32_t b = 0; b < abl->mNumberBuffers; b++) {
        const float *x = (const float *)abl->mBuffers[b].mData;
        uint32_t count = abl->mBuffers[b].mDataByteSize / sizeof(float);
        for (uint32_t i = 0; i < count; i++) {
            float v = fabsf(x[i]);
            if (!(v <= 64.0f)) return false; // also catches NaN
        }
    }
    return true;
}

static __attribute__((unused)) bool mxBoostRun(MXBoostState *st, AudioBufferList *abl, float target, const MXBoostParams *p, MXBoostStats *stats) {
    uint32_t frames;
    if (!st || !p || !mxBoostLayout(abl, &frames) || !isfinite(target) || !mxBoostSamplesOK(abl)) return false;
    if (!st->primed) {
        st->g = 1.0f;
        st->env = 0;
        st->hold = 0;
        st->primed = 1;
    }
    if (!p->limit) {
        st->env = 0;
        st->hold = 0;
    }
    bool soft = p->limit && p->knee > 0 && p->knee < 1;
    for (uint32_t i = 0; i < frames; i++) {
        float g = st->g + (target - st->g) * (float)(i + 1) / (float)frames;
        float lim = 1.0f;
        if (soft) { // the Loudness stage: gain and soft clip in place, then the limiter sees what it bent
            for (uint32_t b = 0; b < abl->mNumberBuffers; b++) {
                uint32_t ch = abl->mBuffers[b].mNumberChannels;
                float *x = (float *)abl->mBuffers[b].mData;
                for (uint32_t c = 0; c < ch; c++) x[i * ch + c] = mxbSoft(x[i * ch + c] * g, p->ceiling, p->knee);
            }
            g = 1.0f;
        }
        if (p->limit) {
            float m = 0;
            for (uint32_t b = 0; b < abl->mNumberBuffers; b++) {
                uint32_t ch = abl->mBuffers[b].mNumberChannels;
                const float *x = (const float *)abl->mBuffers[b].mData;
                for (uint32_t c = 0; c < ch; c++) {
                    float a = fabsf(x[i * ch + c]) * g;
                    if (a > m) m = a;
                }
            }
            if (m > st->env) {
                st->env = m;
                st->hold = p->hold;
            } else if (st->hold > 0) {
                st->hold--;
            } else {
                st->env = fmaxf(st->env * p->rel, m);
            }
            lim = st->env > p->ceiling ? p->ceiling / st->env : 1.0f;
        }
        if (stats) {
            if (lim < stats->minLim) stats->minLim = lim;
            if (lim < 1.0f) stats->limited++;
        }
        for (uint32_t b = 0; b < abl->mNumberBuffers; b++) {
            uint32_t ch = abl->mBuffers[b].mNumberChannels;
            float *x = (float *)abl->mBuffers[b].mData;
            for (uint32_t c = 0; c < ch; c++) x[i * ch + c] = x[i * ch + c] * g * lim;
        }
    }
    st->g = target;
    return true;
}

// Processes abl in place with gain ramping from st->g to target across the buffer, then the peak limiter (if p->limit).
// Returns false (buffer untouched) if the layout is inconsistent or any sample is non-finite or |x| > 64.
static __attribute__((unused)) bool mxBoostProcess(MXBoostState *st, AudioBufferList *abl, float target, const MXBoostParams *p) {
    return mxBoostRun(st, abl, target, p, NULL);
}

#ifndef MX_BOOST_TEST
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <dispatch/dispatch.h>
#include <notify.h>

// AudioObjectID / AudioDeviceIOProc are not declared by the iOS 26.2 SDK's CoreAudio headers; same ABI as CoreAudio's.
typedef uint32_t MXBAudioObjectID;
typedef void *MXBIOProcID;
typedef OSStatus (*MXBIOProc)(MXBAudioObjectID, const AudioTimeStamp *, const AudioBufferList *, const AudioTimeStamp *,
                              AudioBufferList *, const AudioTimeStamp *, void *);
typedef OSStatus (*MXBCreateFn)(MXBAudioObjectID, MXBIOProc, void *, MXBIOProcID *);

typedef struct MXBRecord {
    MXBIOProc origProc;
    void *origClientData;
    uint32_t deviceID;
    MXBoostState state;
    _Atomic uint32_t calls, failed, limited;
    _Atomic uint32_t peakIn, peakOut, minLim; // float bits (non-negative floats order like their bits)
    bool speaker;  // VirtualAudioDevice_SpeakerAlert: per-app speaker output, with its own volume
    float spkCur;  // IO thread only
    // equalizer (EQ.h), IO thread only: the curve in use is eqc[eqCur]; a new one goes in the other slot
    double rate;   // the output's sample rate, for the filter design
    MXEQState eq;
    MXEQCoefs eqc[2];
    int eqCur;
    uint32_t eqSeq, eqClass;
    bool eqLive, eqBoosts; // a curve other than flat is in use; it adds gain (the limiter must run)
} MXBRecord;

static _Atomic uint32_t mxbActive;
static _Atomic uint32_t mxbSpkGain = 0x3f800000; // the speaker output's own volume (float bits, 1.0)
static _Atomic uint64_t mxbSpkFrames;             // frames the speaker output has played (is it in use?)
static _Atomic uint64_t mxbSpkLastIO;             // host time the speaker output last ran (Outputs.h: route changes)
static __attribute__((unused)) void mxBoostSetSpeakerGain(float g) {
    if (!(g >= 0)) g = 0;
    if (g > 2) g = 2; // above 1: Speaker Boost (the limiter runs on that output then)
    uint32_t b;
    memcpy(&b, &g, 4);
    atomic_store(&mxbSpkGain, b);
}
static __attribute__((unused)) uint64_t mxBoostSpeakerFrames(void) { return atomic_load(&mxbSpkFrames); }
// The iPhone Speaker output's device, once wrapped (0 = not yet), and who wants to hear about it (Outputs.h: it
// watches the device start and stop instead of polling the frame count).
static _Atomic uint32_t mxbSpkDev;
static void (*mxbOnSpeakerDevice)(uint32_t dev);
// the speaker output's volume, ramped across the buffer (no clicks)
static void mxbSpeakerGain(MXBRecord *rec, AudioBufferList *out) {
    uint32_t frames;
    if (!mxBoostLayout(out, &frames) || !frames) return;
    atomic_fetch_add_explicit(&mxbSpkFrames, frames, memory_order_relaxed);
    atomic_store_explicit(&mxbSpkLastIO, mach_absolute_time(), memory_order_relaxed);
    uint32_t bits = atomic_load_explicit(&mxbSpkGain, memory_order_relaxed);
    float t;
    memcpy(&t, &bits, 4);
    float from = rec->spkCur;
    if (t == 1.0f && from == 1.0f) return; // the usual case: no sample is touched or even read
    if (!mxBoostSamplesOK(out)) return;
    for (uint32_t b = 0; b < out->mNumberBuffers; b++) {
        uint32_t ch = out->mBuffers[b].mNumberChannels;
        float *x = (float *)out->mBuffers[b].mData;
        for (uint32_t i = 0; i < frames; i++) {
            float g = from + (t - from) * (float)(i + 1) / (float)frames;
            for (uint32_t c = 0; c < ch; c++) x[i * ch + c] *= g;
        }
    }
    rec->spkCur = t;
}
// ---- equalizer parameters: written by mxEQSetParams (not real-time), read by the IO threads through a seqlock.
// Three curves, by output: 0 = iPhone Speaker, 1 = Bluetooth, 2 = wired and other outputs. The speaker output
// (per-app speaker) always uses 0; the media outputs use the class of the phone's current output.
typedef struct { float gain[3][MXEQ_BANDS]; float pre[3]; } MXEQParams;
static MXEQParams mxeqParams;
static _Atomic uint32_t mxeqSeq;   // odd while mxeqParams is being written
static _Atomic uint32_t mxeqOn;    // the EQ is on
static _Atomic uint32_t mxeqRoute; // class of the phone's current output
// Runs the EQ on one output's buffer (layout already checked). Returns true when the curve in use adds gain, so the
// limiter must run. A curve change (or turning the EQ off) crossfades; once flat and off, nothing is touched.
static bool mxbEQ(MXBRecord *rec, AudioBufferList *out, uint32_t frames) {
    bool on = atomic_load_explicit(&mxeqOn, memory_order_relaxed) != 0;
    if (!on && !rec->eqLive) return false;
    int next = rec->eqCur;
    uint32_t cls = rec->speaker ? 0 : atomic_load_explicit(&mxeqRoute, memory_order_relaxed);
    if (cls > 2) cls = 2;
    if (on) {
        uint32_t seq = atomic_load_explicit(&mxeqSeq, memory_order_acquire);
        if (!(seq & 1) && (seq != rec->eqSeq || cls != rec->eqClass || !rec->eqLive)) {
            float g[MXEQ_BANDS], pre = mxeqParams.pre[cls];
            memcpy(g, mxeqParams.gain[cls], sizeof g);
            atomic_thread_fence(memory_order_acquire);
            if (atomic_load_explicit(&mxeqSeq, memory_order_relaxed) == seq) { // not torn by a writer
                next = 1 - rec->eqCur;
                mxeqMakeCoefs(&rec->eqc[next], g, pre, rec->rate);
                bool boosts = pre > 0.01f;
                for (int b = 0; b < MXEQ_BANDS; b++) if (g[b] > 0.01f) boosts = true;
                rec->eqBoosts = boosts;
                rec->eqSeq = seq;
                rec->eqClass = cls;
            }
        }
    } else if (!rec->eqc[rec->eqCur].flat) { // turned off: fade to flat once
        next = 1 - rec->eqCur;
        mxeqMakeCoefs(&rec->eqc[next], NULL, 0, rec->rate);
        rec->eqBoosts = false;
    }
    bool ran = mxBoostSamplesOK(out) && mxeqRun(&rec->eq, out, frames, &rec->eqc[rec->eqCur], &rec->eqc[next]);
    rec->eqCur = next;
    rec->eqLive = on || !rec->eqc[next].flat; // off: live until the fade to flat has run
    return ran && on && rec->eqBoosts;
}
static _Atomic uint32_t mxbDebug;
static _Atomic uint32_t mxbHold;                        // frames
static _Atomic uint32_t mxbCeiling, mxbRel, mxbLimitOn; // limiter params as the RT side reads them (float bits; bool)
static _Atomic uint32_t mxbRelMs, mxbCeilDB;            // the same settings in their own units, for the debug line
static _Atomic uint32_t mxbKnee;                        // Loudness knee (float bits; 0 = off)
static void *mxbOrigCreate;
static bool mxbInstalled;
// set once a media output has actually been wrapped: on a system that names or opens its outputs differently the
// hook goes in but nothing gets limited, and then nothing may go above 100% either
static _Atomic bool mxbAttached;
static __attribute__((unused)) bool mxBoostReady(void) { return atomic_load(&mxbAttached); }
static bool mxbSpeakerOnly; // set before the hook goes in: only VirtualAudioDevice_SpeakerAlert is wrapped
static uintptr_t mxbTextLo, mxbTextHi;
static NSMutableArray *mxbRecs;
static NSObject *mxbLock;
static dispatch_queue_t mxbQueue;
static dispatch_source_t mxbTimer;
static bool mxbTimerOn;

static __attribute__((unused)) float mxbLoadF(_Atomic uint32_t *a) {
    uint32_t b = atomic_load_explicit(a, memory_order_relaxed);
    float f;
    memcpy(&f, &b, 4);
    return f;
}

static __attribute__((unused)) void mxbStoreF(_Atomic uint32_t *a, float f) {
    uint32_t b;
    memcpy(&b, &f, 4);
    atomic_store_explicit(a, b, memory_order_relaxed);
}

static __attribute__((unused)) void mxbMaxF(_Atomic uint32_t *a, float f) {
    uint32_t nb, cur = atomic_load_explicit(a, memory_order_relaxed);
    memcpy(&nb, &f, 4);
    while (nb > cur && !atomic_compare_exchange_weak_explicit(a, &cur, nb, memory_order_relaxed, memory_order_relaxed)) {}
}

static __attribute__((unused)) void mxbMinF(_Atomic uint32_t *a, float f) {
    uint32_t nb, cur = atomic_load_explicit(a, memory_order_relaxed);
    memcpy(&nb, &f, 4);
    while (nb < cur && !atomic_compare_exchange_weak_explicit(a, &cur, nb, memory_order_relaxed, memory_order_relaxed)) {}
}

static __attribute__((unused)) float mxbPeak(const AudioBufferList *abl) {
    float p = 0;
    for (uint32_t b = 0; b < abl->mNumberBuffers; b++) {
        const float *x = (const float *)abl->mBuffers[b].mData;
        uint32_t count = abl->mBuffers[b].mDataByteSize / sizeof(float);
        for (uint32_t i = 0; i < count; i++) {
            float v = fabsf(x[i]);
            if (v > p) p = v;
        }
    }
    return p;
}

// Real-time side: no locks, no ObjC, no allocation, no logging. Only relaxed atomics.
static OSStatus mxbIOProc(MXBAudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *in, const AudioTimeStamp *inTime,
                          AudioBufferList *out, const AudioTimeStamp *outTime, void *client) {
    MXBRecord *rec = client;
    OSStatus r = rec->origProc(dev, now, in, inTime, out, outTime, rec->origClientData);
    if (rec->speaker && out) mxbSpeakerGain(rec, out); // before the limiter: it sees the real level
    // the equalizer, before the limiter: a curve that adds gain makes the limiter run even when nothing is boosted
    uint32_t eqFrames;
    bool dbg0 = atomic_load_explicit(&mxbDebug, memory_order_relaxed);
    if (dbg0 && out && mxBoostSamplesOK(out)) mxbMaxF(&rec->peakIn, mxbPeak(out)); // the level before the EQ
    bool eqBoost = out && mxBoostLayout(out, &eqFrames) && eqFrames && mxbEQ(rec, out, eqFrames);
    // the speaker output above 100% (Speaker Boost) is limited even when no app is boosted
    bool spkBoost = rec->speaker && mxbLoadF(&mxbSpkGain) > 1.0f;
    bool boostOn = atomic_load_explicit(&mxbActive, memory_order_relaxed) != 0;
    if (!spkBoost && !boostOn && !eqBoost) {
        rec->state.primed = 0;
        if (out && dbg0 && mxBoostSamplesOK(out)) {
            mxbMaxF(&rec->peakOut, mxbPeak(out));
            atomic_fetch_add_explicit(&rec->calls, 1, memory_order_relaxed);
        }
        return r;
    }
    if (!out) return r;
    bool dbg = dbg0;
    MXBoostStats st = {1.0f, 0};
    MXBoostParams prm = {mxbLoadF(&mxbCeiling), mxbLoadF(&mxbRel), atomic_load_explicit(&mxbLimitOn, memory_order_relaxed) != 0,
                         (int)atomic_load_explicit(&mxbHold, memory_order_relaxed), mxbLoadF(&mxbKnee)};
    if (eqBoost) prm.limit = true;                  // the EQ adds gain: the limiter always runs
    if (!boostOn && !spkBoost) prm.knee = 0;        // the Loudness stage is part of boost, not of the EQ
    bool ok = mxBoostRun(&rec->state, out, 1.0f, &prm, dbg ? &st : NULL); // the mix is already at each session's level: limit only
    if (dbg) {
        atomic_fetch_add_explicit(&rec->calls, 1, memory_order_relaxed);
        if (!ok) atomic_fetch_add_explicit(&rec->failed, 1, memory_order_relaxed);
        else {
            mxbMaxF(&rec->peakOut, mxbPeak(out));
            mxbMinF(&rec->minLim, st.minLim);
            if (st.limited) atomic_fetch_add_explicit(&rec->limited, st.limited, memory_order_relaxed);
        }
    }
    return r;
}

// Caller check: AudioDeviceCreateIOProcID is only wrapped when AudioToolbox itself calls it (AQMEIO_HAL::SelectDevice).
static __attribute__((unused)) uintptr_t mxbStrip(void *p) {
#if __has_feature(ptrauth_calls)
    return (uintptr_t)ptrauth_strip(p, ptrauth_key_return_address);
#else
    return (uintptr_t)p;
#endif
}

static bool mxbFindAudioToolboxText(void) {
    static const char suffix[] = "/AudioToolbox.framework/AudioToolbox";
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *n = _dyld_get_image_name(i);
        size_t len = n ? strlen(n) : 0, sl = sizeof suffix - 1;
        if (!n || len < sl || strcmp(n + len - sl, suffix) != 0) continue;
        const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(i);
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        const struct load_command *lc = (const struct load_command *)(mh + 1);
        for (uint32_t c = 0; c < mh->ncmds; c++) {
            if (lc->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
                if (strcmp(seg->segname, "__TEXT") == 0) {
                    mxbTextLo = (uintptr_t)(seg->vmaddr + slide);
                    mxbTextHi = mxbTextLo + seg->vmsize;
                    return true;
                }
            }
            lc = (const struct load_command *)((const char *)lc + lc->cmdsize);
        }
    }
    return false;
}

// AudioObjectGetPropertyData and its address struct, declared here (the SDK's CoreAudio headers don't have them)
typedef struct { uint32_t mSelector, mScope, mElement; } MXBPropAddress;
typedef OSStatus (*MXBGetPropFn)(MXBAudioObjectID, const MXBPropAddress *, uint32_t, const void *, uint32_t *, void *);

// A device's string property (UID 'uid ' or name 'lnam'), nil if it can't be read
static NSString *mxbDeviceString(MXBAudioObjectID dev, uint32_t selector) {
    static MXBGetPropFn get;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ get = (MXBGetPropFn)dlsym(RTLD_DEFAULT, "AudioObjectGetPropertyData"); });
    if (!get) return nil;
    MXBPropAddress a = {selector, 'glob', 0};
    CFStringRef s = NULL;
    uint32_t size = sizeof s;
    if (get(dev, &a, 0, NULL, &size, &s) != 0 || !s) return nil;
    return (__bridge_transfer NSString *)s;
}

// Only the media outputs are wrapped. Everything else (system, speech, haptics, call outputs) is left alone.
static bool mxbIsMedia(NSString *uid) {
    static NSSet *media;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // SpeakerAlert: an app Mixer sends to the iPhone speaker while the phone's output is elsewhere plays there
        media = [NSSet setWithObjects:@"VirtualAudioDevice_Default", @"VirtualAudioDevice_Music", @"VirtualAudioDevice_SpeakerAlert", nil];
    });
    return uid && [media containsObject:uid];
}

// The output's stream format, for the log and the check below: the limiter reads float32 samples.
// 1 = float32, 0 = something else, -1 = can't tell.
static int mxbFloatOutput(MXBAudioObjectID dev, AudioStreamBasicDescription *f) {
    MXBGetPropFn get = (MXBGetPropFn)dlsym(RTLD_DEFAULT, "AudioObjectGetPropertyData");
    MXBPropAddress a = {'sfmt', 'outp', 0};
    uint32_t size = sizeof *f;
    if (!get || get(dev, &a, 0, NULL, &size, f) != 0) return -1;
    return f->mFormatID == 'lpcm' && (f->mFormatFlags & 1 /* float */) && f->mBitsPerChannel == 32;
}

// Calls onExit (on q) when the process exits: the session lists drop a quit app's sessions on this instead of a
// timer looking for them. Each pid is watched once while it lives.
static __attribute__((unused)) void mxWatchExit(int pid, dispatch_queue_t q, void (^onExit)(void)) {
    static NSMutableDictionary *watching;
    static int failures;
    if (pid <= 0 || !q || !onExit) return;
    @synchronized ([NSProcessInfo processInfo]) {
        if (!watching) watching = [NSMutableDictionary dictionary];
        if (watching[@(pid)]) return;
        dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid, DISPATCH_PROC_EXIT, q);
        if (!src) {
            if (failures++ < 3) blog(@"exit watch for pid %d not available", pid);
            return;
        }
        watching[@(pid)] = src;
        dispatch_source_set_event_handler(src, ^{
            @synchronized ([NSProcessInfo processInfo]) { [watching removeObjectForKey:@(pid)]; }
            dispatch_source_cancel(src);
            @autoreleasepool { onExit(); }
        });
        dispatch_resume(src);
    }
}

static dispatch_queue_t mxbQ(void);
static OSStatus mxbCreateIOProcID(MXBAudioObjectID dev, MXBIOProc proc, void *client, MXBIOProcID *outID) {
    uintptr_t caller = mxbStrip(__builtin_return_address(0));
    bool fromToolbox = !mxbSpeakerOnly && caller >= mxbTextLo && caller < mxbTextHi;
    // the iPhone Speaker output may come through another hook first (MultiProbe's per-app speaker volume): wrap it
    // from any caller, after that hook, so the limiter sees the level the speaker actually gets
    NSString *uid = proc ? mxbDeviceString(dev, 'uid ') : nil;
    if (!proc || !(fromToolbox || [uid isEqualToString:@"VirtualAudioDevice_SpeakerAlert"]))
        return ((MXBCreateFn)mxbOrigCreate)(dev, proc, client, outID);
    NSString *name = mxbDeviceString(dev, 'lnam');
    AudioStreamBasicDescription f = {0};
    int isFloat = mxbFloatOutput(dev, &f);
    MXBRecord *rec = mxbIsMedia(uid) && isFloat != 0 ? calloc(1, sizeof *rec) : NULL;
    NSString *format = isFloat < 0 ? @"unknown" : [NSString stringWithFormat:@"%.0f Hz %u ch %u bit flags 0x%x", f.mSampleRate, (unsigned)f.mChannelsPerFrame, (unsigned)f.mBitsPerChannel, (unsigned)f.mFormatFlags];
    if (!rec) {
        blog(@"BOOST skip dev=%u uid=%@ name=%@ format=%@", dev, uid ?: @"?", name ?: @"?", format);
        return ((MXBCreateFn)mxbOrigCreate)(dev, proc, client, outID);
    }
    rec->origProc = proc;
    rec->origClientData = client;
    rec->deviceID = dev;
    rec->speaker = [uid isEqualToString:@"VirtualAudioDevice_SpeakerAlert"];
    rec->spkCur = 1.0f;
    rec->rate = f.mSampleRate > 1000 ? f.mSampleRate : 48000;
    mxeqMakeCoefs(&rec->eqc[0], NULL, 0, rec->rate); // flat until the EQ says otherwise
    mxbStoreF(&rec->minLim, 1.0f);
    @synchronized (mxbLock) { [mxbRecs addObject:[NSValue valueWithPointer:rec]]; }
    blog(@"BOOST wrap dev=%u kind=media uid=%@ name=%@ format=%@", dev, uid, name ?: @"?", format);
    if (rec->speaker && atomic_exchange(&mxbSpkDev, dev) != dev && mxbOnSpeakerDevice) {
        void (*cb)(uint32_t) = mxbOnSpeakerDevice;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ cb(dev); }); // not inside the HAL's call
    }
    OSStatus made = ((MXBCreateFn)mxbOrigCreate)(dev, mxbIOProc, rec, outID);
    // the first limited output: have the volumes applied again, now that levels above 100% are allowed
    if (made == 0 && !mxbSpeakerOnly && !atomic_exchange(&mxbAttached, true))
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), mxbQ(), ^{ notify_post("com.goldenappleguy.mixer.audio.volumes"); });
    return made;
}

static dispatch_queue_t mxbQ(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mxbQueue = dispatch_queue_create("mixer.audio.boost", DISPATCH_QUEUE_SERIAL); });
    return mxbQueue;
}

static void mxbTick(void) {
    NSArray *recs;
    @synchronized (mxbLock) { recs = [mxbRecs copy]; }
    bool active = atomic_load(&mxbActive);
    bool limitOn = atomic_load(&mxbLimitOn) != 0;
    for (NSValue *v in recs) {
        MXBRecord *r = v.pointerValue;
        uint32_t calls = atomic_exchange(&r->calls, 0), failed = atomic_exchange(&r->failed, 0);
        uint32_t limited = atomic_exchange(&r->limited, 0);
        float pin = mxbLoadF(&r->peakIn), pout = mxbLoadF(&r->peakOut), minLim = mxbLoadF(&r->minLim);
        atomic_store(&r->peakIn, 0);
        atomic_store(&r->peakOut, 0);
        mxbStoreF(&r->minLim, 1.0f);
        if (!calls) continue;
        float gr = minLim < 1.0f ? -20.0f * log10f(minLim) : 0.0f;
        blog(@"BOOST dev=%u calls=%u in=%.3f (%.1f dBFS) out=%.3f (%.1f dBFS) maxGR=%.1f dB limited=%u failed=%u active=%d lim=%s rel=%.0fms ceil=%.1fdB eq=%s cls=%u rate=%.0f kind=%s",
             r->deviceID, calls, pin, 20.0f * log10f(pin), pout, 20.0f * log10f(pout), gr, limited, failed, active,
             limitOn ? "on" : "off", mxbLoadF(&mxbRelMs), mxbLoadF(&mxbCeilDB), r->eqLive ? (r->eqBoosts ? "boost" : "on") : "off",
             r->eqClass, r->rate, r->speaker ? "speaker" : "media");
    }
}

static void mxbSetDebugTimer(bool on) {
    if (on == mxbTimerOn) return;
    if (!mxbTimer) {
        mxbTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, mxbQ());
        dispatch_source_set_timer(mxbTimer, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), 1 * NSEC_PER_SEC, 50 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(mxbTimer, ^{ mxbTick(); });
    }
    if (on) dispatch_resume(mxbTimer);
    else dispatch_suspend(mxbTimer);
    mxbTimerOn = on;
}

// Called from mixCycle (not real-time): publishes activity, the limiter settings and the debug flag.
static void mxBoostSetState(bool active, bool debug, bool limit, float releaseMs, float ceilingDB, float holdMs, float loudness) {
    MXBoostParams p = mxBoostMakeParams(limit, releaseMs, ceilingDB);
    mxbStoreF(&mxbKnee, mxBoostKnee(loudness));
    atomic_store(&mxbHold, (uint32_t)(holdMs * 48.0f));
    mxbStoreF(&mxbCeiling, p.ceiling);
    mxbStoreF(&mxbRel, p.rel);
    atomic_store(&mxbLimitOn, limit ? 1 : 0);
    mxbStoreF(&mxbRelMs, releaseMs);
    mxbStoreF(&mxbCeilDB, ceilingDB);
    atomic_store(&mxbActive, active ? 1 : 0);
    atomic_store(&mxbDebug, debug ? 1 : 0);
    if (mxbInstalled) mxbSetDebugTimer(debug);
}

// Called when eq.plist changes (not real-time): on/off, the phone's output class and the three curves (dB).
static __attribute__((unused)) void mxEQSetParams(bool on, uint32_t route, const float gains[3][MXEQ_BANDS], const float pre[3]) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    @synchronized (lock) {
        atomic_fetch_add_explicit(&mxeqSeq, 1, memory_order_acq_rel); // odd: being written
        atomic_thread_fence(memory_order_release);
        for (int c = 0; c < 3; c++) {
            for (int b = 0; b < MXEQ_BANDS; b++) mxeqParams.gain[c][b] = mxeqClampDB(gains[c][b]);
            mxeqParams.pre[c] = isfinite(pre[c]) ? fminf(fmaxf(pre[c], -24.0f), 12.0f) : 0.0f;
        }
        atomic_fetch_add_explicit(&mxeqSeq, 1, memory_order_release); // even: done
    }
    atomic_store(&mxeqRoute, route > 2 ? 2 : route);
    atomic_store(&mxeqOn, on ? 1 : 0);
}

// Called from the MixerAudio ctor (iOS 17 path) before mixerStart().
// speaker: per-app output is on (iOS 17+), so the iPhone Speaker output gets wrapped for its own volume even when
// boost itself can't run (boost.off, or AudioToolbox not found): then only that output is wrapped and nothing is limited.
static void mxBoostInstall(bool speaker) {
    mxbLock = [NSObject new];
    mxbRecs = [NSMutableArray array];
    mxBoostSetState(false, false, true, 80.0f, -1.0f, 5.0f, 50.0f); // defaults until the first mixer cycle publishes the prefs
    bool off = access(MIXDIR "boost.off", F_OK) == 0;
    if (off && !speaker) { blog(@"BOOST hook skipped: boost.off present"); return; }
    void *fn = dlsym(RTLD_DEFAULT, "AudioDeviceCreateIOProcID");
    bool text = !off && mxbFindAudioToolboxText();
    if (!fn || (!text && !speaker)) { blog(@"BOOST hook not installed: AudioDeviceCreateIOProcID %s, AudioToolbox __TEXT %s", fn ? "found" : "missing", mxbTextHi ? "found" : "missing"); return; }
    mxbSpeakerOnly = !text;
    if (mxbSpeakerOnly) blog(@"BOOST %s: only the iPhone Speaker output is wrapped (its volume), nothing is limited", off ? "boost.off present" : "AudioToolbox __TEXT missing");
    if (!mxHookBegin(MIXDIR "boost.installing")) { blog(@"BOOST hook skipped: audiomxd died twice installing it this boot"); return; }
    MSHookFunction(fn, (void *)mxbCreateIOProcID, &mxbOrigCreate); // from dlsym: already signed
    mxHookEnd(MIXDIR "boost.installing");
    mxbInstalled = mxbOrigCreate != NULL;
    blog(@"BOOST AudioDeviceCreateIOProcID wrap %@ (AudioToolbox __TEXT 0x%lx-0x%lx)", mxbInstalled ? @"installed" : @"FAILED", (unsigned long)mxbTextLo, (unsigned long)mxbTextHi);
}

typedef struct { float master; BOOL limit; float releaseMs; float ceilingDB; float holdMs; float loudness; float speakerBoost; NSSet *apps; } MXBoostSettings;
// boost.plist, written by SpringBoard next to volumes.plist
static MXBoostSettings mxBoostSettings(NSString *path) {
    NSDictionary *b = [NSDictionary dictionaryWithContentsOfFile:path];
    NSNumber *m = b[@"master"], *l = b[@"limiter"], *r = b[@"releaseMs"], *c = b[@"ceilingDB"], *h = b[@"holdMs"], *ld = b[@"loudness"], *sb = b[@"speakerBoost"];
    NSArray *a = b[@"apps"];
    MXBoostSettings s;
    s.apps = [a isKindOfClass:NSArray.class] ? [NSSet setWithArray:a] : [NSSet set];
    s.master = fminf(fmaxf([m isKindOfClass:NSNumber.class] ? m.floatValue : 1.0f, 1.0f), 2.0f);
    s.limit = [l isKindOfClass:NSNumber.class] ? l.boolValue : YES;
    s.releaseMs = fminf(fmaxf([r isKindOfClass:NSNumber.class] ? r.floatValue : 80.0f, 10.0f), 1000.0f);
    s.ceilingDB = fminf(fmaxf([c isKindOfClass:NSNumber.class] ? c.floatValue : -1.0f, -12.0f), 0.0f);
    s.holdMs = fminf(fmaxf([h isKindOfClass:NSNumber.class] ? h.floatValue : 5.0f, 0.0f), 50.0f);
    s.loudness = fminf(fmaxf([ld isKindOfClass:NSNumber.class] ? ld.floatValue : 50.0f, 0.0f), 100.0f);
    s.speakerBoost = fminf(fmaxf([sb isKindOfClass:NSNumber.class] ? sb.floatValue : 1.0f, 1.0f), 2.0f);
    return s;
}
#endif // !MX_BOOST_TEST
