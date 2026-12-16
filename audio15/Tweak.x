// MixerAudio15, for iOS 15 and 16, loaded into mediaserverd. Hooks CMSUtility_ShouldInterrupt
// (interruptor, victim, flag), logs each call, and answers "don't interrupt" for media -> media
// between different apps, the same rule as MixerAudio on iOS 17. Everything else keeps iOS's answer.
// also writes sessions.plist (media sessions) for Mixer.
// per-app volume. iOS 15 and 16 have no MXDuckingSource API, so MixerAudio15 sends the session the same
// "Duck"/"Unduck" interruption commands mediaserverd's own ducking sends (CMSUtility_PostInterruptionCommandNotification),
// at the level in volumes.plist (Mixer writes it next to sessions.plist). vol.off = no volume.
// Switches in the log folder: mix.off = log only (no mixing), list.off = no session list, mixer-audio.off = don't hook at all.
// Mixer's mixing whitelist/blacklist (mixfilter.plist).
#import <Foundation/Foundation.h>
#import "../MXLog.h"
#import <dlfcn.h>
#import "../MXFind.h"
#import <ptrauth.h>
#import <sys/sysctl.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#import <notify.h>
#import <errno.h>

@interface MXCoreSession : NSObject
@end

static NSString *logDir;
static dispatch_queue_t logq;

static void plog(NSString *fmt, ...) {
    if (!logDir) return;
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSDate *now = NSDate.date;
    dispatch_async(logq, ^{
        static NSDateFormatter *df;
        if (!df) { df = [NSDateFormatter new]; df.dateFormat = @"HH:mm:ss.SSS"; }
        NSString *path = [logDir stringByAppendingPathComponent:@"mixer-audio.log"];
        NSString *line = [NSString stringWithFormat:@"%@ [%d] %@", [df stringFromDate:now], getpid(), s];
        mxLogAppend(path.UTF8String, line.UTF8String, 256 * 1024);
    });
}

static NSString *str(id o, const char *sel) {
    SEL s = sel_registerName(sel);
    if (!o || ![o respondsToSelector:s]) return @"?";
    @try {
        id v = ((id (*)(id, SEL))objc_msgSend)(o, s);
        return v ? [v description] : @"-";
    } @catch (NSException *e) { return @"!"; }
}

static NSString *describe(id s) {
    if (!s) return @"(null)";
    int pid = -1;
    SEL ps = sel_registerName("clientPID");
    @try { if ([s respondsToSelector:ps]) pid = [((id (*)(id, SEL))objc_msgSend)(s, ps) intValue]; } @catch (NSException *e) {}
    return [NSString stringWithFormat:@"%@ pid %d %@/%@ <%@>", str(s, "displayID"), pid, str(s, "audioCategory"), str(s, "audioMode"), NSStringFromClass([s class])];
}

// YES only when the method exists and returns YES (iOS 15 lacks hasPhoneCallBehavior/isAirPlayReceiverSession)
static BOOL flagOf(id o, const char *sel) {
    SEL s = sel_registerName(sel);
    if (!o || ![o respondsToSelector:s]) return NO;
    @try { return ((BOOL (*)(id, SEL))objc_msgSend)(o, s); } @catch (NSException *e) { return NO; }
}

static int pidOf(id o) {
    SEL s = sel_registerName("clientPID");
    if (!o || ![o respondsToSelector:s]) return -1;
    @try { return [((id (*)(id, SEL))objc_msgSend)(o, s) intValue]; } @catch (NSException *e) { return -1; }
}

static BOOL isMedia(id s) {
    static NSSet *cats;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cats = [NSSet setWithObjects:@"MediaPlayback", @"MediaPlaybackNoSpeaker", @"Audio/Video",
                @"SoloAmbientSound", @"AmbientSound", nil];
    });
    NSString *c = str(s, "audioCategory");
    return [cats containsObject:c] && !flagOf(s, "isTheAssistant") && !flagOf(s, "hasPhoneCallBehavior") &&
           !flagOf(s, "isAirPlayReceiverSession") && !flagOf(s, "isSharePlayCallSession");
}


