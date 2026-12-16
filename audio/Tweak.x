// MixerAudio: runs in audiomxd, which decides which audio session interrupts which (iOS 17 and later).
// Hooks CMSUtility_ShouldInterrupt(interruptor, victim, flag) in MediaExperience and answers "no"
// when both are ordinary media sessions. Calls, Siri, alarms, ringtones, recording: untouched.
// Native sessions become mixable only while another app is using PiP, preserving normal Now Playing behaviour otherwise.
#import <Foundation/Foundation.h>
// Use iPhone Microphone (Bluetooth headphones keep A2DP while apps record from the iPhone) is held back: calls in apps
// that don't allow A2DP fall to the iPhone speaker (fix in progress: tweaks/mixer-mic-a2dp-calls.patch). Build with
// MIXER_MIC=1 to bring it back.
#ifndef MIXER_MIC
#define MIXER_MIC 0
#endif
#import "../MXLog.h"
#import <substrate.h>
#import <dlfcn.h>
#import <ptrauth.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <signal.h>
#import "../MXFind.h"
#import <unistd.h>

#define DIR "/var/mobile/Library/Caches/com.apple.audiomxd/"
#define LOG DIR "mixer-audio.log"
#define OFF DIR "mixer-audio.off"          // exists = do nothing
#define MIXABLES DIR "mixer-audio.mixable" // experimental bundle IDs, one per line
#define MIXFILTER DIR "mixfilter.plist" // SpringBoard writes: { Whitelist: [ids], Blacklist: [ids] }
#define AUTOMIXOFF DIR "mixer-audio.automix.off" // exists = automatic PiP mixing off
#define NPOFF DIR "mixer-audio.np.off" // exists = leave the Now Playing flag alone
#define MICFILE DIR "mics.plist" // SpringBoard writes: { bundle ID: "phone" | "headset" }

@interface NSObject (MXCoreSession)
- (NSString *)clientName;
- (NSString *)displayID;
- (NSString *)audioCategory;
- (NSString *)audioMode;
- (NSNumber *)clientPID;
- (int)interruptionStyle;
- (unsigned int)currentlyControllingFlags;
- (BOOL)isPlaying;
- (BOOL)isPiPPossible;
- (BOOL)isTheAssistant;
- (BOOL)enableBluetoothRecordingPreference;
- (BOOL)hasPhoneCallBehavior;
- (BOOL)isAirPlayReceiverSession;
- (BOOL)isSharePlayCallSession;
- (NSArray *)hostProcessAttribution;
- (id)getCoreSession;
// a "copy" method: declared, so ARC releases what it returns (called through a cast objc_msgSend it leaked every list)
- (NSArray *)copyMXCoreSessionList;
@end

static void blog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    time_t t = time(NULL);
    struct tm tm;
    localtime_r(&t, &tm);
    NSString *line = [NSString stringWithFormat:@"%02d:%02d:%02d [%d] %@", tm.tm_hour, tm.tm_min, tm.tm_sec, getpid(), s];
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("mixer.audio.log", DISPATCH_QUEUE_SERIAL); });
    dispatch_async(q, ^{ mxLogAppend(LOG, line.UTF8String, 256 * 1024); });
}

static NSString *describe(id s) {
    return [NSString stringWithFormat:@"%@(%@ pid %@ %@~%@ style %d%@)", [s clientName], [s displayID],
            [s clientPID], [s audioCategory], [s audioMode], [s interruptionStyle],
            [s isPlaying] ? @" playing" : @""];
}

static BOOL isMedia(id s) {
    static NSSet *cats;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cats = [NSSet setWithObjects:@"MediaPlayback", @"MediaPlaybackNoSpeaker", @"Audio/Video",
                @"SoloAmbientSound", @"AmbientSound", nil];
    });
    NSString *c = [s audioCategory];
    return c && [cats containsObject:c] && ![s isTheAssistant] && ![s hasPhoneCallBehavior] &&
           ![s isAirPlayReceiverSession] && ![s isSharePlayCallSession];
}

// Home Screen web apps (hosted as com.apple.SafariViewService on 17.0; audio lives in WebKit's GPU process):
// treat them as mixable so they can coexist with other media. Unknown host = treat as a web app.
extern int proc_pidpath(int, void *, uint32_t);
static NSString *hostOf(id s) {
    NSArray *list = [s hostProcessAttribution];
    if (![list isKindOfClass:NSArray.class] || !list.count) return nil;
    NSMutableArray *out = [NSMutableArray array];
    for (id x in list) {
        if ([x isKindOfClass:NSData.class] && [x length] == 32) {
            uint32_t v[8];
            [x getBytes:v length:32];
            char p[4096] = {0};
            proc_pidpath((int)v[5], p, sizeof p);
            [out addObject:p[0] ? @(p) : [NSString stringWithFormat:@"pid %u", v[5]]];
        } else {
            [out addObject:[x description] ?: @"?"];
        }
    }
    return [out componentsJoinedByString:@","];
}
static NSString *effectiveID(id s);
static NSString *hostBundleOf(id s);
static BOOL mixFilterBlacklisted(NSString *bundle);

static BOOL isWebApp(id s) {
    if (![[s displayID] isEqualToString:@"com.apple.WebKit.GPU"]) return NO;
    NSString *c = [s audioCategory];
    if (![c isEqualToString:@"MediaPlayback"] && ![c isEqualToString:@"SoloAmbientSound"]) return NO;
    if (access(OFF, F_OK) == 0) return NO;
    if (mixFilterBlacklisted(effectiveID(s))) return NO;
    NSString *h = hostOf(s);
    return !h || [h containsString:@"com.apple.webapp"] || [h containsString:@"com.apple.SafariViewService"] || [h containsString:@"/Web.app/"] || [h hasPrefix:@"pid "];
}


