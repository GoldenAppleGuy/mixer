// MixerAudio14, for iOS 14, loaded into mediaserverd. The iOS 14 port of MixerAudio15.
// iOS 14 keeps audio sessions as CMSession CF objects (no MXCoreSession methods), so everything goes through
// MediaExperience's own internal functions, found at startup (MXFind.h): the hooked ones and the volume command
// by what they reference, the getters by name in the shared cache's local symbols. Any one missing = that part
// stays off:
//   CMSUtility_ShouldInterrupt (hooked): media -> media between different apps = "don't interrupt" (mixing)
//   cmsSetIsPlaying (hooked): collects sessions for sessions.plist (Mixer's app list and mixer)
//   CMSUtility_Get* / SessionMixesWithOthers (called): field getters
//   CMSUtility_PostInterruptionCommandNotification (called): Duck (2) / Unduck (3) = per-app volume
// Switches in the log folder: mix.off, list.off, vol.off, mixer-audio.off.
#import <Foundation/Foundation.h>
#import "../MXLog.h"
#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#import <sys/sysctl.h>
#import <substrate.h>
#import <notify.h>
#import <errno.h>
#import <math.h>
#import "../MXFind.h"

extern const void *_dyld_get_shared_cache_range(size_t *length);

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

static BOOL switchOn(NSString *name) { return access([logDir stringByAppendingPathComponent:name].UTF8String, F_OK) == 0; }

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

// ---- MediaExperience internals ----
typedef CFTypeRef (*GetObjFn)(void *s);
typedef int (*GetIntFn)(void *s);
typedef int (*PostCmdFn)(void *s, int cmd, CFStringRef client, CFTypeRef unk, CFNumberRef duckVolume, CFNumberRef fade);
static GetObjFn getDisplayID, getCategory, getClientName;
static GetIntFn getPID, getIsPlaying, getMixes;
static PostCmdFn postCmd;
static CFTypeID (*sessionTypeID)(void);

// The iOS 14 getters (tiny functions with no strings) by name, from the shared cache's local symbol table
static BOOL findGetters(const MXImage *im) {
    size_t size = 0;
    const uint8_t *cache = (const uint8_t *)_dyld_get_shared_cache_range(&size);
    if (!cache || im->base < cache || im->base >= cache + size) { plog(@"getters: MediaExperience isn't in the shared cache"); return NO; }
#if __arm64e__
    const char *path = "/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e";
#else
    const char *path = "/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64";
#endif
    const char *names[] = {"CMSUtility_GetDisplayID", "CMSUtility_GetClientPID", "CMSUtility_GetAudioCategory",
                           "CMSUtility_GetClientName", "CMSUtility_GetIsPlaying", "CMSUtility_SessionMixesWithOthers"};
    uint64_t at[6];
    if (!mxLocalSymbols(path, (uint64_t)(im->base - cache), names, 6, at)) { plog(@"getters: local symbols not readable (%s)", path); return NO; }
    void *fn[6];
    for (int i = 0; i < 6; i++) {
        uintptr_t p = at[i] ? (uintptr_t)(at[i] + im->slide) : 0;
        if (!p || p < im->text || p >= im->text + im->textSize) { plog(@"getters: %s not found", names[i]); return NO; }
        fn[i] = mxSign((void *)p);
    }
    getDisplayID = (GetObjFn)fn[0]; getPID = (GetIntFn)fn[1]; getCategory = (GetObjFn)fn[2];
    getClientName = (GetObjFn)fn[3]; getIsPlaying = (GetIntFn)fn[4]; getMixes = (GetIntFn)fn[5];
    return YES;
}

