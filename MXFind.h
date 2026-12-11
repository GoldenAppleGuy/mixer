// MXFind: finds MediaExperience's private functions at runtime, the same way on every iOS version (14 and later),
// so the audio parts need no per-build addresses.
//
// - mxFindByName: the function that uses a C string, such as its own name, which these functions put in their
//   log messages (CMSUtility_ShouldInterrupt, cmsSetIsPlaying).
// - mxFindByRefs: the only function that uses all of the given addresses, such as exported constants
//   (CMSUtility_PostInterruptionCommandNotification uses four of the interruption info keys).
// - mxLocalSymbols: names from the shared cache's local symbol table, for tiny functions that have neither
//   (the iOS 14 session getters).
//
// Code references are ADRP + ADD pairs; the function containing a reference comes from the image's function
// starts (LC_FUNCTION_STARTS). Every lookup returns NULL rather than guess: one match or nothing.
// Checked against the shared caches of iOS 14.3, 15.4.1, 16.0, 17.0, 18.0 and 26.0 (tools/mxfind-test.c).
#pragma once
#include <mach-o/loader.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>
#include <stdbool.h>
#include <stdio.h>
#include <mach-o/nlist.h>

typedef struct {
    const uint8_t *base;   // the mach header, in memory
    intptr_t slide;        // memory address = address in the binary + slide
    uintptr_t text, textSize; // __TEXT,__text, in memory
    const uint32_t *starts; // function starts, in memory, sorted
    uint32_t nstarts;
} MXImage;

static __attribute__((unused)) uint64_t mx_uleb(const uint8_t **p, const uint8_t *end) {
    uint64_t r = 0; int s = 0;
    while (*p < end) { uint8_t b = *(*p)++; r |= (uint64_t)(b & 0x7f) << s; s += 7; if (b < 0x80) break; }
    return r;
}

// Fills im from a mach header in memory. false when the image doesn't have what the lookups need.
static __attribute__((unused)) bool mxImageInit(MXImage *im, const void *header, intptr_t slide) {
    memset(im, 0, sizeof *im);
    const struct mach_header_64 *mh = (const struct mach_header_64 *)header;
    if (!mh || mh->magic != MH_MAGIC_64) return false;
    im->base = (const uint8_t *)mh; im->slide = slide;
    uint64_t textVM = 0, leVM = 0, leFile = 0; uint32_t fsOff = 0, fsSize = 0; bool haveLE = false;
    const uint8_t *lc = im->base + sizeof *mh;
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *c = (const struct load_command *)lc;
        if (c->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *sg = (const struct segment_command_64 *)c;
            if (!strncmp(sg->segname, "__TEXT", 16)) {
                textVM = sg->vmaddr;
                const struct section_64 *sec = (const struct section_64 *)(sg + 1);
                for (uint32_t k = 0; k < sg->nsects; k++)
                    if (!strncmp(sec[k].sectname, "__text", 16)) { im->text = sec[k].addr + slide; im->textSize = sec[k].size; }
            } else if (!strncmp(sg->segname, "__LINKEDIT", 16)) { leVM = sg->vmaddr; leFile = sg->fileoff; haveLE = true; }
        } else if (c->cmd == LC_FUNCTION_STARTS) {
            const struct linkedit_data_command *ld = (const struct linkedit_data_command *)c;
            fsOff = ld->dataoff; fsSize = ld->datasize;
        }
        lc += c->cmdsize;
    }
    if (!im->text || !textVM || !haveLE || !fsSize) return false;
    // function starts: offsets from __TEXT, ULEB128 deltas, ending with 0
    const uint8_t *p = (const uint8_t *)(uintptr_t)(leVM + slide - leFile + fsOff), *end = p + fsSize;
    uint32_t cap = fsSize, n = 0;
    uint32_t *out = (uint32_t *)malloc(cap * sizeof(uint32_t));
    if (!out) return false;
    uint64_t off = 0;
    while (p < end && n < cap) {
        uint64_t d = mx_uleb(&p, end);
        if (!d) break;
        off += d;
        out[n++] = (uint32_t)off;
    }
    // sanity: the starts must fall inside __text, or the table isn't what it should be
    uintptr_t textStart = (uintptr_t)(textVM + slide);
    if (!n || textStart + out[0] < im->text || textStart + out[n - 1] >= im->text + im->textSize) { free(out); return false; }
    im->starts = out; im->nstarts = n;
    return true;
}