static NSObject *mixableLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

static NSArray *listedMixableIDs(void) {
    static NSArray *ids;
    static NSTimeInterval readAt;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    @synchronized(mixableLock()) {
        if (ids && now - readAt < 1) return ids;
        readAt = now;
        NSString *text = [NSString stringWithContentsOfFile:@(MIXABLES) encoding:NSUTF8StringEncoding error:nil];
        NSMutableArray *out = [NSMutableArray array];
        for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            NSString *x = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (x.length && ![x hasPrefix:@"#"]) [out addObject:x];
        }
        ids = [out copy];
        return ids;
    }
}

static NSDictionary *mixFilter(void) {
    static NSDictionary *filter;
    static NSTimeInterval readAt;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    @synchronized(mixableLock()) {
        if (filter && now - readAt < 1) return filter;
        readAt = now;
        NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:@(MIXFILTER)];
        id w = raw[@"Whitelist"], b = raw[@"Blacklist"], web = raw[@"WebAudio"], paths = raw[@"AppPaths"], mix = raw[@"Mixing"], svc = raw[@"ServiceApps"], mic = raw[@"PhoneMic"];
        NSInteger webAudio = [web respondsToSelector:@selector(integerValue)] ? MAX(0, MIN(2, [web integerValue])) : 0;
        NSDictionary *next = @{
            @"Whitelist": [w isKindOfClass:[NSArray class]] ? w : @[],
            @"Blacklist": [b isKindOfClass:[NSArray class]] ? b : @[],
            @"WebAudio": @(webAudio),
            @"AppPaths": [paths isKindOfClass:[NSDictionary class]] ? paths : @{},
            @"Mixing": @(![mix respondsToSelector:@selector(boolValue)] || [mix boolValue]),
            @"ServiceApps": [svc isKindOfClass:[NSDictionary class]] ? svc : @{},
            @"PhoneMic": @([mic respondsToSelector:@selector(boolValue)] && [mic boolValue]),
        };
        if (![next isEqualToDictionary:filter]) {
            blog(@"FILTER loaded W=%lu B=%lu", (unsigned long)[next[@"Whitelist"] count], (unsigned long)[next[@"Blacklist"] count]);
        }
        filter = next;
        return filter;
    }
}

static int sessionRealPID(id s) {
    int pid = [[s clientPID] intValue];
    if (!pid) {
        NSString *cn = [s clientName];
        NSRange r = [cn rangeOfString:@"\\((\\d+)\\)" options:NSRegularExpressionSearch];
        if (r.location != NSNotFound) {
            NSString *inner = [cn substringWithRange:r];
            pid = [[inner stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"()"]] intValue];
        }
    }
    return pid;
}

static NSString *hostBundleFromToken(NSData *token) {
    if (![token isKindOfClass:NSData.class] || token.length != 32) return nil;
    uint32_t v[8];
    [token getBytes:v length:32];
    char p[4096] = {0};
    proc_pidpath((int)v[5], p, sizeof p);
    if (!p[0]) return nil;
    NSString *path = [@(p) hasPrefix:@"/private"] ? [@(p) substringFromIndex:8] : @(p);
    NSDictionary *paths = mixFilter()[@"AppPaths"];
    for (NSString *bundle in paths) {
        NSString *appPath = paths[bundle];
        if (![appPath isKindOfClass:[NSString class]] || !appPath.length) continue;
        NSString *normalized = [appPath hasPrefix:@"/private"] ? [appPath substringFromIndex:8] : appPath;
        if ([path hasPrefix:[normalized stringByAppendingString:@"/"]]) return bundle;
    }
    return nil;
}

static NSString *hostBundleOf(id s) {
    int pid = sessionRealPID(s);
    static NSMutableDictionary *gpuHosts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gpuHosts = [NSMutableDictionary dictionary]; });
    NSString *resolved = nil;
    @try {
        NSArray *list = [s hostProcessAttribution];
        if ([list isKindOfClass:NSArray.class]) {
            for (id x in list) {
                if ([x isKindOfClass:NSDictionary.class]) {
                    id bundle = x[@"BundleID"];
                    if ([bundle isKindOfClass:[NSString class]] && [bundle length]) { resolved = bundle; break; }
                    NSString *fromToken = hostBundleFromToken(x[@"AuditToken"]);
                    if (fromToken) { resolved = fromToken; break; }
                } else if ([x isKindOfClass:NSData.class]) {
                    NSString *fromToken = hostBundleFromToken(x);
                    if (fromToken) { resolved = fromToken; break; }
                }
            }
        }
    } @catch (...) {
    }
    @synchronized(mixableLock()) {
        for (NSNumber *key in [gpuHosts.allKeys copy]) {
            if (kill(key.intValue, 0) != 0) [gpuHosts removeObjectForKey:key];
        }
        if (resolved.length && pid > 0) gpuHosts[@(pid)] = resolved;
        if (!resolved.length && pid > 0) resolved = gpuHosts[@(pid)];
    }
    return resolved;
}

// Apple's MediaPlayer service plays for apps that use a MusicKit queue player (Apple Music Classical): its sessions
// carry the service's ID. The app they play for comes from the host attribution when iOS fills it in (17.0 leaves
// it empty), otherwise from SpringBoard, which knows it from MediaRemote (ServiceApps: service pid -> app).
static BOOL isServiceDisplay(NSString *d) { return [d isEqualToString:@"com.apple.MediaPlayer.RemotePlayerService"]; }