static NSString *sDisplayID(void *s) { CFTypeRef v = s ? getDisplayID(s) : NULL; return v && CFGetTypeID(v) == CFStringGetTypeID() ? (__bridge NSString *)v : nil; }
static NSString *sCategory(void *s) { CFTypeRef v = s ? getCategory(s) : NULL; return v && CFGetTypeID(v) == CFStringGetTypeID() ? (__bridge NSString *)v : @""; }
static NSString *sClientName(void *s) { CFTypeRef v = s ? getClientName(s) : NULL; return v && CFGetTypeID(v) == CFStringGetTypeID() ? (__bridge NSString *)v : @""; }
static int sPID(void *s) { return s ? getPID(s) : -1; }

static NSString *describe(void *s) {
    if (!s) return @"(null)";
    return [NSString stringWithFormat:@"%@ pid %d %@", sDisplayID(s) ?: @"?", sPID(s), sCategory(s)];
}

static BOOL isMedia(void *s) {
    static NSSet *cats;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cats = [NSSet setWithObjects:@"MediaPlayback", @"MediaPlaybackNoSpeaker", @"Audio/Video",
                @"SoloAmbientSound", @"AmbientSound", nil];
    });
    if (![cats containsObject:sCategory(s)]) return NO;
    NSString *d = sDisplayID(s).lowercaseString;
    // iOS 14 has no "is the assistant" getter: keep Siri out by name so it still pauses/ducks media
    return d.length && ![d containsString:@"assistant"] && ![d containsString:@"siri"];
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
        id w = raw[@"Whitelist"], b = raw[@"Blacklist"], web = raw[@"WebAudio"], mix = raw[@"Mixing"];
        NSDictionary *next = @{
            @"Mixing": @(![mix respondsToSelector:@selector(boolValue)] || [mix boolValue]),
            @"Whitelist": [w isKindOfClass:NSArray.class] ? w : @[],
            @"Blacklist": [b isKindOfClass:NSArray.class] ? b : @[],
            @"WebAudio": @([web respondsToSelector:@selector(integerValue)] ? MAX(0, MIN(2, [web integerValue])) : 0),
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

static NSString *mixID(void *s) {
    NSString *d = sDisplayID(s);
    return [d containsString:@"WebKit"] ? @"com.goldenappleguy.mixer.webaudio" : d;
}

// ---- Mixing ----
static int (*orig_should)(void *, void *, int);
static int mx_should(void *in, void *victim, int flag) {
    int r = orig_should(in, victim, flag);
    if (!r || !in || !victim) return r;
    @try {
        @autoreleasepool {
            int pa = sPID(in), pb = sPID(victim);
            BOOL mediaPair = !flag && pa > 0 && pb > 0 && pa != pb && isMedia(in) && isMedia(victim);
            BOOL listed = mediaPair && !filterAllows(mixID(in), mixID(victim));
            BOOL block = mediaPair && !switchOn(@"mix.off") && !listed;
            plog(@"%@ %@ -> %@ flag %d", block ? @"MIX" : listed ? @"interrupt (list)" : mediaPair ? @"interrupt (mix.off)" : @"interrupt", describe(in), describe(victim), flag);
            return block ? 0 : r;
        }
    } @catch (NSException *e) {}
    return r;
}

// ---- Session list + volume (all on listq) ----
static dispatch_queue_t listq;
static NSMutableArray<NSValue *> *tracked; // CFRetained CMSession pointers
static NSMutableDictionary<NSValue *, NSNumber *> *duckedLevel, *duckedPlaying;
static NSDictionary *volumes;
static NSDate *lastReapply;
static NSData *lastListData;
// The levels Mixer holds, readable from any thread. mediaserverd doesn't know a duck is Mixer's: when it re-evaluates
// ducking it sends the app an Unduck mid-playback (seen on iOS 15 every few minutes, app solo) and the app jumps to
// full volume until Mixer ducks it again. mx_post turns iOS's Duck/Unduck for a held session into Mixer's level.
static NSMutableDictionary<NSValue *, NSNumber *> *heldLevel;
static NSObject *heldLock;
static PostCmdFn orig_post;
static int mx_post(void *session, int cmd, CFStringRef client, CFTypeRef status, CFNumberRef duckVolume, CFNumberRef fadeDuration) {
    if (session && (cmd == 2 || cmd == 3) && heldLock) {
        @try {
            NSNumber *held;
            @synchronized(heldLock) { held = heldLevel[[NSValue valueWithPointer:session]]; }
            if (held) {
                float mine = held.floatValue, theirs = 1.0f, level = mine;
                if (cmd == 2 && duckVolume) { CFNumberGetValue(duckVolume, kCFNumberFloat32Type, &theirs); level = mine * theirs; }
                plog(@"VOL %@ from iOS for %@: sent as Duck %.2f (Mixer %.2f)", cmd == 3 ? @"Unduck" : [NSString stringWithFormat:@"Duck %.2f", theirs],
                     describe(session), level, mine);
                CFNumberRef vn = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &level);
                int r = orig_post(session, 2, client, status, vn, fadeDuration);
                CFRelease(vn);
                return r;
            }
        } @catch (NSException *e) {}
    }
    return orig_post(session, cmd, client, status, duckVolume, fadeDuration);
}
static void setHeld(NSValue *key, NSNumber *level) {
    if (!heldLock) return;
    @synchronized(heldLock) { heldLevel[key] = level; }
}
static BOOL listPending;