// ---- Mixing lists ----
// Mixer's Whitelisted/Blacklisted Apps and Web Audio settings, written as mixfilter.plist next to
// sessions.plist; same rules as MixerAudio on iOS 17: a blacklisted app on either side interrupts as usual, and
// with a whitelist, a pair mixes only if one of the two is on it. Web audio counts as com.goldenappleguy.mixer.webaudio.
static NSDictionary *mixFilter(void) {
    static NSDictionary *filter;
    static NSTimeInterval readAt;
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    @synchronized(lock) {
        NSTimeInterval now = NSDate.date.timeIntervalSince1970;
        if (filter && now - readAt < 1) return filter;
        readAt = now;
        NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:[logDir stringByAppendingPathComponent:@"mixfilter.plist"]];
        id w = raw[@"Whitelist"], b = raw[@"Blacklist"], web = raw[@"WebAudio"], mix = raw[@"Mixing"], svc = raw[@"ServiceApps"];
        NSDictionary *next = @{
            @"Mixing": @(![mix respondsToSelector:@selector(boolValue)] || [mix boolValue]),
            @"Whitelist": [w isKindOfClass:NSArray.class] ? w : @[],
            @"Blacklist": [b isKindOfClass:NSArray.class] ? b : @[],
            @"WebAudio": @([web respondsToSelector:@selector(integerValue)] ? MAX(0, MIN(2, [web integerValue])) : 0),
            @"ServiceApps": [svc isKindOfClass:NSDictionary.class] ? svc : @{},
        };
        if (![next isEqualToDictionary:filter])
            plog(@"FILTER loaded mixing=%@ W=%lu B=%lu web=%@", next[@"Mixing"], (unsigned long)[next[@"Whitelist"] count], (unsigned long)[next[@"Blacklist"] count], next[@"WebAudio"]);
        filter = next;
        return filter;
    }
}
static BOOL filterHas(NSString *bundle, NSString *list, NSInteger webMode) {
    if (!bundle) return NO;
    NSDictionary *f = mixFilter();
    if ([bundle isEqualToString:@"com.goldenappleguy.mixer.webaudio"]) return [f[@"WebAudio"] integerValue] == webMode;
    return [f[list] containsObject:bundle];
}
static BOOL filterAllows(NSString *a, NSString *b) {
    NSNumber *on = mixFilter()[@"Mixing"];
    if (on && !on.boolValue) return NO; // Settings > Enable Audio Mixing off
    if (filterHas(a, @"Blacklist", 2) || filterHas(b, @"Blacklist", 2)) return NO;
    if ([mixFilter()[@"Whitelist"] count] && !(filterHas(a, @"Whitelist", 1) || filterHas(b, @"Whitelist", 1))) return NO;
    return YES;
}

static NSString *mixID(id s) {
    NSString *d = str(s, "displayID");
    // Apple's MediaPlayer service plays for apps with a MusicKit queue player (Apple Music Classical)
    BOOL service = [d isEqualToString:@"com.apple.MediaPlayer.RemotePlayerService"];
    if (![d isEqualToString:@"com.apple.WebKit.GPU"] && !service) return d;
    SEL hs = sel_registerName("hostProcessAttribution");
    @try {
        id list = [s respondsToSelector:hs] ? ((id (*)(id, SEL))objc_msgSend)(s, hs) : nil;
        if ([list isKindOfClass:NSArray.class])
            for (id x in list)
                if ([x isKindOfClass:NSDictionary.class] && [x[@"BundleID"] isKindOfClass:NSString.class]) {
                    NSString *h = x[@"BundleID"];
                    if (![h isEqualToString:@"com.apple.SafariViewService"]) return h;
                }
    } @catch (NSException *e) {}
    if (service) {
        // no host from iOS: SpringBoard's map of service pid -> app, from MediaRemote
        NSString *app = mixFilter()[@"ServiceApps"][[NSString stringWithFormat:@"%d", pidOf(s)]];
        return [app isKindOfClass:NSString.class] && app.length ? app : d;
    }
    return @"com.goldenappleguy.mixer.webaudio";
}