// pid of the first app a session is attributed to, 0 if none
static int hostPIDOf(id s) {
    @try {
        NSArray *list = [s hostProcessAttribution];
        if (![list isKindOfClass:NSArray.class]) return 0;
        for (id x in list) {
            id token = [x isKindOfClass:NSDictionary.class] ? x[@"AuditToken"] : x;
            if (![token isKindOfClass:NSData.class] || [token length] != 32) continue;
            uint32_t v[8];
            [token getBytes:v length:32];
            if ((int)v[5] > 0) return (int)v[5];
        }
    } @catch (...) {
    }
    return 0;
}

static NSString *effectiveID(id s) {
    NSString *display = [s displayID];
    @try {
        if (isServiceDisplay(display)) {
            NSString *host = hostBundleOf(s);
            if (!host.length) host = mixFilter()[@"ServiceApps"][[NSString stringWithFormat:@"%d", sessionRealPID(s)]];
            return [host isKindOfClass:NSString.class] && host.length ? host : display;
        }
        if (![display isEqualToString:@"com.apple.WebKit.GPU"]) return display;
        NSString *host = hostBundleOf(s);
        if (!host.length || [host isEqualToString:@"com.apple.SafariViewService"]) return @"com.goldenappleguy.mixer.webaudio";
        return host;
    } @catch (...) {
        return display;
    }
}

static BOOL mixFilterWhitelisted(NSString *bundle) {
    if (!bundle) return NO;
    NSDictionary *filter = mixFilter();
    if ([bundle isEqualToString:@"com.goldenappleguy.mixer.webaudio"]) return [filter[@"WebAudio"] integerValue] == 1;
    return [filter[@"Whitelist"] containsObject:bundle];
}

static BOOL mixFilterBlacklisted(NSString *bundle) {
    if (!bundle) return NO;
    NSDictionary *filter = mixFilter();
    if ([bundle isEqualToString:@"com.goldenappleguy.mixer.webaudio"]) return [filter[@"WebAudio"] integerValue] == 2;
    return [filter[@"Blacklist"] containsObject:bundle];
}

static BOOL mixFilterAllows(NSString *a, NSString *b) {
    NSDictionary *filter = mixFilter();
    NSArray *white = filter[@"Whitelist"];
    if (![filter[@"Mixing"] boolValue]) return NO; // Settings > Enable Audio Mixing off
    if (mixFilterBlacklisted(a) || mixFilterBlacklisted(b)) return NO;
    if (white.count && !(mixFilterWhitelisted(a) || mixFilterWhitelisted(b))) return NO;
    return YES;
}

static BOOL isListedMixable(id s) {
    if (access(OFF, F_OK) == 0) return NO;
    NSString *c = [s audioCategory];
    if (![c isEqualToString:@"MediaPlayback"] && ![c isEqualToString:@"SoloAmbientSound"]) return NO;
    NSString *identifier = effectiveID(s);
    return !mixFilterBlacklisted(identifier) && [listedMixableIDs() containsObject:identifier];
}

static NSHashTable *autoSessions(void) {
    static NSHashTable *sessions;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sessions = [NSHashTable weakObjectsHashTable]; });
    return sessions;
}

static NSMapTable *autoLatches(void) {
    static NSMapTable *latches;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ latches = [NSMapTable weakToWeakObjectsMapTable]; });
    return latches;
}

static volatile int mixGen;
static void mixDecisionsChanged(void) { __sync_fetch_and_add(&mixGen, 1); }

static void trackSession(id s) {
    @try {
        mixDecisionsChanged();
        if (isMedia(s)) {
            if ([[s displayID] isEqualToString:@"com.apple.WebKit.GPU"] || isServiceDisplay([s displayID])) hostBundleOf(s);
            @synchronized(mixableLock()) {
                [autoSessions() addObject:s];
            }
        }
    } @catch (...) {
    }
}

static void untrackSession(id s) {
    @try {
        mixDecisionsChanged();
        @synchronized(mixableLock()) {
            [autoSessions() removeObject:s];
            [autoLatches() removeObjectForKey:s];
        }
    } @catch (...) {
    }
}

static BOOL isAutoMixable(id s) {
    @try {
        if (access(OFF, F_OK) == 0 || access(AUTOMIXOFF, F_OK) == 0 || !isMedia(s) || ![[s clientPID] intValue] || ![s displayID]) return NO;
        if ([[s clientName] containsString:@"\"type\":\"Auxiliary\""]) return NO;
        if ([[s audioCategory] isEqualToString:@"PlayAndRecord"]) return NO;
        NSString *selfID = effectiveID(s);
        if (mixFilterBlacklisted(selfID)) return NO;
        NSDictionary *filter = mixFilter();
        NSArray *whitelist = filter[@"Whitelist"];
        BOOL selfWhitelisted = mixFilterWhitelisted(selfID);
        if (![s respondsToSelector:@selector(isPiPPossible)]) {
            static BOOL logged;
            @synchronized(mixableLock()) {
                if (!logged) {
                    logged = YES;
                    blog(@"AUTOMIX unavailable: isPiPPossible missing");
                }
            }
            return NO;
        }
        @synchronized(mixableLock()) {
            id latched = [autoLatches() objectForKey:s];
            if (latched && [autoSessions() containsObject:latched] && kill([[latched clientPID] intValue], 0) == 0) {
                if (!whitelist.count || selfWhitelisted || mixFilterWhitelisted(effectiveID(latched))) return YES;
                [autoLatches() removeObjectForKey:s];
                return NO;
            }
            if (latched) [autoLatches() removeObjectForKey:s];
            id holder = nil;
            int pid = [[s clientPID] intValue];
            for (id h in autoSessions()) {
                if (h == s || [[h clientPID] intValue] == pid || !isMedia(h)) continue;
                if ([h isPlaying] && [h isPiPPossible] && [h currentlyControllingFlags] && [[h audioMode] isEqualToString:@"MoviePlayback"]) {
                    holder = h;
                    break;
                }
            }
            if (!holder) return NO;
            if (whitelist.count && !selfWhitelisted && !mixFilterWhitelisted(effectiveID(holder))) return NO;
            // Latch the decision for this session: audiomxd can cache or otherwise depend on the
            // style, and flipping mixability off merely because the PiP holder paused is riskier
            // than keeping it until this session itself goes inactive.
            [autoLatches() setObject:holder forKey:s];
            static NSMutableSet *pairs;
            static dispatch_once_t once;
            dispatch_once(&once, ^{ pairs = [NSMutableSet new]; });
            NSString *key = [NSString stringWithFormat:@"%p:%p", s, holder];
            if (![pairs containsObject:key]) {
                [pairs addObject:key];
                blog(@"AUTOMIX %@ while %@ plays", describe(s), describe(holder));
            }
            return YES;
        }
    } @catch (...) {
        return NO;
    }
}