static void loadVolumes(void) {
    volumes = [NSDictionary dictionaryWithContentsOfFile:[logDir stringByAppendingPathComponent:@"volumes.plist"]] ?: @{};
}

static void applyVolume(void *s, NSValue *key, float target, BOOL playing, BOOL force) {
    if (!postCmd) return;
    NSNumber *had = duckedLevel[key];
    BOOL wasPlaying = duckedPlaying[key].boolValue;
    CFStringRef client = (__bridge CFStringRef)sClientName(s);
    if (fabsf(target - 1.0f) >= 0.005f) { // below 100% quieter, above it boosted
        if (target < 0) target = 0;
        BOOL changed = !had || fabsf(had.floatValue - target) >= 0.005f || (playing && !wasPlaying);
        duckedPlaying[key] = @(playing); // also when nothing is sent, or a resume after a pause goes unseen
        if (!changed && !force) return;
        float fade = had ? 0.1f : 0.15f;
        CFNumberRef vn = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &target);
        CFNumberRef fn = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &fade);
        int r = postCmd(s, 2, client, NULL, vn, fn);
        CFRelease(vn); CFRelease(fn);
        if (changed) plog(@"VOL duck %@ -> %.2f (r %d)", describe(s), target, r);
        duckedLevel[key] = @(target);
        setHeld(key, @(target));
    } else if (had) {
        setHeld(key, nil); // before the Unduck below, so it passes through
        float fade = 0.15f;
        CFNumberRef fn = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &fade);
        int r = postCmd(s, 3, client, NULL, NULL, fn);
        CFRelease(fn);
        plog(@"VOL unduck %@ (r %d)", describe(s), r);
        [duckedLevel removeObjectForKey:key];
    }
    duckedPlaying[key] = @(playing);
}