static int (*orig_should)(void *, void *, uint64_t);
static int mx_should(void *in, void *victim, uint64_t flag) {
    int r = orig_should(in, victim, flag);
    if (!r || !in || !victim) return r; // iOS already lets both play: nothing to decide, nothing to log
    @try {
        @autoreleasepool {
            id a = (__bridge id)in, b = (__bridge id)victim;
            int pa = pidOf(a), pb = pidOf(b);
            BOOL mediaPair = !(flag & 0xffffffff) && pa > 0 && pb > 0 && pa != pb && isMedia(a) && isMedia(b);
            BOOL mixOff = access([logDir stringByAppendingPathComponent:@"mix.off"].UTF8String, F_OK) == 0;
            BOOL listed = mediaPair && !filterAllows(mixID(a), mixID(b));
            BOOL block = mediaPair && !mixOff && !listed;
            plog(@"%@ %@ -> %@ flag %llu", block ? @"MIX" : listed ? @"interrupt (list)" : mediaPair ? @"interrupt (mix.off)" : @"interrupt", describe(a), describe(b), flag);
            return block ? 0 : r;
        }
    } @catch (NSException *e) {}
    return r;
}

// ---- Session list ----
// iOS 15 has no copyMXCoreSessionList, so media sessions are collected from the start/stop hooks below
// and written as sessions.plist (same rows as MixerAudio's on iOS 17) for Mixer in SpringBoard.
static NSHashTable *trackedSessions;
static NSObject *trackLock;
static dispatch_queue_t listq;
static NSData *lastListData;
static BOOL listPending;

#define blog plog
#define MIXDIR "/var/mobile/Library/Caches/com.apple.mediaserverd/"
#import "../audio/Boost.h"