static BOOL isMixableSessionUncached(id s) {
    return isWebApp(s) || isListedMixable(s) || isAutoMixable(s);
}

// audiomxd reads interruptionStyle constantly; the decision (file checks, filter, holder scan)
// is cached per session until a session changes state (mixGen bumps) or for one second at most, which
// also covers filter/off-file changes (mixFilter itself re-reads once a second).

static BOOL isMixableSession(id s) {
    static NSMapTable *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMapTable weakToStrongObjectsMapTable]; });
    if (!s) return NO;
    int gen = mixGen;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    @synchronized(cache) {
        NSArray *c = [cache objectForKey:s];
        if (c && [c[0] intValue] == gen && now - [c[1] doubleValue] < 1.0) return [c[2] boolValue];
    }
    BOOL m = isMixableSessionUncached(s);
    @synchronized(cache) { [cache setObject:@[@(gen), @(now), @(m)] forKey:s]; }
    return m;
}

static void noteMixable(id s) {
    static NSMutableSet *seen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ seen = [NSMutableSet new]; });
    NSString *key = [NSString stringWithFormat:@"%p", s];
    @synchronized(mixableLock()) {
        if ([seen containsObject:key]) return;
        [seen addObject:key];
    }
    blog(@"MIXABLE %@", describe(s));
}

// allowedToBeNowPlayingApp is stored only when a style is assigned (8/1/4 = YES). A session that merely
// looks mixable because of automix/the manual list keeps YES, judged on its real style. 0.4.2 test.
static __thread BOOL rawStyle;

%group Web
static void mixCycle(void);
static dispatch_queue_t mixq;
static BOOL mixerAPI;

// Session lifecycle hooks call this instead of a fast scan timer: events are coalesced into one
// cycle per burst, so the enumeration cost is paid when something actually changed.
static void mixKick(void) {
    if (!mixq || !mixerAPI) return;
    dispatch_async(mixq, ^{
        static BOOL pending;
        if (pending) return;
        pending = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 80 * NSEC_PER_MSEC), mixq, ^{
            pending = NO;
            mixCycle();
        });
    });
}

%hook MXCoreSession
- (BOOL)mixesWithEveryone {
    BOOL r = %orig;
    if (r) return r;
    @autoreleasepool {
        BOOL m = isMixableSession(self);
        if (m) noteMixable(self);
        return m;
    }
}
- (int)interruptionStyle {
    int r = %orig;
    if (rawStyle || r != 8) return r; // only the plain non-mixable style
    @autoreleasepool {
        BOOL m = isMixableSession(self);
        if (m) noteMixable(self);
        return m ? 0x10 : r;
    }
}
- (void)setCurrentlyControllingFlags:(unsigned int)f {
    @try {
        @autoreleasepool {
            if (isMedia(self))
                blog(@"control %x %@ host %@", f, describe(self), hostOf(self));
        }
        %orig;
        trackSession(self);
        mixKick();
    } @catch (...) {
    }
}
- (void)setAllowedToBeNowPlayingApp:(BOOL)allowed {
    BOOL use = allowed;
    @try {
        @autoreleasepool {
            int real = -1;
            if (!allowed && access(NPOFF, F_OK) != 0) {
                rawStyle = YES;
                real = [self interruptionStyle];
                rawStyle = NO;
                // the same predicate that restyled the session: whatever we make mixable keeps its
                // Now Playing eligibility, or mixed web/native media can never become Now Playing
                if (real == 8 && isMixableSession(self)) use = YES;
            }
            if (isMedia(self)) blog(@"NPALLOW %d -> %d style %d %@", allowed, use, real, describe(self));
        }
    } @catch (...) {
        rawStyle = NO;
        use = allowed;
    }
    %orig(use);
    // a session can change category while it keeps playing (Apollo: a muted AmbientSound preview becomes
    // MediaPlayback when unmuted) without its playing flag changing; Now Playing eligibility changes with it,
    // so publish the session list now instead of at the 15 s fallback (the solo button came that late)
    mixKick();
}
- (void)setIsPlaying:(BOOL)p {
    @try {
        %orig;
        trackSession(self);
        mixKick();
    } @catch (...) {
    }
}
- (void)setIsActive:(BOOL)active {
    @try {
        %orig;
        if (active) trackSession(self);
        else untrackSession(self);
        mixKick();
    } @catch (...) {
    }
}
%end
%end