static void kick(void);
static void writeSessionList(void) {
    BOOL volOn = postCmd && !switchOn(@"vol.off");
    BOOL reapply = !lastReapply || -lastReapply.timeIntervalSinceNow > 10; // the app or iOS may have unducked it
    if (reapply) lastReapply = NSDate.date;
    NSMutableArray *out = [NSMutableArray array];
    MXBoostSettings bs = mxBoostSettings([logDir stringByAppendingPathComponent:@"boost.plist"]);
    BOOL anyBoost = NO;
    for (NSValue *key in [tracked copy]) {
        void *s = key.pointerValue;
        int pid = sPID(s);
        // drop sessions iOS has let go of (we hold the only reference) or whose app is gone
        if (CFGetRetainCount((CFTypeRef)s) <= 1 || pid <= 0 || (kill(pid, 0) != 0 && errno != EPERM)) {
            [tracked removeObject:key];
            setHeld(key, nil);
            [duckedLevel removeObjectForKey:key];
            [duckedPlaying removeObjectForKey:key];
            CFRelease((CFTypeRef)s);
            continue;
        }
        mxWatchExit(pid, listq, ^{ kick(); }); // the app quitting drops its session
        @try {
            if (!isMedia(s)) continue;
            NSString *d = sDisplayID(s);
            BOOL playing = getIsPlaying(s) != 0;
            NSMutableDictionary *row = [@{@"displayID": d, @"name": sClientName(s), @"pid": @(pid),
                                          @"playing": @(playing ? 1 : 0), @"category": sCategory(s),
                                          @"volume": @1.0, @"mixes": @(getMixes(s) != 0)} mutableCopy];
            NSNumber *v = volumes[d];
            float app = volOn && [v isKindOfClass:NSNumber.class] ? fminf(fmaxf(v.floatValue, 0.0f), 4.0f) : 1.0f;
            float target = app;
            if (!mxBoostReady()) target = fminf(target, 1.0f); // nothing could limit it
            if (target > 1.001f) anyBoost = YES;
            @try { applyVolume(s, key, target, playing, reapply && playing); } @catch (NSException *e) { plog(@"VOL exception %@", e.name); }
            row[@"volume"] = @(target); // what plays: capped at 100% while no output is limited
            if (target < app - 0.001f) row[@"capped"] = @YES;
            [out addObject:row];
        } @catch (NSException *e) {}
    }
    mxBoostSetState(anyBoost && bs.limit, switchOn(@"boost.debug"), bs.limit, bs.releaseMs, bs.ceilingDB, bs.holdMs, bs.loudness);
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:out format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    if (!data || [data isEqualToData:lastListData]) return;
    lastListData = data;
    [data writeToFile:[logDir stringByAppendingPathComponent:@"sessions.plist"] atomically:YES];
    notify_post("com.goldenappleguy.mixer.audio.sessions");
    static NSUInteger lastCount = NSUIntegerMax;
    if (out.count != lastCount) { lastCount = out.count; plog(@"session list: %lu media sessions", (unsigned long)out.count); }
}

static void kick(void) {
    if (listPending) return;
    listPending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC), listq, ^{
        listPending = NO;
        @autoreleasepool { @try { writeSessionList(); } @catch (NSException *e) {} }
    });
}

static long (*orig_setPlaying)(void *, int);
static long mx_setPlaying(void *s, int playing) {
    long r = orig_setPlaying(s, playing);
    if (s && sessionTypeID && CFGetTypeID((CFTypeRef)s) != sessionTypeID()) {
        static BOOL said;
        if (!said) { said = YES; plog(@"cmsSetIsPlaying: argument is not a CMSession (type %lu vs %lu), list stays empty", (unsigned long)CFGetTypeID((CFTypeRef)s), (unsigned long)sessionTypeID()); }
    } else if (s && sessionTypeID) {
        CFRetain((CFTypeRef)s);
        dispatch_async(listq, ^{
            NSValue *key = [NSValue valueWithPointer:s];
            if ([tracked containsObject:key]) CFRelease((CFTypeRef)s);
            else [tracked addObject:key];
            kick();
        });
    }
    return r;
}

