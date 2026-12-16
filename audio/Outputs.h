// MixerAudio per-app output (iOS 17+, audiomxd). SpringBoard writes outputs.plist { displayID: "speaker" } and posts
// OUTNOTE. An app with a rule plays on the iPhone speaker while everything else follows the phone's output.
//
// - Rules are applied where iOS builds a session's routing: MXCoreSession's setAudioBehaviour: and
//   setAudioDestinationPriority: get the app's destination instead of iOS's, so the rule survives app relaunches,
//   category changes and audiomxd restarts.
// - A session that is already playing is moved by cmsUpdateAudioBehavior(session), MediaExperience's own "re-read
//   this session's behaviour and move its audio" (found by the name it logs; same on 17.0, 18.6 and 26.6). Without
//   it a new rule takes effect when the app next starts its audio.
// - The speaker's own volume (Output Volume module) is a gain on VirtualAudioDevice_SpeakerAlert, in Boost.h's
//   wrapper of that output.
// Must be included after Boost.h, blog(), mixMgr() and MXFind.h. Switch: outputs.off = no per-app output.
#pragma once
#import <os/lock.h>

#define OUTFILE MIXDIR "outputs.plist"
#define OUTREADY MIXDIR "outputs.ready"   // audiomxd writes: per-app output works here (SpringBoard shows the menu)
#define OUTNOTE "com.goldenappleguy.mixer.audio.outputs"

@interface NSObject (MXOutputSession)
- (NSArray *)audioDestinationPriority;
- (void)setAudioDestinationPriority:(NSArray *)a;
- (id)audioBehaviour;
- (void)setAudioBehaviour:(id)b;
@end

static NSDictionary *mxoRules; // displayID -> @[destination]
static os_unfair_lock mxoLock = OS_UNFAIR_LOCK_INIT;
static NSString *mxoBehaviourKey; // kMXSession_AudioBehaviorKey_Destination
static void (*mxoUpdate)(id session); // cmsUpdateAudioBehavior
static void (*mxoOrigSetBehaviour)(id, SEL, id);
static void (*mxoOrigSetPriority)(id, SEL, id);

static NSString *mxoExportString(const char *name) {
    CFStringRef *v = (CFStringRef *)dlsym(RTLD_DEFAULT, name);
    return v && *v ? (__bridge NSString *)*v : nil;
}

// Browser audio (WebKit GPU) and MusicKit apps (MediaPlayer service) play under a shared ID: their rule is under the
// app they play for (what Mixer shows), the same key per-app volume uses. The shared ID's own rule comes second.
static BOOL mxoHosted(NSString *d) { return [d isEqualToString:@"com.apple.WebKit.GPU"] || isServiceDisplay(d); }
static NSArray *mxoDestFor(id s) {
    NSString *d = nil;
    @try { d = [s displayID]; } @catch (NSException *e) {}
    if (![d isKindOfClass:NSString.class]) return nil;
    os_unfair_lock_lock(&mxoLock);
    NSUInteger n = mxoRules.count;
    NSArray *r = mxoRules[d];
    os_unfair_lock_unlock(&mxoLock);
    if (!n || !mxoHosted(d)) return r;
    NSString *e = nil;
    @try { e = effectiveID(s); } @catch (NSException *x) {}
    if (![e isKindOfClass:NSString.class] || [e isEqualToString:d]) return r;
    os_unfair_lock_lock(&mxoLock);
    NSArray *own = mxoRules[e];
    os_unfair_lock_unlock(&mxoLock);
    return own ?: r;
}

static void mxoSetBehaviour(id self, SEL _cmd, id b) {
    @try {
        NSArray *want = mxoDestFor(self);
        if (want && mxoBehaviourKey && [b isKindOfClass:NSDictionary.class] && ![b[mxoBehaviourKey] isEqual:want]) {
            NSMutableDictionary *m = [b mutableCopy];
            m[mxoBehaviourKey] = want;
            b = m;
        }
    } @catch (NSException *e) {}
    mxoOrigSetBehaviour(self, _cmd, b);
}

static void mxoSetPriority(id self, SEL _cmd, id a) {
    @try {
        NSArray *want = mxoDestFor(self);
        if (want && ![a isEqual:want]) a = want;
    } @catch (NSException *e) {}
    mxoOrigSetPriority(self, _cmd, a);
}