// ---- iPhone microphone with Bluetooth headphones
// A session that allows Bluetooth recording (AVAudioSession's AllowBluetooth, or a chat mode, which allows it by
// default) gets a "_WithBluetooth" category: the microphone AND the sound move to the headset's call link (HFP,
// 16-24 kHz). Answering "no Bluetooth recording" keeps the iPhone microphone and full-quality (A2DP) sound in the
// headset, about 0.3 s behind. Phone calls have no such category and keep the headset. Siri is left alone.
static NSDictionary *micApps(void) {
    static NSDictionary *apps;
    static NSTimeInterval readAt;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    @synchronized(mixableLock()) {
        if (apps && now - readAt < 1) return apps;
        readAt = now;
        NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:@(MICFILE)];
        apps = [raw isKindOfClass:NSDictionary.class] ? raw : @{};
        return apps;
    }
}

static BOOL wantsPhoneMic(id s) {
    static Class core;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ core = objc_getClass("MXCoreSession"); });
    if (!core || ![s isKindOfClass:core]) return NO;
    BOOL on = NO;
    @try {
        if (access(OFF, F_OK) == 0) return NO;
        if ([s respondsToSelector:@selector(isTheAssistant)] && [s isTheAssistant]) return NO;
        NSString *app = effectiveID(s);
        id rule = app ? micApps()[app] : nil;
        on = [rule isEqual:@"phone"] || (![rule isEqual:@"headset"] && [mixFilter()[@"PhoneMic"] boolValue]);
    } @catch (...) {
        return NO;
    }
    // log each session's answer when it changes (this is asked many times per route change)
    static NSMapTable *told;
    @synchronized(mixableLock()) {
        if (!told) told = [NSMapTable weakToStrongObjectsMapTable];
        NSNumber *was = [told objectForKey:s];
        if (!was || was.boolValue != on) {
            [told setObject:@(on) forKey:s];
            NSString *cat = [s audioCategory];
            BOOL records = [cat hasPrefix:@"PlayAndRecord"] || [cat hasPrefix:@"Record"] || [cat hasPrefix:@"VoiceCommand"];
            if (records && (on || was)) blog(@"MIC %@ -> %@", describe(s), on ? @"iPhone microphone" : @"as the app asks");
        }
    }
    return on;
}

%group Mic
%hook MXCoreSessionBase
- (BOOL)enableBluetoothRecordingPreference {
    return wantsPhoneMic(self) ? NO : %orig;
}
%end
%hook MXCoreSession
// "set by the client" makes the NO above count over the chat modes' default
- (BOOL)enableBluetoothRecordingPreferenceSetByClient {
    return wantsPhoneMic(self) ? YES : %orig;
}
%end
%end

static int (*orig_should)(void *, void *, uint64_t);
static int my_should(void *in, void *victim, uint64_t flag) {
    int r = orig_should(in, victim, flag);
    if (!r || !in || !victim) return r;
    @autoreleasepool {
        id a = (__bridge id)in, b = (__bridge id)victim;
        BOOL same = [[a clientPID] intValue] == [[b clientPID] intValue];
        BOOL mediaPair = !(flag & 0xffffffff) && !same && isMedia(a) && isMedia(b) && access(OFF, F_OK) != 0;
        NSString *aID = effectiveID(a), *bID = effectiveID(b);
        BOOL block = mediaPair && mixFilterAllows(aID, bID);
        NSString *aDesc = describe(a), *bDesc = describe(b);
        if ([[a displayID] isEqualToString:@"com.apple.WebKit.GPU"]) aDesc = [aDesc stringByAppendingFormat:@" as %@", aID];
        if ([[b displayID] isEqualToString:@"com.apple.WebKit.GPU"]) bDesc = [bDesc stringByAppendingFormat:@" as %@", bID];
        blog(@"%@ %@ -> %@ flag %d", block ? @"MIX" : mediaPair ? @"interrupt (filter)" : @"interrupt", aDesc, bDesc, (int)flag);
        return block ? 0 : r;
    }
}

// ---- Per-app volume mixer ----
// Timer-based: no new hooks. Every 2 s (and on the volumes Darwin note) enumerate sessions via
// MXSessionManager, duck each media session to volumes.plist[displayID] (scalar 0-1, missing = 1),
// unduck sessions we ducked that no longer need it, and republish sessions.plist for SpringBoard.
#import <notify.h>
#import <objc/runtime.h>
#import <objc/message.h>