// The equalizer (Boost.h runs it in the output stage, as on iOS 17). SpringBoard writes eq.plist here and posts
// its notification; eq.ready tells SpringBoard the output stage is in; eq.off = kill switch.
static BOOL mxEQOffSwitch(void) { return access([logDir stringByAppendingPathComponent:@"eq.off"].UTF8String, F_OK) == 0; }
static void mxEQLoad14(void) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:[logDir stringByAppendingPathComponent:@"eq.plist"]];
    float gains[3][MXEQ_BANDS] = {{0}}, pre[3] = {0};
    NSArray *curves = [d[@"curves"] isKindOfClass:NSArray.class] ? d[@"curves"] : @[];
    for (NSUInteger c = 0; c < 3 && c < curves.count; c++) {
        NSDictionary *cv = [curves[c] isKindOfClass:NSDictionary.class] ? curves[c] : nil;
        NSArray *g = [cv[@"gains"] isKindOfClass:NSArray.class] ? cv[@"gains"] : nil;
        for (NSUInteger b = 0; b < MXEQ_BANDS && b < g.count; b++)
            if ([g[b] respondsToSelector:@selector(floatValue)]) gains[c][b] = [g[b] floatValue];
        if ([cv[@"pre"] respondsToSelector:@selector(floatValue)]) pre[c] = [cv[@"pre"] floatValue];
    }
    BOOL on = [d[@"on"] respondsToSelector:@selector(boolValue)] && [d[@"on"] boolValue] && !mxEQOffSwitch();
    uint32_t route = [d[@"route"] respondsToSelector:@selector(unsignedIntValue)] ? MIN(2u, [d[@"route"] unsignedIntValue]) : 2;
    mxEQSetParams(on, route, gains, pre);
    static int lastOn = -1; static uint32_t lastRoute = 99;
    if (lastOn != on || lastRoute != route) {
        lastOn = on; lastRoute = route;
        plog(@"EQ %@, output class %u", on ? @"on" : @"off", route);
    }
}
static void mxEQStart14(void) {
    NSString *ready = [logDir stringByAppendingPathComponent:@"eq.ready"];
    unlink(ready.UTF8String);
    if (!mxbInstalled || mxEQOffSwitch()) return;
    mxEQLoad14();
    int tok;
    notify_register_dispatch("com.goldenappleguy.mixer.audio.eq", &tok, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(int t) {
        @autoreleasepool { @try { mxEQLoad14(); } @catch (NSException *e) {} }
    });
    [[@"1" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:ready options:0 error:nil];
    plog(@"EQ ready");
}
#define switchOnDebug (access(MIXDIR "boost.debug", F_OK) == 0)

// ---- Per-app volume ----
// (session, command, interruptor name, status, quiet volume, volume change duration, reason[, interruptor
// bundle ID: iOS 16 and later]). Unused ones are NULL; the iOS 16 one is passed as NULL too, which iOS 15 ignores.
typedef int (*PostCmdFn)(void *session, int cmd, CFStringRef client, CFTypeRef status, CFNumberRef duckVolume,
                         CFNumberRef fadeDuration, CFTypeRef reason, CFTypeRef interruptorBundleID);
static PostCmdFn postCmd; // CMSUtility_PostInterruptionCommandNotification: 2 = Duck, 3 = Unduck
static NSMapTable *duckedLevel; // weak session -> NSNumber level we last sent
static NSMapTable *duckedPlaying; // weak session -> NSNumber playing when we last sent
static NSDictionary *volumes;
static NSDate *lastReapply;
// The levels Mixer holds, readable from any thread: iOS 15 has no ducking source, so mediaserverd doesn't know the duck
// is Mixer's. When it re-evaluates ducking (a new audio queue at a track change, a buffering restart...) it sends the
// app an Unduck, and the app jumps to full volume until Mixer ducks it again. mx_post turns those into Mixer's level.
static NSMapTable *heldLevel; // weak session -> NSNumber
static NSObject *heldLock;
static PostCmdFn orig_post;
static int mx_post(void *session, int cmd, CFStringRef client, CFTypeRef status, CFNumberRef duckVolume,
                   CFNumberRef fadeDuration, CFTypeRef reason, CFTypeRef interruptorBundleID) {
    if (session && (cmd == 2 || cmd == 3) && heldLock) {
        @try {
            NSNumber *held;
            @synchronized(heldLock) { held = [heldLevel objectForKey:(__bridge id)session]; }
            if (held) {
                float mine = held.floatValue, theirs = 1.0f, level = mine;
                if (cmd == 2 && duckVolume) { CFNumberGetValue(duckVolume, kCFNumberFloat32Type, &theirs); level = mine * theirs; }
                Dl_info di = {0};
                dladdr(__builtin_return_address(0), &di);
                plog(@"VOL %@ from iOS (%s) for %@: sent as Duck %.2f (Mixer %.2f)", cmd == 3 ? @"Unduck" : [NSString stringWithFormat:@"Duck %.2f", theirs],
                     di.dli_sname ?: "?", describe((__bridge id)session), level, mine);
                CFNumberRef vn = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &level);
                int r = orig_post(session, 2, client, status, vn, fadeDuration, reason, interruptorBundleID);
                CFRelease(vn);
                return r;
            }
        } @catch (NSException *e) {}
    }
    return orig_post(session, cmd, client, status, duckVolume, fadeDuration, reason, interruptorBundleID);
}
static void setHeld(id s, NSNumber *level) {
    if (!heldLock) return;
    @synchronized(heldLock) { if (level) [heldLevel setObject:level forKey:s]; else [heldLevel removeObjectForKey:s]; }
}

static void loadVolumes(void) {
    volumes = [NSDictionary dictionaryWithContentsOfFile:[logDir stringByAppendingPathComponent:@"volumes.plist"]] ?: @{};
}

static void setSessionFloat(id s, const char *sel, float v) {
    SEL x = sel_registerName(sel);
    if ([s respondsToSelector:x]) ((void (*)(id, SEL, float))objc_msgSend)(s, x, v);
}
static void setSessionBool(id s, const char *sel, BOOL v) {
    SEL x = sel_registerName(sel);
    if ([s respondsToSelector:x]) ((void (*)(id, SEL, BOOL))objc_msgSend)(s, x, v);
}