// Reads outputs.plist; with moveLive, moves the live sessions of every app whose rule changed.
static void mxoLoad(BOOL moveLive) {
    NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:@OUTFILE];
    NSString *spk = mxoExportString("kMXSessionAudioDestination_SpeakerAlert");
    NSMutableDictionary *next = [NSMutableDictionary dictionary];
    for (NSString *app in raw)
        if ([app isKindOfClass:NSString.class] && [raw[app] isEqual:@"speaker"] && spk) next[app] = @[spk];
    os_unfair_lock_lock(&mxoLock);
    NSDictionary *prev = mxoRules ?: @{};
    mxoRules = next;
    os_unfair_lock_unlock(&mxoLock);
    NSMutableSet *changed = [NSMutableSet set];
    for (NSString *k in prev) if (![next[k] isEqual:prev[k]]) [changed addObject:k];
    for (NSString *k in next) if (![prev[k] isEqual:next[k]]) [changed addObject:k];
    blog(@"OUTPUTS %lu app(s) on the speaker%@", (unsigned long)next.count, changed.count ? [NSString stringWithFormat:@", changed %@", [changed.allObjects componentsJoinedByString:@" "]] : @"");
    if (!moveLive || !changed.count) return;
    if (!mxoUpdate) { blog(@"OUTPUTS live move unavailable: takes effect when the app restarts its audio"); return; }
    id mgr = mixMgr();
    NSArray *sessions = mgr ? [mgr copyMXCoreSessionList] : nil;
    for (id s in sessions) {
        @try {
            NSString *d = [s displayID];
            if (![d isKindOfClass:NSString.class] || ![[s clientPID] intValue]) continue; // closed apps leave sessions with no pid
            NSString *e = mxoHosted(d) ? effectiveID(s) : d;
            if (![changed containsObject:d] && !(e && [changed containsObject:e])) continue;
            // cmsUpdateAudioBehavior only acts when the session's behaviour differs from its category's default, so the
            // new destination goes on the session first (moving back to the phone's output it still holds the old rule)
            NSArray *want = (e ? next[e] : nil) ?: next[d];
            id b = [s audioBehaviour];
            if (want && mxoBehaviourKey && [b isKindOfClass:NSDictionary.class]) {
                NSMutableDictionary *m = [b mutableCopy];
                m[mxoBehaviourKey] = want;
                [s setAudioBehaviour:m];
                [s setAudioDestinationPriority:want];
            }
            mxoUpdate(s);
            blog(@"OUTPUTS moved %@ -> %@", e ?: d, [[s audioDestinationPriority] componentsJoinedByString:@" "] ?: @"?");
        } @catch (NSException *e) { blog(@"OUTPUTS move exception %@", e.name); }
    }
}

