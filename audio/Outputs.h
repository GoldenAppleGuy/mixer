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
static void mxoApplySpeakerGain(void) { mxBoostSetSpeakerGain(mxoAlertOn ? 1.0f : mxoSpkUser); }
static void mxoReadVolume(int token) {
    uint64_t v = 0;
    notify_get_state(token, &v);
    v = v ? MIN(v - 1, 1000) : 1000;
    float g = v / 1000.0f;
    mxoSpkUser = g * g; // slider position to loudness: square curve, like a fader
    mxoApplySpeakerGain();
}
// Battery: the speaker is looked at once a second only while it plays. Idle, every 30 s (with a wide leeway), and
// a session starting or stopping (mixCycle) asks for a look shortly after (mxoKick).
static dispatch_source_t mxoTimer;
static dispatch_queue_t mxoQ;
static void mxoSetTickRate(BOOL active) {
    if (!mxoTimer) return;
    uint64_t every = active ? NSEC_PER_SEC : 30 * NSEC_PER_SEC;
    dispatch_source_set_timer(mxoTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)every), every, active ? NSEC_PER_SEC / 4 : 10 * NSEC_PER_SEC);
}
static void mxoSpeakerTick(void) {
    static uint64_t last;
    static int lastActive = -1, tok;
    uint64_t now = mxBoostSpeakerFrames();
    int active = now != last;
    last = now;
    BOOL alert = active && mxoSpkUser < 0.999f && mxoAlertPlaying(); // only looked at while the speaker plays
    if (alert != mxoAlertOn) {
        mxoAlertOn = alert;
        mxoApplySpeakerGain();
        blog(@"OUTPUTS speaker volume %@", alert ? @"at full: an alert or alarm is playing" : @"back to its own level");
    }
    if (active == lastActive) return;
    lastActive = active;
    mxoSetTickRate(active);
    if (!tok) notify_register_check(SPKACTIVE, &tok);
    notify_set_state(tok, active);
    notify_post(SPKACTIVE);
}
static void mxoKick(void) {
    if (!mxoQ) return;
    // frames start a moment after the session does: look twice
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), mxoQ, ^{ @autoreleasepool { mxoSpeakerTick(); } });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), mxoQ, ^{ @autoreleasepool { mxoSpeakerTick(); } });
}
static void mxOutputsInstall(const MXImage *im) {
    static dispatch_queue_t q;
    q = dispatch_queue_create("mixer.audio.outputs", DISPATCH_QUEUE_SERIAL);
    // the speaker's own volume and whether it is in use (Output Volume module); works with or without the rules
    static int volTok, chk;
    notify_register_dispatch(SPKVOL, &volTok, q, ^(int t) { mxoReadVolume(t); });
    uint64_t v0 = 0;
    notify_register_check(SPKVOL, &chk);
    notify_get_state(chk, &v0);
    if (v0) dispatch_sync(q, ^{ mxoReadVolume(chk); });
    mxoQ = q;
    mxoTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q); // static: releasing a resumed source cancels it
    mxoSetTickRate(NO);
    dispatch_source_set_event_handler(mxoTimer, ^{ @autoreleasepool { mxoSpeakerTick(); } });
    dispatch_resume(mxoTimer);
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
    mxoLoad(NO);
    static int tok;
    notify_register_dispatch(OUTNOTE, &tok, q, ^(int t) { @autoreleasepool { mxoLoad(YES); } });
    NSError *err = nil;
    BOOL wrote = [[@"1" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:@OUTREADY options:0 error:&err];
    blog(@"OUTPUTS on (live move %@)%@", mxoUpdate ? @"found" : @"NOT found",
         wrote && access(OUTREADY, F_OK) == 0 ? @"" : [NSString stringWithFormat:@", ready file NOT written: %@", err.localizedDescription ?: @"gone after writing"]);
}