%ctor {
    @autoreleasepool {
        if (!mxInAudioDaemon() || mxAudioGeneration() != 14) return; // iOS 15+: MixerAudio15 / MixerAudio
        // loaded here: SpringBoard compares this with the running audio daemon (audio started without Mixer = restart it)
        { static int pidTok; if (notify_register_check("com.goldenappleguy.mixer.audio.pid", &pidTok) == NOTIFY_STATUS_OK) { notify_set_state(pidTok, (uint64_t)getpid()); notify_post("com.goldenappleguy.mixer.audio.pid"); } }
        logq = dispatch_queue_create("mixer.audio.log", DISPATCH_QUEUE_SERIAL);
        for (NSString *d in @[@"/var/mobile/Library/Caches/com.apple.mediaserverd", @"/private/var/tmp"]) {
            if ([@"x" writeToFile:[d stringByAppendingPathComponent:@"mixer-audio.writetest"] atomically:NO encoding:NSUTF8StringEncoding error:nil]) { logDir = d; break; }
        }
        if (!logDir) return;
        char build[32] = {0};
        size_t len = sizeof build - 1;
        sysctlbyname("kern.osversion", build, &len, NULL, 0);
        plog(@"MixerAudio14 loaded in %s, build %s, log dir %@", getprogname(), build, logDir);
        if (switchOn(@"mixer-audio.off")) { plog(@"off switch present"); return; }
        void *h = dlopen("/System/Library/PrivateFrameworks/MediaExperience.framework/MediaExperience", RTLD_NOW);
        sessionTypeID = h ? (CFTypeID (*)(void))dlsym(h, "CMSessionGetTypeID") : NULL;
        MXImage im;
        if (!sessionTypeID || !mxMediaExperience(&im, NULL)) { plog(@"MediaExperience not readable: not hooking"); return; }
        if (!findGetters(&im)) { free((void *)im.starts); plog(@"getters missing: not hooking"); return; }
        void *should = mxFindShouldInterrupt(&im);
        void *setPlaying = mxFindByName(&im, "cmsSetIsPlaying");
        void *post = mxFindPostCommand(&im);
        free((void *)im.starts);
        if (should) {
            MSHookFunction(mxSign(should), (void *)mx_should, (void **)&orig_should);
            plog(@"hooked CMSUtility_ShouldInterrupt (mixing %@)", switchOn(@"mix.off") ? @"off: log only" : @"on");
        }

        mxBoostInstall(false);
        mxEQStart14();
        if (switchOn(@"list.off")) { plog(@"session list off (list.off)"); return; }
        if (!setPlaying) { plog(@"cmsSetIsPlaying not found: no session list"); return; }
        listq = dispatch_queue_create("mixer.audio.list", DISPATCH_QUEUE_SERIAL);
        tracked = [NSMutableArray array];
        duckedLevel = [NSMutableDictionary dictionary];
        duckedPlaying = [NSMutableDictionary dictionary];
        if (switchOn(@"vol.off")) plog(@"volume off (vol.off)");
        else if (!post) plog(@"CMSUtility_PostInterruptionCommandNotification not found: volume off");
        else if ((postCmd = (PostCmdFn)mxSign(post))) {
            if (!switchOn(@"keepduck.off")) {
                heldLevel = [NSMutableDictionary dictionary];
                heldLock = [NSObject new];
                MSHookFunction((void *)postCmd, (void *)mx_post, (void **)&orig_post);
                if (orig_post) postCmd = orig_post; // Mixer's own commands go straight through
                else heldLock = nil;
                plog(@"volume: iOS Duck/Unduck for held sessions keeps Mixer's level %@", orig_post ? @"on" : @"FAILED");
            }
            dispatch_sync(listq, ^{ loadVolumes(); });
            int tok;
            notify_register_dispatch("com.goldenappleguy.mixer.audio.volumes", &tok, listq, ^(int t) {
                @autoreleasepool { @try { loadVolumes(); writeSessionList(); } @catch (NSException *e) {} }
            });
            plog(@"volume on: %@/volumes.plist", logDir);
        }
        MSHookFunction(mxSign(setPlaying), (void *)mx_setPlaying, (void **)&orig_setPlaying);
        plog(@"session list on: %@/sessions.plist", logDir);
        // no timer: playing changes (cmsSetIsPlaying), volume changes and apps quitting (mxWatchExit) drive the list
    }
}