// The start of the function containing addr, or 0.
static __attribute__((unused)) uintptr_t mxFunctionAt(const MXImage *im, uintptr_t addr) {
    uintptr_t textStart = (uintptr_t)im->base; // __TEXT begins at the mach header
    if (addr < im->text || addr >= im->text + im->textSize || !im->nstarts) return 0;
    uint32_t off = (uint32_t)(addr - textStart), lo = 0, hi = im->nstarts;
    while (hi - lo > 1) { uint32_t mid = (lo + hi) / 2; if (im->starts[mid] <= off) lo = mid; else hi = mid; }
    return im->starts[lo] <= off ? textStart + im->starts[lo] : 0;
}

// Calls hit(function, target index) for each ADRP + ADD in __text that computes one of the targets.
static __attribute__((unused)) void mxScanRefs(const MXImage *im, const uintptr_t *targets, int nt, void (*hit)(void *ctx, uintptr_t fn, int t), void *ctx) {
    const uint32_t *code = (const uint32_t *)im->text;
    size_t count = im->textSize / 4;
    uintptr_t page[32]; size_t at[32];
    for (int r = 0; r < 32; r++) { page[r] = 0; at[r] = 0; }
    for (size_t k = 0; k < count; k++) {
        uint32_t ins = code[k];
        uintptr_t pc = im->text + k * 4;
        if ((ins & 0x9f000000) == 0x90000000) { // ADRP
            int64_t imm = (int64_t)(((ins >> 29) & 3) | (((ins >> 5) & 0x7ffff) << 2));
            if (imm & (1 << 20)) imm -= (1 << 21);
            page[ins & 31] = (pc & ~(uintptr_t)0xfff) + (uintptr_t)(imm << 12); at[ins & 31] = k + 1;
        } else if ((ins & 0xff800000) == 0x91000000) { // ADD Xd, Xn, #imm
            int rn = (ins >> 5) & 31;
            if (!at[rn] || k + 1 - at[rn] > 16) continue;
            uintptr_t v = page[rn] + ((ins >> 10) & 0xfff);
            for (int t = 0; t < nt; t++)
                if (v == targets[t]) { uintptr_t fn = mxFunctionAt(im, pc); if (fn) hit(ctx, fn, t); }
        }
    }
}

typedef struct { uintptr_t fn[8]; uint32_t mask[8]; int n; bool overflow; } MXHits;
static __attribute__((unused)) void mx_collect(void *ctx, uintptr_t fn, int t) {
    MXHits *h = (MXHits *)ctx;
    for (int i = 0; i < h->n; i++) if (h->fn[i] == fn) { h->mask[i] |= 1u << t; return; }
    if (h->n == 8) { h->overflow = true; return; }
    h->fn[h->n] = fn; h->mask[h->n++] = 1u << t;
}

// The only function that uses every one of the n addresses (n <= 8), or NULL.
static __attribute__((unused)) void *mxFindByRefs(const MXImage *im, const uintptr_t *addrs, int n) {
    MXHits h; memset(&h, 0, sizeof h);
    mxScanRefs(im, addrs, n, mx_collect, &h);
    uintptr_t found = 0; int matches = 0;
    for (int i = 0; i < h.n; i++) if (h.mask[i] == (1u << n) - 1) { found = h.fn[i]; matches++; }
    return matches == 1 && !h.overflow ? (void *)found : NULL;
}

// The only function that uses the C string name (found in __TEXT outside __text), or NULL.
static __attribute__((unused)) void *mxFindByName(const MXImage *im, const char *name) {
    const struct mach_header_64 *mh = (const struct mach_header_64 *)im->base;
    size_t len = strlen(name) + 1;
    uintptr_t strs[8]; int ns = 0;
    const uint8_t *lc = im->base + sizeof *mh;
    for (uint32_t i = 0; i < mh->ncmds && ns < 8; i++) {
        const struct load_command *c = (const struct load_command *)lc;
        if (c->cmd == LC_SEGMENT_64 && !strncmp(((const struct segment_command_64 *)c)->segname, "__TEXT", 16)) {
            const struct segment_command_64 *sg = (const struct segment_command_64 *)c;
            const struct section_64 *sec = (const struct section_64 *)(sg + 1);
            for (uint32_t k = 0; k < sg->nsects && ns < 8; k++) {
                if (!strncmp(sec[k].sectname, "__text", 16) || (sec[k].flags & SECTION_TYPE) != S_CSTRING_LITERALS) continue;
                const char *s = (const char *)(uintptr_t)(sec[k].addr + im->slide), *e = s + sec[k].size;
                for (const char *q = s; q + len <= e && ns < 8; q += strlen(q) + 1)
                    if (!memcmp(q, name, len)) strs[ns++] = (uintptr_t)q;
            }
        }
        lc += c->cmdsize;
    }
    if (!ns) return NULL;
    MXHits h; memset(&h, 0, sizeof h);
    mxScanRefs(im, strs, ns, mx_collect, &h);
    return h.n == 1 && !h.overflow ? (void *)h.fn[0] : NULL;
}