#define MIXDIR "/var/mobile/Library/Caches/com.apple.audiomxd/"
#define MIXOFF MIXDIR "mixer.off"        // exists = mixer off (ducks released)
#define VOLFILE MIXDIR "volumes.plist"   // SpringBoard writes: { displayID: float 0..1 }
#define SESFILE MIXDIR "sessions.plist"  // audiomxd writes: array of session dicts
#define VOLNOTE "com.goldenappleguy.mixer.audio.volumes"
#define SESNOTE "com.goldenappleguy.mixer.audio.sessions"
#define BOOSTFILE MIXDIR "boost.plist"   // SpringBoard writes: { master: 1.0..2.0 }
#define BOOSTDEBUG MIXDIR "boost.debug"  // exists = per-buffer boost stats in the log
#import "Boost.h"
// The equalizer (iOS 17+). SpringBoard writes eq.plist: { on, route (0 speaker, 1 Bluetooth, 2 other),
// curves: three { gains: [10 x dB], pre: dB } in that order } and posts EQNOTE. eq.off = kill switch.
#define EQFILE MIXDIR "eq.plist"
#define EQOFF MIXDIR "eq.off"
#define EQNOTE "com.goldenappleguy.mixer.audio.eq"
static void mxEQLoad(void) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:@(EQFILE)];
    float gains[3][MXEQ_BANDS] = {{0}}, pre[3] = {0};
    NSArray *curves = [d[@"curves"] isKindOfClass:NSArray.class] ? d[@"curves"] : @[];
    for (NSUInteger c = 0; c < 3 && c < curves.count; c++) {
        NSDictionary *cv = [curves[c] isKindOfClass:NSDictionary.class] ? curves[c] : nil;
        NSArray *g = [cv[@"gains"] isKindOfClass:NSArray.class] ? cv[@"gains"] : nil;
        for (NSUInteger b = 0; b < MXEQ_BANDS && b < g.count; b++)
            if ([g[b] respondsToSelector:@selector(floatValue)]) gains[c][b] = [g[b] floatValue];
        if ([cv[@"pre"] respondsToSelector:@selector(floatValue)]) pre[c] = [cv[@"pre"] floatValue];
    }
    BOOL on = [d[@"on"] respondsToSelector:@selector(boolValue)] && [d[@"on"] boolValue] && access(EQOFF, F_OK) != 0;
    uint32_t route = [d[@"route"] respondsToSelector:@selector(unsignedIntValue)] ? MIN(2u, [d[@"route"] unsignedIntValue]) : 2;
    mxEQSetParams(on, route, gains, pre);
    static int lastOn = -1; static uint32_t lastRoute = 99;
    if (lastOn != on || lastRoute != route) {
        lastOn = on; lastRoute = route;
        blog(@"EQ %@, output class %u (%@)%@", on ? @"on" : @"off", route, @[@"speaker", @"Bluetooth", @"other"][route],
             mxbInstalled ? @"" : @" - no output stage, nothing will change");
    }
}

static NSMapTable *duckSources; // weak session key -> strong MXDuckingSource
static BOOL mixerWasOff = YES;
static NSDictionary *lastVolumes;
static NSData *lastSessionsData;

static id mixMgr(void) {
    Class c = objc_getClass("MXSessionManager");
    return c ? ((id (*)(id, SEL))objc_msgSend)(c, @selector(sharedInstance)) : nil;
}

static id mixMakeSource(float volume) {
    Class c = objc_getClass("MXDuckingSource");
    id obj = ((id (*)(id, SEL))objc_msgSend)(c, @selector(alloc));
    typedef id (*InitFn)(id, SEL, unsigned int, unsigned long long, float, float);
    return ((InitFn)objc_msgSend)(obj, @selector(initWithType:ID:duckVolume:duckFadeDuration:),
                                  4, 0x617564696f6d6978ULL, volume, 0.15f);
}

static void mixApplySession(id s, float target) {
    @try {
        target = fminf(fmaxf(target, 0.0f), 4.0f);
        id src;
        @synchronized(mixableLock()) { src = [duckSources objectForKey:s]; }
        if (fabsf(target - 1.0f) >= 0.001f) {
            if (src) {
                typedef void (*SetFloatFn)(id, SEL, float);
                ((SetFloatFn)objc_msgSend)(src, @selector(setDuckVolume:), target);
                typedef void (*UpdateFn)(id, SEL, id, id, float, float);
                ((UpdateFn)objc_msgSend)(mixMgr(), @selector(updateDuckVolume:duckerSession:duckVolume:duckFadeDuration:),
                                         s, nil, target, 0.15f);
            } else {
                src = mixMakeSource(target);
                if (!src) return;
                typedef void (*DuckFn)(id, SEL, id, id, id);
                ((DuckFn)objc_msgSend)(mixMgr(), @selector(duckVolume:duckerSession:duckingSource:), s, nil, src);
                @synchronized(mixableLock()) { [duckSources setObject:src forKey:s]; }
                blog(@"VOL duck %@ -> %.2f", describe(s), target);
            }
        } else if (src) {
            typedef void (*UnduckFn)(id, SEL, id, id, id);
            ((UnduckFn)objc_msgSend)(mixMgr(), @selector(unduckVolume:sessionCausingUnduck:duckingSource:), s, nil, src);
            @synchronized(mixableLock()) { [duckSources removeObjectForKey:s]; }
            blog(@"VOL unduck %@", describe(s));
        }
    } @catch (NSException *e) { blog(@"VOL exception %@ %@", e.name, e.reason); }
}