// target 1 = full volume. force = send even when the level is unchanged (playback restarted, periodic reapply)
static void applyVolume(id s, float target, BOOL playing, BOOL force) {
    if (!postCmd || !duckedLevel) return;
    NSNumber *had = [duckedLevel objectForKey:s];
    BOOL wasPlaying = [[duckedPlaying objectForKey:s] boolValue];
    if (fabsf(target - 1.0f) >= 0.005f) { // below 100% quieter, above it boosted
        if (target < 0) target = 0;
        [duckedPlaying setObject:@(playing) forKey:s]; // also when nothing is sent, or a resume after a pause goes unseen
        if (had && fabsf(had.floatValue - target) < 0.005f && !force && !(playing && !wasPlaying)) return;
        float fade = had ? 0.1f : 0.15f;
        CFNumberRef vn = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &target);
        CFNumberRef fn = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &fade);
        NSString *client = str(s, "clientName");
        int r = postCmd((__bridge void *)s, 2, (__bridge CFStringRef)client, NULL, vn, fn, NULL, NULL);
        CFRelease(vn); CFRelease(fn);
        setSessionBool(s, "setIsDucked:", YES);
        setSessionFloat(s, "setAudioQueueFadeDuration:", fade);
        setSessionFloat(s, "setAudioQueueDuckVolume:", target);
        if (!had || fabsf(had.floatValue - target) >= 0.005f || (playing && !wasPlaying))
            plog(@"VOL duck %@ -> %.2f (r %d)", describe(s), target, r);
        [duckedLevel setObject:@(target) forKey:s];
        [duckedPlaying setObject:@(playing) forKey:s];
        setHeld(s, @(target));
    } else if (had) {
        setHeld(s, nil); // before the Unduck below, so it passes through
        float fade = 0.15f;
        CFNumberRef fn = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &fade);
        NSString *client = str(s, "clientName");
        int r = postCmd((__bridge void *)s, 3, (__bridge CFStringRef)client, NULL, NULL, fn, NULL, NULL);
        CFRelease(fn);
        setSessionBool(s, "setIsDucked:", NO);
        setSessionFloat(s, "setAudioQueueDuckVolume:", 1.0f);
        plog(@"VOL unduck %@ (r %d)", describe(s), r);
        [duckedLevel removeObjectForKey:s];
        [duckedPlaying removeObjectForKey:s];
    } else {
        [duckedPlaying setObject:@(playing) forKey:s];
    }
}