// iOS 14: looks up local symbols in the shared cache file (the cache's own local symbol table, which iOS 14
// keeps in the main cache file). dylibOffset = the image's mach header minus the cache's start, both unslid or
// both slid. Fills out[i] with the unslid address of names[i] (0 when missing). false when the table is unusable.
static __attribute__((unused)) bool mxLocalSymbols(const char *cachePath, uint64_t dylibOffset, const char **names, int n, uint64_t *out) {
    for (int i = 0; i < n; i++) out[i] = 0;
    FILE *f = fopen(cachePath, "rb");
    if (!f) return false;
    bool ok = false;
    uint8_t hdr[0x100];
    if (fread(hdr, 1, sizeof hdr, f) != sizeof hdr || memcmp(hdr, "dyld_v1", 7)) goto done;
    uint64_t lso, lss; memcpy(&lso, hdr + 0x48, 8); memcpy(&lss, hdr + 0x50, 8);
    if (!lso || !lss) goto done;
    uint32_t info[6];
    if (fseeko(f, (off_t)lso, SEEK_SET) || fread(info, 4, 6, f) != 6) goto done; // nlistOffset nlistCount stringsOffset stringsSize entriesOffset entriesCount
    uint32_t start = 0, count = 0; bool found = false;
    if (fseeko(f, (off_t)(lso + info[4]), SEEK_SET)) goto done;
    for (uint32_t e = 0; e < info[5]; e++) { // 12-byte entries: dylibOffset, nlistStartIndex, nlistCount
        uint32_t ent[3];
        if (fread(ent, 4, 3, f) != 3) goto done;
        if (ent[0] == dylibOffset) { start = ent[1]; count = ent[2]; found = true; break; }
    }
    if (!found || !count || (uint64_t)start + count > info[1]) goto done;
    struct nlist_64 *nl = (struct nlist_64 *)malloc((size_t)count * sizeof *nl);
    if (!nl) goto done;
    if (fseeko(f, (off_t)(lso + info[0] + (uint64_t)start * sizeof *nl), SEEK_SET) || fread(nl, sizeof *nl, count, f) != count) { free(nl); goto done; }
    char buf[96];
    for (uint32_t k = 0; k < count; k++) {
        if (nl[k].n_un.n_strx >= info[3] || fseeko(f, (off_t)(lso + info[2] + nl[k].n_un.n_strx), SEEK_SET)) continue;
        size_t got = fread(buf, 1, sizeof buf - 1, f); buf[got] = 0;
        for (int i = 0; i < n; i++) if (buf[0] == '_' && !strcmp(buf + 1, names[i])) out[i] = nl[k].n_value;
    }
    free(nl);
    ok = true;
done:
    fclose(f);
    return ok;
}

// A guard around installing a hook. If the daemon dies while installing, it leaves the marker behind. After two
// such deaths in a row the hook is skipped for the rest of this boot instead of dying again and again; a new boot
// tries again. Two, so that one outside restart landing mid-install doesn't count. mxHookBegin: false = skip.
#include <sys/sysctl.h>
static __attribute__((unused)) bool mxHookBegin(const char *marker) {
    char boot[64] = {0}, was[64] = {0};
    size_t len = sizeof boot - 1;
    if (sysctlbyname("kern.bootsessionuuid", boot, &len, NULL, 0) || !boot[0]) return true;
    int deaths = 0;
    FILE *f = fopen(marker, "r");
    if (f) {
        int n = 0;
        if (fscanf(f, "%63s %d", was, &n) >= 1 && !strcmp(was, boot)) deaths = n + 1;
        fclose(f);
        if (deaths >= 2) return false;
    }
    f = fopen(marker, "w");
    if (f) { fprintf(f, "%s %d", boot, deaths); fclose(f); }
    return true;
}
static __attribute__((unused)) void mxHookEnd(const char *marker) { remove(marker); }