static void mxoKick(void); // Outputs.h: a session started or stopped, look at the speaker output soon
static void mxoSetSpeakerBoost(float b); // Outputs.h
static void mixCycle(void) {
    @autoreleasepool {
        if (!mixerAPI) return;
        BOOL off = access(MIXOFF, F_OK) == 0 || access(OFF, F_OK) == 0;
        NSDictionary *vols = off ? nil : [NSDictionary dictionaryWithContentsOfFile:@(VOLFILE)];
        id mgr = mixMgr();
        NSArray *sessions = mgr ? [mgr copyMXCoreSessionList] : nil;
        NSMutableArray *out = [NSMutableArray array];
        MXBoostSettings bs = mxBoostSettings(@(BOOSTFILE));
        static NSSet *lastMasterApps;
        if (!lastMasterApps || ![bs.apps isEqualToSet:lastMasterApps]) {
            lastMasterApps = bs.apps;
            blog(@"VOL master applies to: %@", [[bs.apps.allObjects sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "]);
        }
        float master = off ? 1.0f : bs.master; // master boost multiplies the sessions of real apps (bs.apps)
        BOOL anyBoost = NO;
        for (id s in sessions) {
            @try {
                if (!isMedia(s)) continue;
                NSString *d = [s displayID];
                if (!d) continue;
                // Mixer stores browser audio under the browser (Always Show uses the app's ID)
                BOOL hosted = [d isEqualToString:@"com.apple.WebKit.GPU"] || isServiceDisplay(d);
                NSNumber *v = hosted ? (vols[effectiveID(s)] ?: vols[d]) : vols[d];
                float app = fminf(fmaxf(v ? v.floatValue : 1.0f, 0.0f), 4.0f);
                // master boost only for real apps (SpringBoard's list): daemons and telephony keep their own level
                BOOL boosted = [bs.apps containsObject:hosted ? effectiveID(s) : d] || (hosted && [bs.apps containsObject:d]);
                float target = boosted ? fminf(fmaxf(app * master, 0.0f), 4.0f) : app;
                // until an output is limited (boost.off, no hook, or no output wrapped) nothing goes above 100%
                BOOL ready = mxBoostReady();
                if (!ready) target = fminf(target, 1.0f);
                if (!off) mixApplySession(s, target);
                if (!off && target > 1.001f) anyBoost = YES;
                int pid = sessionRealPID(s);
                mxWatchExit(pid, mixq, ^{ mixKick(); }); // the app quitting takes its row away
                // the row shows the app's own level, not the product with master boost (which can be exactly
                // 100%, with no duck at all: 50% x 200%)
                float shown = ready ? app : fminf(app, 1.0f);
                NSMutableDictionary *row = [@{@"displayID": d, @"name": [s clientName] ?: @"",
                                 @"pid": @(pid), @"playing": @([s isPlaying] ? 1 : 0),
                                 @"category": [s audioCategory] ?: @"", @"volume": @(off ? 1.0f : shown)} mutableCopy];
                if (!off && shown < app - 0.001f) row[@"capped"] = @YES; // boosted in Mixer, held at 100% here
                // The app's OWN interruption style (bypassing MixerAudio's restyle): 1/4/8 interrupt others,
                // anything else (0x10 mix, 0x20 duck) means the app itself asked to play alongside others.
                // Mixer uses this to keep such sessions (Discord sounds, muted video) out of solo/pin.
                int realStyle = 8;
                rawStyle = YES;
                @try { realStyle = [s interruptionStyle]; } @finally { rawStyle = NO; }
                row[@"mixes"] = @(!(realStyle == 1 || realStyle == 4 || realStyle == 8));
                if ([d isEqualToString:@"com.apple.WebKit.GPU"]) {
                    NSString *host = hostBundleOf(s);
                    if (host.length) row[@"host"] = host;
                }
                if (isServiceDisplay(d)) {
                    // SpringBoard shows it as the app it plays for: by bundle when the filter knows the app's
                    // path, otherwise by the app's pid
                    NSString *host = hostBundleOf(s);
                    if (host.length) row[@"host"] = host;
                    int hp = hostPIDOf(s);
                    if (hp > 0) row[@"hostPID"] = @(hp);
                }
                [out addObject:row];
            } @catch (...) {
            }
        }
        // kill requests from the mixer UI: force-deactivate the app's sessions
        // each request is its own file (kill-<uuid>.plist) that is renamed away before it is read,
        // so a request written mid-cycle is never erased unread. The old shared file is taken the same way.
        NSMutableArray *kills = [NSMutableArray array];
        @try {
            NSFileManager *fm = NSFileManager.defaultManager;
            NSMutableArray *names = [[fm contentsOfDirectoryAtPath:@(MIXDIR) error:nil] mutableCopy] ?: [NSMutableArray array];
            [names addObject:@"killrequests.plist"];
            for (NSString *n in names) {
                if (![n isEqualToString:@"killrequests.plist"] && !([n hasPrefix:@"kill-"] && [n hasSuffix:@".plist"])) continue;
                NSString *src = [@(MIXDIR) stringByAppendingString:n];
                NSString *taken = [@(MIXDIR) stringByAppendingFormat:@"taken-%@", n];
                if (rename(src.UTF8String, taken.UTF8String) != 0) continue;
                // a request older than 30 s is stale (the user tapped stop long ago); acting on it
                // could stop a session started since. Drop it unread.
                struct stat st;
                BOOL fresh = stat(taken.UTF8String, &st) == 0 && time(NULL) - st.st_mtime <= 30;
                NSArray *req = fresh ? [NSArray arrayWithContentsOfFile:taken] : nil;
                unlink(taken.UTF8String);
                for (id d in req) if ([d isKindOfClass:NSString.class] && ![kills containsObject:d]) [kills addObject:d];
            }
        } @catch (NSException *e) { blog(@"VOL kill read exception %@", e.name); }
        if (kills.count) {
            for (id s in sessions) {
                @try {
                    NSString *d = [s displayID];
                    if (!d || ![kills containsObject:d]) continue;
                    if ([s respondsToSelector:@selector(setIsActive:)]) {
                        typedef void (*SetBoolFn)(id, SEL, BOOL);
                        ((SetBoolFn)objc_msgSend)(s, @selector(setIsActive:), NO);
                        blog(@"VOL kill %@", describe(s));
                    }
                } @catch (NSException *e) { blog(@"VOL kill exception %@ %@", e.name, e.reason); }
            }
        }
        if (off && !mixerWasOff) {
            // mixer just turned off: release every duck we still hold
            @synchronized(mixableLock()) {
                for (id s in duckSources) {
                    @try {
                        typedef void (*UnduckFn)(id, SEL, id, id, id);
                        ((UnduckFn)objc_msgSend)(mgr, @selector(unduckVolume:sessionCausingUnduck:duckingSource:), s, nil, [duckSources objectForKey:s]);
                    } @catch (...) {
                    }
                }
                [duckSources removeAllObjects];
            }
            blog(@"VOL mixer off, ducks released");
        }
        // the output stage only limits: the sessions are already at their levels. With the limiter off it does nothing.
        mxBoostSetState(anyBoost && bs.limit, access(BOOSTDEBUG, F_OK) == 0, bs.limit, bs.releaseMs, bs.ceilingDB, bs.holdMs, bs.loudness);
        // any session started or stopped, alarms and ringtones too (they aren't in the published list): look at the
        // speaker output, so an alarm gets full level while the speaker is already playing
        mxoSetSpeakerBoost(bs.speakerBoost);
        mxoKick();
        mixerWasOff = off;
        lastVolumes = vols;
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:out format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
        if (data && (!lastSessionsData || ![data isEqualToData:lastSessionsData])) {
            lastSessionsData = data;
            [data writeToFile:@(SESFILE) atomically:YES];
            notify_post(SESNOTE);
        }
    }
}

#import "Outputs.h"

static void mixerStart(void) {
    id mgr = mixMgr();
    mixerAPI = mgr && [mgr respondsToSelector:@selector(copyMXCoreSessionList)] &&
               [mgr respondsToSelector:@selector(duckVolume:duckerSession:duckingSource:)] &&
               [mgr respondsToSelector:@selector(unduckVolume:sessionCausingUnduck:duckingSource:)] &&
               [mgr respondsToSelector:@selector(updateDuckVolume:duckerSession:duckVolume:duckFadeDuration:)] &&
               objc_getClass("MXDuckingSource") &&
               [objc_getClass("MXDuckingSource") instancesRespondToSelector:@selector(initWithType:ID:duckVolume:duckFadeDuration:)];
    // requests left from before this launch are stale; clear them even if the mixer can't run
    for (NSString *n in [NSFileManager.defaultManager contentsOfDirectoryAtPath:@(MIXDIR) error:nil]) {
        if (([n hasPrefix:@"kill-"] || [n hasPrefix:@"taken-"]) && [n hasSuffix:@".plist"])
            unlink([@(MIXDIR) stringByAppendingString:n].UTF8String);
    }
    if (!mixerAPI) { blog(@"VOL mixer API incomplete"); return; }
    mkdir(MIXDIR, 0777);
    duckSources = [NSMapTable weakToStrongObjectsMapTable];
    mixq = dispatch_queue_create("mixer.audio", DISPATCH_QUEUE_SERIAL);
    int token;
    notify_register_dispatch(VOLNOTE, &token, mixq, ^(int t) { mixCycle(); });
    // no timer: session hooks, volume changes and apps quitting (mxWatchExit) drive every update
    dispatch_async(mixq, ^{ @autoreleasepool { mixCycle(); } });
    int eqToken;
    notify_register_dispatch(EQNOTE, &eqToken, mixq, ^(int t) { mxEQLoad(); });
    dispatch_async(mixq, ^{ mxEQLoad(); });
    blog(@"VOL mixer running");
}

%ctor {
    @autoreleasepool {
        if (!mxInAudioDaemon() || mxAudioGeneration() != 17) return; // iOS 14-16: MixerAudio15/14 in mediaserverd
        // loaded here: SpringBoard compares this with the running audio daemon (audio started without Mixer = restart it)
        { static int pidTok; if (notify_register_check("com.goldenappleguy.mixer.audio.pid", &pidTok) == NOTIFY_STATUS_OK) { notify_set_state(pidTok, (uint64_t)getpid()); notify_post("com.goldenappleguy.mixer.audio.pid"); } }
        char build[32] = {0};
        size_t len = sizeof build - 1;
        sysctlbyname("kern.osversion", build, &len, NULL, 0);
        unlink(OUTREADY); // written again once per-app output is in: none left over from an earlier boot
        unlink(MIXDIR "eq.ready"); // likewise once the output stage (equalizer, master boost) is in
        MXImage im;
        if (!mxMediaExperience(&im, NULL)) { blog(@"build %s: MediaExperience not readable", build); return; }
        void *fn = mxFindShouldInterrupt(&im);
        mkdir(MIXDIR, 0777);
        mxOutputsInstall(&im);
        free((void *)im.starts);
        if (!fn) { blog(@"build %s: CMSUtility_ShouldInterrupt not found", build); return; }
        mkdir(MIXDIR, 0777); // for the hook guards
        if (mxHookBegin(MIXDIR "should.installing")) {
            MSHookFunction(mxSign(fn), (void *)my_should, (void **)&orig_should);
            mxHookEnd(MIXDIR "should.installing");
        } else blog(@"build %s: hook skipped: audiomxd died twice installing it this boot", build);
        Class c = objc_getClass("MXCoreSession");
        if (c && [c instancesRespondToSelector:@selector(mixesWithEveryone)] && [c instancesRespondToSelector:@selector(hostProcessAttribution)])
            %init(Web, MXCoreSession = c);
        else blog(@"MXCoreSession methods missing");
        Class base = objc_getClass("MXCoreSessionBase");
        if (!MIXER_MIC) {}
        else if (c && base && [base instancesRespondToSelector:@selector(enableBluetoothRecordingPreference)] &&
            [c instancesRespondToSelector:@selector(enableBluetoothRecordingPreferenceSetByClient)])
            %init(Mic, MXCoreSessionBase = base, MXCoreSession = c);
        else blog(@"MIC: Bluetooth recording methods missing");
        mxBoostInstall(access(MIXDIR "outputs.off", F_OK) != 0);
        if (mxbInstalled) [[@"1" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:@(MIXDIR "eq.ready") options:0 error:nil]; // not atomic: the sandbox refuses
        unlink(MIXDIR "appeq.ready"); // left by test builds' per-app equalizer (back in 1.4)
        unlink(MIXDIR "appeq.plist");
        mixerStart();
        blog(@"loaded in %s, build %s, hook %@", getprogname(), build, orig_should ? @"installed" : @"FAILED");
    }
}