// Called from the ctor with MediaExperience's image (before its function starts are freed).
#define SPKVOL "com.goldenappleguy.mixer.speaker.volume"   // state: volume 0-1000, plus 1 (0 = never set = full)
#define SPKACTIVE "com.goldenappleguy.mixer.speaker.active" // state: 1 while the speaker output carries audio
// The iPhone Speaker output also carries alarms and ringtones while the phone plays elsewhere: while one of those
// plays, the speaker's own volume steps aside (full level) so a low setting can't hide an alarm.
static float mxoSpkUser = 1.0f; // the slider's level as gain (queue q)
static float mxoSpkBoost = 1.0f; // Speaker Boost: 1, 1.5 or 2 (queue q)
static BOOL mxoAlertOn;
static BOOL mxoAlertPlaying(void) {
    id mgr = mixMgr();
    NSArray *sessions = mgr ? [mgr copyMXCoreSessionList] : nil;
    for (id s in sessions) {
        @try {
            if (![s isPlaying]) continue;
            NSString *c = [s audioCategory];
            if (![c isKindOfClass:NSString.class]) continue;
            // only what must be heard: alarms, ringtones, emergency alerts. Not notification sounds or calls, which
            // would turn an app playing on the speaker up to full while they play.
            if ([c containsString:@"Alarm"] || [c containsString:@"Ringtone"] || [c containsString:@"EmergencyAlert"]) return YES;
        } @catch (NSException *e) {}
    }
    return NO;
}
static void mxoApplySpeakerGain(void) { mxBoostSetSpeakerGain(mxoAlertOn ? 1.0f : mxoSpkUser * mxoSpkBoost); }
// SpringBoard sets SPKIOS once iOS's own media volume for the speaker carries the level (it sets that volume from
// SPKVOL): then no gain of ours goes on top, or the two would multiply. Without it (older SpringBoard part, a system
// without the call) the level is a gain here, as before.
#define SPKIOS "com.goldenappleguy.mixer.speaker.ioslevel"
static int mxoVolTok, mxoIOSTok;
static void mxoReadVolume(void) {
    uint64_t v = 0, ios = 0;
    if (mxoVolTok) notify_get_state(mxoVolTok, &v);
    if (mxoIOSTok) notify_get_state(mxoIOSTok, &ios);
    v = v ? MIN(v - 1, 1000) : 1000;
    float g = v / 1000.0f;
    mxoSpkUser = ios == 1 ? 1.0f : g * g; // slider position to loudness: square curve, like a fader
    mxoApplySpeakerGain();
}
// No polling: CoreAudio tells when the speaker output starts or stops running ('goin' listener on its device), and
// mixCycle (a session started or stopped) asks for a look too (mxoKick). Alarms are looked for only then.
static dispatch_queue_t mxoQ;
typedef OSStatus (*MXOGetPropFn)(uint32_t, const MXBPropAddress *, uint32_t, const void *, uint32_t *, void *);
// 1 running, 0 stopped, -1 can't tell (then the frame count decides)
static int mxoSpeakerRunning(void) {
    static MXOGetPropFn get;
    if (!get) get = (MXOGetPropFn)dlsym(RTLD_DEFAULT, "AudioObjectGetPropertyData");
    uint32_t dev = atomic_load(&mxbSpkDev), running = 0, size = sizeof running;
    MXBPropAddress a = {'goin', 'glob', 0};
    if (!get || !dev || get(dev, &a, 0, NULL, &size, &running) != 0) return -1;
    return running != 0;
}
static void mxoSpeakerTick(void) {
    static uint64_t last;
    static int lastActive = -1, tok;
    uint64_t now = mxBoostSpeakerFrames();
    int running = mxoSpeakerRunning();
    int active = running >= 0 ? running : now != last;
    last = now;
    float own = mxoSpkUser * mxoSpkBoost;
    BOOL alert = active && (own < 0.999f || own > 1.001f) && mxoAlertPlaying(); // alarms play at their normal level; only looked at while the speaker plays
    if (alert != mxoAlertOn) {
        mxoAlertOn = alert;
        mxoApplySpeakerGain();
        blog(@"OUTPUTS speaker volume %@", alert ? @"at full: an alert or alarm is playing" : @"back to its own level");
    }
    if (active == lastActive) return;
    lastActive = active;
    if (!tok) notify_register_check(SPKACTIVE, &tok);
    notify_set_state(tok, active);
    notify_post(SPKACTIVE);
}
// Speaker Boost from boost.plist (mixCycle)
static void mxoSetSpeakerBoost(float b) {
    if (!mxoQ) return;
    dispatch_async(mxoQ, ^{
        if (fabsf(b - mxoSpkBoost) < 0.001f) return;
        mxoSpkBoost = b;
        mxoApplySpeakerGain();
        blog(@"OUTPUTS speaker boost %.0f%%", b * 100);
    });
}
// A playing session of an app with a rule that isn't on the rule's output: move it. Most apps' sessions get the rule
// as iOS sets them up (the hooks above), but some never pass through there (Hinge's video player plays on the
// phone's output although its app is set to the speaker). Twice per session at most, so one iOS won't move can't
// be retried on every cycle. Queue q.
static void mxoEnforce(void) {
    if (!mxoUpdate || !mxoBehaviourKey) return;
    os_unfair_lock_lock(&mxoLock);
    NSUInteger n = mxoRules.count;
    os_unfair_lock_unlock(&mxoLock);
    if (!n) return;
    static NSMapTable *tries; // session -> moves made
    if (!tries) tries = [NSMapTable weakToStrongObjectsMapTable];
    id mgr = mixMgr();
    NSArray *sessions = mgr ? [mgr copyMXCoreSessionList] : nil;
    for (id s in sessions) {
        @try {
            if (![s isPlaying] || ![[s clientPID] intValue]) continue;
            NSArray *want = mxoDestFor(s);
            if (!want.count) continue;
            NSArray *has = [s audioDestinationPriority];
            if ([has isKindOfClass:NSArray.class] && [has.firstObject isEqual:want.firstObject]) continue;
            int done = [[tries objectForKey:s] intValue];
            if (done >= 2) continue;
            [tries setObject:@(done + 1) forKey:s];
            id b = [s audioBehaviour];
            if ([b isKindOfClass:NSDictionary.class]) {
                NSMutableDictionary *m = [b mutableCopy];
                m[mxoBehaviourKey] = want;
                [s setAudioBehaviour:m];
            }
            [s setAudioDestinationPriority:want];
            mxoUpdate(s);
            blog(@"OUTPUTS moved %@ -> %@ (playing on another output)", [s displayID],
                 [[s audioDestinationPriority] componentsJoinedByString:@" "] ?: @"?");
        } @catch (NSException *e) { blog(@"OUTPUTS enforce exception %@", e.name); }
    }
}
static void mxoKick(void) {
    if (!mxoQ) return;
    dispatch_async(mxoQ, ^{ @autoreleasepool { mxoEnforce(); mxoSpeakerTick(); } });
}
// the speaker's device: listen for it starting and stopping (each device once; a new one replaces it on a new HAL setup)
typedef OSStatus (*MXOAddListenerFn)(uint32_t, const MXBPropAddress *, dispatch_queue_t, void (^)(uint32_t, const MXBPropAddress *));
static void mxoWatchSpeaker(uint32_t dev) {
    dispatch_async(mxoQ, ^{
        static NSMutableSet *watched;
        if (!watched) watched = [NSMutableSet set];
        if (!dev || [watched containsObject:@(dev)]) return;
        MXOAddListenerFn add = (MXOAddListenerFn)dlsym(RTLD_DEFAULT, "AudioObjectAddPropertyListenerBlock");
        MXBPropAddress a = {'goin', 'glob', 0};
        OSStatus r = add ? add(dev, &a, mxoQ, ^(uint32_t n, const MXBPropAddress *addrs) { @autoreleasepool { mxoSpeakerTick(); } }) : -1;
        if (r == 0) [watched addObject:@(dev)];
        blog(@"OUTPUTS speaker dev=%u start/stop listener %@ (running %d)", dev, r == 0 ? @"on" : [NSString stringWithFormat:@"FAILED %d", (int)r], mxoSpeakerRunning());
        mxoSpeakerTick();
    });
}
// Taking headphones out: iOS's mixer (AQMixEngine_VAD::RouteChanged, in AudioToolbox) keeps every output silent
// for a second or two, so nothing blares from the speaker before apps pause. Apps Mixer plays on the iPhone
// Speaker never left it, and that second of silence is a gap in them, so while the speaker output is running the
// silence is skipped. The "silent until" time is found by what it is, not by its place alone: a field that this call
// changed to a time under 3 s ahead (the 17.0 layout: +0x50). Anything else is left as it was.
static void (*mxoOrigRouteChanged)(void *engine, void *info, bool b);
static void mxoRouteChanged(void *engine, void *info, bool b) {
    volatile uint64_t *until = (volatile uint64_t *)((uint8_t *)engine + 0x50);
    uint64_t before = *until;
    mxoOrigRouteChanged(engine, info, b);
    uint64_t after = *until, now = mach_absolute_time();
    if (after == before || after <= now) return;
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    double ahead = (double)(after - now) * tb.numer / tb.denom / 1e9;
    double since = (double)(now - atomic_load(&mxbSpkLastIO)) * tb.numer / tb.denom / 1e9;
    if (ahead > 3.0) return;
    if (since > 0.5) { blog(@"OUTPUTS route change: %.2f s of silence (the speaker output isn't playing)", ahead); return; }
    *until = 0;
    blog(@"OUTPUTS route change: %.2f s of silence skipped (the speaker output is playing)", ahead);
}
static void mxoRouteSilenceInstall(void) {
    void *h = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_NOW);
    void *sym = h ? dlsym(h, "AudioQueueNewOutput") : NULL;
    Dl_info info;
    MXImage at;
    bool ok = false;
    if (sym && dladdr(sym, &info) && info.dli_fbase)
        for (uint32_t i = 0; i < _dyld_image_count(); i++)
            if (_dyld_get_image_header(i) == info.dli_fbase) { ok = mxImageInit(&at, info.dli_fbase, _dyld_get_image_vmaddr_slide(i)); break; }
    if (!ok) { blog(@"OUTPUTS route silence: AudioToolbox not readable"); return; }
    void *fn = mxFindByName(&at, "%25s:%-5d AQMixEngine_VAD(%p)::RouteChanged, reason %d, category %d, %.3f seconds of silence, %s%s");
    free((void *)at.starts);
    if (!fn) { blog(@"OUTPUTS route silence: RouteChanged not found"); return; }
    if (!mxHookBegin(MIXDIR "routesilence.installing")) { blog(@"OUTPUTS route silence: skipped (audiomxd died twice installing it this boot)"); return; }
    MSHookFunction(mxSign(fn), (void *)mxoRouteChanged, (void **)&mxoOrigRouteChanged);
    mxHookEnd(MIXDIR "routesilence.installing");
    blog(@"OUTPUTS route silence hook %@", mxoOrigRouteChanged ? @"installed" : @"FAILED");
}
static void mxOutputsInstall(const MXImage *im) {
    static dispatch_queue_t q;
    q = dispatch_queue_create("mixer.audio.outputs", DISPATCH_QUEUE_SERIAL);
    // the speaker's own volume and whether it is in use (Output Volume module); works with or without the rules
    static int volWatch, iosWatch;
    notify_register_check(SPKVOL, &mxoVolTok);
    notify_register_check(SPKIOS, &mxoIOSTok);
    notify_register_dispatch(SPKVOL, &volWatch, q, ^(int t) { mxoReadVolume(); });
    notify_register_dispatch(SPKIOS, &iosWatch, q, ^(int t) { mxoReadVolume(); });
    dispatch_sync(q, ^{ mxoReadVolume(); });
    mxoQ = q;
    mxbOnSpeakerDevice = mxoWatchSpeaker;
    if (atomic_load(&mxbSpkDev)) mxoWatchSpeaker(atomic_load(&mxbSpkDev)); // wrapped before this ran
    unlink(OUTREADY);
    if (access(MIXDIR "outputs.off", F_OK) == 0) { blog(@"OUTPUTS off (outputs.off)"); return; }
    Class c = objc_getClass("MXCoreSession");
    mxoBehaviourKey = mxoExportString("kMXSession_AudioBehaviorKey_Destination");
    NSString *spk = mxoExportString("kMXSessionAudioDestination_SpeakerAlert");
    if (!c || !mxoBehaviourKey || !spk || ![c instancesRespondToSelector:@selector(setAudioBehaviour:)] ||
        ![c instancesRespondToSelector:@selector(setAudioDestinationPriority:)] || ![c instancesRespondToSelector:@selector(audioBehaviour)]) {
        blog(@"OUTPUTS not available: session destinations missing on this iOS");
        return;
    }
    void *upd = mxFindByName(im, "cmsUpdateAudioBehavior");
    mxoUpdate = upd ? (void (*)(id))mxSign(upd) : NULL;
    if (!mxHookBegin(MIXDIR "outputs.installing")) { blog(@"OUTPUTS hooks skipped: audiomxd died twice installing them this boot"); return; }
    MSHookMessageEx(c, @selector(setAudioBehaviour:), (IMP)mxoSetBehaviour, (IMP *)&mxoOrigSetBehaviour);
    MSHookMessageEx(c, @selector(setAudioDestinationPriority:), (IMP)mxoSetPriority, (IMP *)&mxoOrigSetPriority);
    mxHookEnd(MIXDIR "outputs.installing");
    if (!mxoOrigSetBehaviour || !mxoOrigSetPriority) { blog(@"OUTPUTS hooks FAILED"); return; }
    mxoRouteSilenceInstall();
    mxoLoad(NO);
    static int tok;
    notify_register_dispatch(OUTNOTE, &tok, q, ^(int t) { @autoreleasepool { mxoLoad(YES); } });
    NSError *err = nil;
    BOOL wrote = [[@"1" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:@OUTREADY options:0 error:&err];
    blog(@"OUTPUTS on (live move %@)%@", mxoUpdate ? @"found" : @"NOT found",
         wrote && access(OUTREADY, F_OK) == 0 ? @"" : [NSString stringWithFormat:@", ready file NOT written: %@", err.localizedDescription ?: @"gone after writing"]);
}