#ifdef __OBJC__
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <unistd.h>
#include <objc/runtime.h>
#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif

// The audio daemon that decides interruptions: audiomxd where it exists (iOS 17 and later), mediaserverd before.
static __attribute__((unused)) bool mxInAudioDaemon(void) {
    const char *want = access("/usr/libexec/audiomxd", F_OK) == 0 ? "audiomxd" : "mediaserverd";
    return !strcmp(getprogname(), want);
}

// Which audio part fits this iOS: 17 = MXSessionManager has its session list and ducking (iOS 17+),
// 15 = MXCoreSession without them (iOS 15-16), 14 = sessions are CMSession C objects (iOS 14).
static __attribute__((unused)) int mxAudioGeneration(void) {
    Class mgr = objc_getClass("MXSessionManager"), core = objc_getClass("MXCoreSession");
    if (mgr && class_getInstanceMethod(mgr, sel_registerName("copyMXCoreSessionList"))) return 17;
    return core ? 15 : 14;
}

// Strips first, so a pointer that is already signed (from dlsym) is safe too: signing one twice corrupts it
// on about half of all boots.
static __attribute__((unused)) void *mxSign(void *fn) {
#if __has_feature(ptrauth_calls)
    return fn ? ptrauth_sign_unauthenticated(ptrauth_strip(fn, ptrauth_key_function_pointer), ptrauth_key_function_pointer, 0) : NULL;
#else
    return fn;
#endif
}

// MediaExperience as loaded in this process. *exported is any exported symbol of it, found with dlsym.
static __attribute__((unused)) bool mxMediaExperience(MXImage *im, void **exportedOut) {
    void *h = dlopen("/System/Library/PrivateFrameworks/MediaExperience.framework/MediaExperience", RTLD_NOW);
    void *sym = h ? dlsym(h, "CMSessionBeginInterruption") : NULL;
    Dl_info info;
    if (!sym || !dladdr(sym, &info) || !info.dli_fbase) return false;
    if (exportedOut) *exportedOut = sym;
    for (uint32_t i = 0; i < _dyld_image_count(); i++)
        if (_dyld_get_image_header(i) == info.dli_fbase) return mxImageInit(im, info.dli_fbase, _dyld_get_image_vmaddr_slide(i));
    return false;
}

// An exported data symbol of MediaExperience, trying each name in turn (iOS 15 renamed kCMSession* to kMXSession*).
static __attribute__((unused)) uintptr_t mxExport(const char *a, const char *b) {
    void *h = dlopen("/System/Library/PrivateFrameworks/MediaExperience.framework/MediaExperience", RTLD_NOW);
    void *p = h ? dlsym(h, a) : NULL;
    if (!p && b && h) p = dlsym(h, b);
    return (uintptr_t)p;
}

// CMSUtility_PostInterruptionCommandNotification: the only function using these four interruption keys
static __attribute__((unused)) void *mxFindPostCommand(const MXImage *im) {
    uintptr_t a[4] = {
        mxExport("kMXSessionInterruptionInfoKey_QuietVolume", "kCMSessionInterruptionInfoKey_QuietVolume"),
        mxExport("kMXSessionInterruptionInfoKey_VolumeChangeDuration", "kCMSessionInterruptionInfoKey_VolumeChangeDuration"),
        mxExport("kMXSessionInterruptionInfoKey_InterruptedDueToAppSuspension", "kCMSessionInterruptionInfoKey_InterruptedDueToAppSuspension"),
        mxExport("kMXSessionNotification_AirPlayVideoWillBeInterrupted", "kCMSessionNotification_AirPlayVideoWillBeInterrupted"),
    };
    for (int i = 0; i < 4; i++) if (!a[i]) return NULL;
    return mxFindByRefs(im, a, 4);
}

// CMSUtility_ShouldInterrupt(interruptor, victim, flag): found by name, then checked: it starts by comparing
// its first two arguments (cmp x0, x1) on every version from 14 to 26.
static __attribute__((unused)) void *mxFindShouldInterrupt(const MXImage *im) {
    uint32_t *fn = (uint32_t *)mxFindByName(im, "CMSUtility_ShouldInterrupt");
    if (!fn) return NULL;
    for (int i = 0; i < 24; i++) if (fn[i] == 0xeb01001f) return fn;
    return NULL;
}
#endif