static void writeSessionList(void) {
    NSArray *all;
    @synchronized(trackLock) { all = trackedSessions.allObjects; }
    NSMutableArray *out = [NSMutableArray array];
    MXBoostSettings bs = mxBoostSettings([logDir stringByAppendingPathComponent:@"boost.plist"]);
    BOOL anyBoost = NO;
    BOOL volOn = postCmd && access([logDir stringByAppendingPathComponent:@"vol.off"].UTF8String, F_OK) != 0;
    BOOL reapply = !lastReapply || -lastReapply.timeIntervalSinceNow > 10; // the app or iOS may have unducked it
    if (reapply) lastReapply = NSDate.date;
    for (id s in all) {
        @try {
            if (!isMedia(s)) continue;
            NSString *d = str(s, "displayID");
            if (!d.length || [d isEqualToString:@"?"] || [d isEqualToString:@"-"]) continue;
            int pid = pidOf(s);
            if (pid <= 0 || (kill(pid, 0) != 0 && errno != EPERM)) continue; // EPERM = alive, just not ours
            mxWatchExit(pid, listq, ^{ @try { writeSessionList(); } @catch (NSException *e) {} }); // the app quitting drops its row
            BOOL playing = flagOf(s, "isPlaying");
            NSMutableDictionary *row = [@{@"displayID": d, @"name": str(s, "clientName"), @"pid": @(pid),
                                          @"playing": @(playing ? 1 : 0), @"category": str(s, "audioCategory"),
                                          @"volume": @1.0} mutableCopy];
            SEL st = sel_registerName("interruptionStyle");
            if ([s respondsToSelector:st]) {
                int style = ((int (*)(id, SEL))objc_msgSend)(s, st);
                row[@"mixes"] = @(!(style == 1 || style == 4 || style == 8));
            }
            if ([d isEqualToString:@"com.apple.WebKit.GPU"] || [d isEqualToString:@"com.apple.MediaPlayer.RemotePlayerService"]) {
                SEL hs = sel_registerName("hostProcessAttribution");
                id list = [s respondsToSelector:hs] ? ((id (*)(id, SEL))objc_msgSend)(s, hs) : nil;
                if ([list isKindOfClass:NSArray.class])
                    for (id x in list) if ([x isKindOfClass:NSDictionary.class] && [x[@"BundleID"] isKindOfClass:NSString.class]) { row[@"host"] = x[@"BundleID"]; break; }
            }
            NSNumber *v = (row[@"host"] ? volumes[row[@"host"]] : nil) ?: volumes[d];
            float app = volOn && [v isKindOfClass:NSNumber.class] ? fminf(fmaxf(v.floatValue, 0.0f), 4.0f) : 1.0f;
            float target = app;
            if (!mxBoostReady()) target = fminf(target, 1.0f); // nothing could limit it
            if (target > 1.001f) anyBoost = YES;
            @try { applyVolume(s, target, playing, reapply && playing); } @catch (NSException *e) { plog(@"VOL exception %@", e.name); }
            row[@"volume"] = @(target); // what plays: capped at 100% while no output is limited
            if (target < app - 0.001f) row[@"capped"] = @YES;
            [out addObject:row];
        } @catch (NSException *e) {}
    }
    mxBoostSetState(anyBoost && bs.limit, switchOnDebug, bs.limit, bs.releaseMs, bs.ceilingDB, bs.holdMs, bs.loudness);
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:out format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    if (!data || [data isEqualToData:lastListData]) return;
    lastListData = data;
    [data writeToFile:[logDir stringByAppendingPathComponent:@"sessions.plist"] atomically:YES];
    notify_post("com.goldenappleguy.mixer.audio.sessions");
    static NSUInteger lastCount = NSUIntegerMax;
    if (out.count != lastCount) { lastCount = out.count; plog(@"session list: %lu media sessions", (unsigned long)out.count); }
}

static void trackAndKick(id s, BOOL keep) {
    if (!s || !trackedSessions) return;
    @synchronized(trackLock) { if (keep) [trackedSessions addObject:s]; }
    dispatch_async(listq, ^{
        if (listPending) return;
        listPending = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC), listq, ^{
            listPending = NO;
            @autoreleasepool { @try { writeSessionList(); } @catch (NSException *e) {} }
        });
    });
}

%group SessionList
%hook MXCoreSession
- (void)setIsPlaying:(BOOL)p {
    %orig;
    @try {
        trackAndKick(self, YES);
    } @catch (NSException *e) {
    }
}
- (void)setIsActive:(BOOL)a {
    %orig;
    @try {
        trackAndKick(self, YES);
    } @catch (NSException *e) {
    }
}
- (void)setCurrentlyControllingFlags:(unsigned int)f {
    %orig;
    @try {
        trackAndKick(self, YES);
    } @catch (NSException *e) {
    }
}
%end
%end

%ctor {
    @autoreleasepool {
        if (!mxInAudioDaemon() || mxAudioGeneration() != 15) return; // iOS 14: MixerAudio14, iOS 17+: MixerAudio
        // loaded here: SpringBoard compares this with the running audio daemon (audio started without Mixer = restart it)
        { static int pidTok; if (notify_register_check("com.goldenappleguy.mixer.audio.pid", &pidTok) == NOTIFY_STATUS_OK) { notify_set_state(pidTok, (uint64_t)getpid()); notify_post("com.goldenappleguy.mixer.audio.pid"); } }
        logq = dispatch_queue_create("mixer.audio.log", DISPATCH_QUEUE_SERIAL);
        for (NSString *d in @[@"/var/mobile/Library/Caches/com.apple.mediaserverd", @"/private/var/tmp"]) {
            if ([@"x" writeToFile:[d stringByAppendingPathComponent:@"mixer-audio.writetest"] atomically:NO encoding:NSUTF8StringEncoding error:nil]) { logDir = d; break; }
        }
        if (!logDir) return; // nowhere to log or guard: stay out
        char build[32] = {0};
        size_t len = sizeof build - 1;
        sysctlbyname("kern.osversion", build, &len, NULL, 0);
        plog(@"MixerAudio15 loaded in %s, build %s, log dir %@", getprogname(), build, logDir);
        if (access([logDir stringByAppendingPathComponent:@"mixer-audio.off"].UTF8String, F_OK) == 0) { plog(@"off switch present"); return; }
        Class c = objc_getClass("MXCoreSession");
        NSMutableArray *have = [NSMutableArray array];
        for (NSString *sel in @[@"mixesWithEveryone", @"interruptionStyle", @"setCurrentlyControllingFlags:", @"setAllowedToBeNowPlayingApp:", @"setIsPlaying:", @"setIsActive:", @"hostProcessAttribution", @"isPiPPossible", @"displayID", @"clientPID", @"audioCategory", @"audioMode", @"isPlaying", @"isActive"])
            [have addObject:[NSString stringWithFormat:@"%@=%d", sel, c ? [c instancesRespondToSelector:NSSelectorFromString(sel)] : 0]];
        plog(@"MXCoreSession %@: %@", c ? @"present" : @"MISSING", [have componentsJoinedByString:@" "]);
        MXImage im;
        if (!mxMediaExperience(&im, NULL)) { plog(@"MediaExperience not readable: not hooking"); return; }
        void *fn = mxFindShouldInterrupt(&im);
        void *pf = mxFindPostCommand(&im);
        free((void *)im.starts);
        if (!fn) { plog(@"CMSUtility_ShouldInterrupt not found: not hooking"); return; }
        MSHookFunction(mxSign(fn), (void *)mx_should, (void **)&orig_should);
        mxBoostInstall(false);
        mxEQStart14();
        if (c && access([logDir stringByAppendingPathComponent:@"list.off"].UTF8String, F_OK) != 0) {
            trackedSessions = [NSHashTable weakObjectsHashTable];
            trackLock = [NSObject new];
            listq = dispatch_queue_create("mixer.audio.list", DISPATCH_QUEUE_SERIAL);
            %init(SessionList);
            plog(@"session list on: %@/sessions.plist", logDir);
            if (access([logDir stringByAppendingPathComponent:@"vol.off"].UTF8String, F_OK) == 0) plog(@"volume off (vol.off)");
            else if (!pf) plog(@"volume: CMSUtility_PostInterruptionCommandNotification not found, volume off");
            else {
                postCmd = (PostCmdFn)mxSign(pf);
                // iOS's own Duck/Unduck for a session Mixer holds below or above 100% keeps Mixer's level
                if (access([logDir stringByAppendingPathComponent:@"keepduck.off"].UTF8String, F_OK) != 0) {
                    heldLevel = [NSMapTable weakToStrongObjectsMapTable];
                    heldLock = [NSObject new];
                    MSHookFunction((void *)postCmd, (void *)mx_post, (void **)&orig_post);
                    if (orig_post) postCmd = orig_post; // Mixer's own commands go straight through
                    else heldLock = nil;
                    plog(@"volume: iOS Duck/Unduck for held sessions keeps Mixer's level %@", orig_post ? @"on" : @"FAILED");
                }
                duckedLevel = [NSMapTable weakToStrongObjectsMapTable];
                duckedPlaying = [NSMapTable weakToStrongObjectsMapTable];
                dispatch_sync(listq, ^{ loadVolumes(); });
                int tok;
                notify_register_dispatch("com.goldenappleguy.mixer.audio.volumes", &tok, listq, ^(int t) {
                    @autoreleasepool { @try { loadVolumes(); writeSessionList(); } @catch (NSException *e) {} }
                });
                plog(@"volume on: %@/volumes.plist", logDir);
            }
            // no timer: the session hooks, volume changes and apps quitting (mxWatchExit) drive the list
        }
        plog(@"hooked CMSUtility_ShouldInterrupt (mixing %@)", access([logDir stringByAppendingPathComponent:@"mix.off"].UTF8String, F_OK) == 0 ? @"off: log only" : @"on");
    }
}
