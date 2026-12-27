#import <os/lock.h>
// Use iPhone Microphone (Bluetooth headphones keep A2DP while apps record from the iPhone) is held back: calls in apps
// that don't allow A2DP fall to the iPhone speaker (fix in progress: tweaks/mixer-mic-a2dp-calls.patch). Build with
// MIXER_MIC=1 to bring it back.
#ifndef MIXER_MIC
#define MIXER_MIC 0
#endif
#import <Foundation/Foundation.h>
#import "MXLog.h"
#import "MXBattery.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import "CRButtonLook.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <sys/stat.h>
#import <unistd.h>
#import <notify.h>
#import <sys/sysctl.h>
#import <mach/mach.h>

#if TARGET_OS_SIMULATOR // simulator test build (make SIM=1): /var/mobile isn't there, so a host folder
#define STATEDIR "/tmp/MixerSim"
#else
#define STATEDIR "/var/mobile/Library/Caches/com.goldenappleguy.mixer"
#endif
#define LOGPATH STATEDIR "/mixer.log"
#define OFFPATH STATEDIR "/all.off"
#define OVERRIDEOFF STATEDIR "/override.off" // exists = don't ask iOS to treat the swiped-to app as Now Playing
#define AUDIOHEALOFF STATEDIR "/audioheal.off" // exists = never restart the audio daemon by itself (a tap in the mixer still can)
#define WEBPAGESOFF STATEDIR "/webpages.off" // exists = web audio gets no page of its own (only the Now Playing page)
#define REALSTATEOFF STATEDIR "/realstate.off" // exists = show what MediaRemote says instead of the app's own state
#define DIRECTOFF STATEDIR "/direct.off" // exists = let Apple send presses for swiped-to pages
#define REALPATHON STATEDIR "/realpath.on" // exists = point the selected page at the app's real player path

typedef void (^MRArrayBlock)(NSArray *objects);
typedef void (^MRIntBlock)(int pid);

extern void MRMediaRemoteGetNowPlayingClients(dispatch_queue_t queue, MRArrayBlock block);
extern id MRMediaRemoteGetLocalOrigin(void);
extern void MRMediaRemoteGetPlayersForClient(id client, id origin, dispatch_queue_t queue, MRArrayBlock block);
extern void MRMediaRemoteGetNowPlayingApplicationPID(dispatch_queue_t queue, MRIntBlock block);

extern void MRMediaRemoteRegisterForNowPlayingNotifications(dispatch_queue_t queue);
extern NSString *MRNowPlayingClientGetBundleIdentifier(id client);
extern NSString *MRNowPlayingClientGetParentAppBundleIdentifier(id client);
extern NSString *MRNowPlayingClientGetDisplayName(id client);
extern int MRNowPlayingClientGetProcessIdentifier(id client);
extern NSString *MRNowPlayingPlayerGetIdentifier(id player);
extern NSString *kMRMediaRemoteActivePlayerPathsDidChange;
typedef void (^MRStateBlock)(unsigned int state);
static void (*pGetPlaybackStateForPlayer)(id path, dispatch_queue_t queue, MRStateBlock block);
static void (*pGetNowPlayingInfo)(dispatch_queue_t queue, void (^block)(id info));
// one player's info: (path, include artwork, queue, block), the same on iOS 17.0, 18.6 and 26.6 (checked in the code)
static void (*pGetNowPlayingInfoForPlayer)(id path, Boolean artwork, dispatch_queue_t queue, void (^block)(id info));
typedef void (^MRResultBlock)(id result);
static Boolean (*pSendCommand)(unsigned int cmd, NSDictionary *opts);
static void (*pSetElapsedTime)(double elapsed); // mixer seek (to the Now Playing app)
// (command, options, origin, bundle ID, app options, queue, completion); app options 1 = launch the app
// first. Same 7 arguments on iOS 14, 15 and 17. Used to play the last-played app when it is closed.
static Boolean (*pSendCommandToApp)(unsigned int cmd, CFDictionaryRef options, void *origin, CFStringRef bundle,
                                    unsigned int appOptions, dispatch_queue_t queue, void (^completion)(id));
// 1.7.11 test: drop a stale web Now Playing client. Signatures read from iOS 17.0 disassembly:
// MRMediaRemoteRemoveClientForOrigin(client, origin, queue, completion).
typedef void (^MRAnyBlock)(id x);
static void (*pSetOverriddenNowPlayingApplication)(NSString *bundleID);
static NSString *overriddenBundle;
static Boolean (*pSendCommandToPlayerWithResult)(unsigned int cmd, NSDictionary *opts, id path, unsigned long appOptions, dispatch_queue_t queue, MRResultBlock block);
static Boolean (*pSendCommandToPlayer)(unsigned int cmd, NSDictionary *opts, id path, unsigned long appOptions, dispatch_queue_t queue, void (^block)(unsigned int err, id statuses));
static Boolean msSendCommandToPlayerOld(unsigned int cmd, NSDictionary *opts, id path, unsigned long appOptions, dispatch_queue_t queue, MRResultBlock block) {
    return pSendCommandToPlayer(cmd, opts, path, appOptions, queue, ^(unsigned int err, id statuses) {
        if (err) NSLog(@"[Mixer] send cmd %u error %u", cmd, err);
        if (block) block(nil);
    });
}
@interface MRPlayerPath : NSObject
- (instancetype)initWithOrigin:(id)origin client:(id)client player:(id)player;
@end

static typeof(MRMediaRemoteGetNowPlayingClients) *pGetNowPlayingClients;
static typeof(MRMediaRemoteGetLocalOrigin) *pGetLocalOrigin;
static typeof(MRMediaRemoteGetPlayersForClient) *pGetPlayersForClient;
static typeof(MRMediaRemoteGetNowPlayingApplicationPID) *pGetNowPlayingApplicationPID;
static typeof(MRMediaRemoteRegisterForNowPlayingNotifications) *pRegisterForNowPlayingNotifications;
static typeof(MRNowPlayingClientGetBundleIdentifier) *pClientGetBundleIdentifier;
static typeof(MRNowPlayingClientGetParentAppBundleIdentifier) *pClientGetParentAppBundleIdentifier;
static typeof(MRNowPlayingClientGetDisplayName) *pClientGetDisplayName;
static typeof(MRNowPlayingClientGetProcessIdentifier) *pClientGetProcessIdentifier;
static typeof(MRNowPlayingPlayerGetIdentifier) *pPlayerGetIdentifier;
static NSString *activePlayerPathsNotificationName;
static NSString *nowPlayingInfoNotificationName = @"kMRMediaRemoteNowPlayingInfoDidChangeNotification";

static dispatch_queue_t fileq;
static dispatch_queue_t mrq;
static NSArray<NSDictionary *> *appList;
static BOOL msStarted; // set once %ctor got through its checks (guards refreshAppList)
static BOOL ccVisible;
static NSMutableDictionary *pressedState; // bundle -> @[@(1 playing|2 paused), @(time)] from the last press
static NSMutableArray<NSString *> *msGroupPaused; // the apps the last universal pause paused, resumed together
static NSString *msSingleAnchor; // after a single-app tap, the one app universal play/pause acts on
static BOOL msInFanOut; // main queue: the fan-out's own sends must not break the group they belong to
static void msGroupBreak(NSString *b) {
    if (msInFanOut) return;
    msGroupPaused = nil;
    if (b.length) msSingleAnchor = [b copy];
}
static NSDictionary *sessionPlaying;
static NSString *ccHead; // page 0 app for this Control Center opening (captured once, cleared on close)
static NSString *baseNowPlaying;
static BOOL baseNowPlayingKnown;
static NSString *stockOwnerBundle;
static NSDictionary *webkitParentByPID;
static NSMutableDictionary *stoppedStreams; // bundle -> stop time; playback state trails the press by seconds
@class MSMixerView;
static __weak MSMixerView *activeMixerView;
static NSHashTable *shownMixerViews; // every mixer showing now (Mixer Volumes in Control Center plus an expanded one)


static NSDictionary *msPrefsCache;

// Play and Pause All (off by default): play/pause with no app named acts on every player, and
// RemoteCompanion's bare play/pause commands do the same (msPlaybackAll). Read from any thread by the hooks.
static volatile BOOL msPlayAllOn;
static void msInstallPlayAllHooks(void);
static void msReloadPrefs(void) {
    CFPreferencesAppSynchronize(CFSTR("com.goldenappleguy.mixer"));
    CFDictionaryRef values = CFPreferencesCopyMultiple(NULL, CFSTR("com.goldenappleguy.mixer"), kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    NSDictionary *prefs = values ? CFBridgingRelease(values) : @{};
    // The app lists must be lists: the settings page counts them, and a damaged value (a hand edit) would stop it.
    // Remove one that isn't, as if it was never set.
    BOOL fixed = NO;
    for (NSString *key in @[@"MixWhitelist", @"MixBlacklist", @"HiddenApps", @"MixerAlwaysApps", @"AutoSoloApps"]) {
        if (!prefs[key] || [prefs[key] isKindOfClass:NSArray.class]) continue;
        CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, CFSTR("com.goldenappleguy.mixer"));
        fixed = YES;
    }
    if (fixed) {
        CFPreferencesAppSynchronize(CFSTR("com.goldenappleguy.mixer"));
        values = CFPreferencesCopyMultiple(NULL, CFSTR("com.goldenappleguy.mixer"), kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        prefs = values ? CFBridgingRelease(values) : @{};
    }
    msPrefsCache = prefs;
    msPlayAllOn = [prefs[@"PlayPauseAll"] boolValue];
}

static id msPref(NSString *key) {
    if (!msPrefsCache) msReloadPrefs();
    return msPrefsCache[key];
}

#define MIXFILTERP "/var/mobile/Library/Caches/com.apple.audiomxd/mixfilter.plist"

// The audio parts run in the daemon that decides interruptions: audiomxd where it exists (iOS 17 and
// later), mediaserverd before that. They keep the session list, volumes and mix filter in its cache folder.
static NSString *msAudioDir(void) {
    static NSString *dir;
    if (!dir) dir = access("/usr/libexec/audiomxd", F_OK) == 0 ? @"/var/mobile/Library/Caches/com.apple.audiomxd"
                                                                : @"/var/mobile/Library/Caches/com.apple.mediaserverd";
    return dir;
}
static NSString *msSessionsPath(void) {
    return [msAudioDir() stringByAppendingPathComponent:@"sessions.plist"];
}

static NSString *msBoostPath(void) {
    return [msSessionsPath().stringByDeletingLastPathComponent stringByAppendingPathComponent:@"boost.plist"];
}

static NSString *msVolumesPath(void) {
    return [msSessionsPath().stringByDeletingLastPathComponent stringByAppendingPathComponent:@"volumes.plist"];
}

static NSDictionary *serviceParentByPID; // MediaPlayer service pid -> app, from MediaRemote's client list (replaced whole)
static void msWriteMixFilter(void) {
    id white = msPref(@"MixWhitelist"), black = msPref(@"MixBlacklist");
    NSArray *whitelist = [white isKindOfClass:[NSArray class]] ? white : @[];
    NSArray *blacklist = [black isKindOfClass:[NSArray class]] ? black : @[];
    // Only Chosen Apps (MixMode) on or off. The chosen list only counts in Chosen Apps. Settings from before
    // the switch existed had only the list: a list with apps in it starts on Chosen Apps, so nothing changes.
    id mode = msPref(@"MixMode");
    if (![mode respondsToSelector:@selector(integerValue)] && whitelist.count) {
        CFPreferencesSetAppValue(CFSTR("MixMode"), kCFBooleanTrue, CFSTR("com.goldenappleguy.mixer"));
        CFPreferencesAppSynchronize(CFSTR("com.goldenappleguy.mixer"));
        msReloadPrefs();
        mode = @YES;
    }
    if (![mode boolValue]) whitelist = @[];
    NSMutableSet *pathBundles = [NSMutableSet setWithArray:whitelist];
    [pathBundles addObjectsFromArray:blacklist];
    [pathBundles addObject:@"com.apple.mobilesafari"];
    NSMutableDictionary *appPaths = [NSMutableDictionary dictionary];
    // LSApplicationProxy only: SBApplicationController isn't safe to touch this early (1.5.1 called it from
    // the constructor and crashed SpringBoard at every launch -> safe mode)
    Class proxyClass = objc_getClass("LSApplicationProxy");
    for (NSString *bundle in pathBundles) {
        NSString *path = nil;
        @try {
            if (proxyClass && [proxyClass respondsToSelector:@selector(applicationProxyForIdentifier:)]) {
                id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyClass, @selector(applicationProxyForIdentifier:), bundle);
                if ([proxy respondsToSelector:@selector(bundleURL)]) path = [[proxy bundleURL] path];
            }
        } @catch (NSException *e) {}
        if (path.length) appPaths[bundle] = path;
    }
    id webAudio = msPref(@"MixWebAudio");
    NSInteger webAudioMode = [webAudio respondsToSelector:@selector(integerValue)] ? MAX(0, MIN(2, [webAudio integerValue])) : 0;
    id mixing = msPref(@"Mixing");
    // which app each MediaPlayer service process plays for (iOS leaves the service's sessions without a host),
    // so Chosen Apps and Never Mix apply to that app
    NSMutableDictionary *serviceApps = [NSMutableDictionary dictionary];
    NSDictionary *sp = serviceParentByPID;
    for (NSNumber *pid in sp) serviceApps[pid.stringValue] = sp[pid];
    NSDictionary *next = @{
        @"Mixing": @(![mixing respondsToSelector:@selector(boolValue)] || [mixing boolValue]),
        @"Whitelist": whitelist,
        @"Blacklist": blacklist,
        @"WebAudio": @(webAudioMode),
        @"AppPaths": [appPaths copy],
        @"ServiceApps": serviceApps,
        @"PhoneMic": @(MIXER_MIC && [msPref(@"PhoneMic") respondsToSelector:@selector(boolValue)] && [msPref(@"PhoneMic") boolValue]),
    };
    static NSDictionary *lastWritten;
    if (!lastWritten) lastWritten = [NSDictionary dictionaryWithContentsOfFile:@(MIXFILTERP)] ?: @{};
    // without audiomxd (iOS 14-16) the audio part reads it from mediaserverd's folder
    if (access("/usr/libexec/audiomxd", F_OK) != 0) {
        NSString *dir = msAudioDir();
        NSString *local = [dir stringByAppendingPathComponent:@"mixfilter.plist"];
        if (![[NSDictionary dictionaryWithContentsOfFile:local] isEqualToDictionary:next]) {
            [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            [next writeToFile:local atomically:YES];
        }
    }
    if ([next isEqualToDictionary:lastWritten]) return;
    if ([next writeToFile:@(MIXFILTERP) atomically:YES]) lastWritten = [next copy];
}

// Settings > Hidden Apps: no player page and no mixer row (audio still plays and mixes)
static BOOL msHidden(NSString *bundle) {
    id list = msPref(@"HiddenApps");
    return bundle.length && [list isKindOfClass:NSArray.class] && [list containsObject:bundle];
}

static double msPrefNumber(NSString *key, double fallback, double min, double max) {
    id value = msPref(key);
    return [value respondsToSelector:@selector(doubleValue)] ? MAX(min, MIN(max, [value doubleValue])) : fallback;
}

static BOOL msOff(void) {
    if (access(OFFPATH, F_OK) == 0) return YES;
    id enabled = msPref(@"Enabled");
    return [enabled respondsToSelector:@selector(boolValue)] && ![enabled boolValue];
}

static void mslog(NSString *fmt, ...);

// SpringBoard's memory footprint (what jetsam counts), to chase the 1 GB kill seen on the 12 mini
static double msFootprintMB(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return -1;
    return info.phys_footprint / 1048576.0;
}

static void mslog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (!s) return;
    NSDate *now = [NSDate date];
    int pid = getpid();
    dispatch_async(fileq, ^{
        static NSDateFormatter *df;
        if (!df) { df = [NSDateFormatter new]; df.dateFormat = @"HH:mm:ss.SSS"; }
        NSString *line = [NSString stringWithFormat:@"%@ [%d] %@", [df stringFromDate:now], pid, s];
        mxLogAppend(LOGPATH, line.UTF8String, 256 * 1024);
    });
}

static id realPathFor(NSString *bundle) {
    for (NSDictionary *item in appList) {
        if (![item[@"bundleID"] isEqualToString:bundle]) continue;
        Class cls = objc_getClass("MRPlayerPath");
        if (!cls || !pGetLocalOrigin || !item[@"client"] || !item[@"player"]) return nil;
        @try { return [[cls alloc] initWithOrigin:pGetLocalOrigin() client:item[@"client"] player:item[@"player"]]; }
        @catch (NSException *e) { mslog(@"realPath exception %@", e.name); return nil; }
    }
    return nil;
}


// Test: ask MediaRemote to treat the swiped-to app as Now Playing while its page is shown.
static void refreshAppList(void);

// the app's own state, published by the Mixer app helper (1 playing, 2 paused, 0 unknown).
static NSMutableDictionary<NSString *, NSNumber *> *stateTokens;
static NSDictionary *npInfoCache;
static NSTimeInterval npInfoAt;
// Subtitles for apps without the in-app helper (Music, web audio) come from MediaRemote's single global
// Now Playing info. never guess which app that info belongs to. Ask for the Now Playing app's pid,
// fetch the info, ask again; keep the info only if the same app owned Now Playing throughout, and file it
// under THAT app. (Before 1.7.8 the info was filed under Mixer's idea of the owner, which lagged
// overrides/pins and gave Discord Music's track, Apollo YouTube's title, etc.)
// Apple's MediaPlayer service plays for apps that use a MusicKit queue player (Apple Music Classical). Its audio
// sessions and its MediaRemote player carry the service's ID; Mixer shows them as the app they play for.
static NSString *const kPlayerService = @"com.apple.MediaPlayer.RemotePlayerService";
static void msSyncServiceVolumeFile(void);

static NSString *msNameOf(NSString *b);
// The audio session list, with the service's sessions under the app they play for (rawID keeps the
// service's ID, which MixerAudio still reads volumes by).
static NSArray *msLoadSessions(void) {
    NSArray *raw = [NSArray arrayWithContentsOfFile:msSessionsPath()];
    if (!raw) return nil;
    NSDictionary *parents = serviceParentByPID;
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:raw.count];
    for (NSDictionary *x in raw) {
        if (![x isKindOfClass:NSDictionary.class] || ![x[@"displayID"] isEqual:kPlayerService]) { [out addObject:x]; continue; }
        NSString *app = [x[@"host"] isKindOfClass:NSString.class] ? x[@"host"] : nil;
        if (!app.length) app = parents[x[@"pid"]];
        if (!app.length && [x[@"hostPID"] intValue] > 0 && NSThread.isMainThread) {
            @try {
                id ctl = [objc_getClass("SBApplicationController") performSelector:@selector(sharedInstance)];
                id a = [ctl respondsToSelector:@selector(applicationWithPid:)] ? ((id (*)(id, SEL, int))objc_msgSend)(ctl, @selector(applicationWithPid:), [x[@"hostPID"] intValue]) : nil;
                if ([a respondsToSelector:@selector(bundleIdentifier)]) app = [a performSelector:@selector(bundleIdentifier)];
            } @catch (NSException *e) {
            }
        }
        if (!app.length) { [out addObject:x]; continue; }
        NSMutableDictionary *m = [x mutableCopy];
        m[@"displayID"] = app;
        m[@"rawID"] = kPlayerService;
        [m removeObjectForKey:@"host"];
        [out addObject:m];
    }
    return out;
}

static NSMutableDictionary *npMetaByBundle; // main thread only: bundle -> {title, artist}
static NSMutableDictionary *npProgByBundle; // bundle -> {elapsed, duration, at, rate} from MediaRemote while Now Playing
static NSMutableDictionary *npArtByBundle; // main thread, bundle -> artwork NSData (from MediaRemote while that app was Now Playing)
static int npOwnerPID; // main thread: Now Playing pid, confirmed by two matching reads
static NSString *bundleForNPPID(int pid) {
    if (pid <= 0) return nil;
    for (NSDictionary *item in appList)
        if (![item[@"stock"] boolValue] && [item[@"pid"] intValue] == pid && [item[@"bundleID"] length]) return item[@"bundleID"];
    NSString *parent = webkitParentByPID[@(pid)];
    if (parent.length) return parent;
    NSArray *ss = msLoadSessions();
    for (NSDictionary *x in ss) {
        if ([x[@"pid"] intValue] != pid) continue;
        if ([x[@"host"] length]) return x[@"host"];
        if ([x[@"displayID"] length]) return x[@"displayID"]; // includes com.apple.WebKit.GPU for an unidentified browser
    }
    return nil;
}
// Files one MediaRemote info dictionary under an app: progress, artwork and title. Main thread.
static void msFileNPInfo(NSString *b, NSDictionary *inf, NSString *why) {
    if (!b.length || !inf) return;
    NSString *title = inf[@"title"] ?: inf[@"kMRMediaRemoteNowPlayingInfoTitle"];
    NSString *artist = inf[@"artist"] ?: inf[@"kMRMediaRemoteNowPlayingInfoArtist"];
    if (![title isKindOfClass:NSString.class] || !title.length) return;
    if (!npMetaByBundle) npMetaByBundle = [NSMutableDictionary dictionary];
    NSNumber *el = inf[@"kMRMediaRemoteNowPlayingInfoElapsedTime"], *du = inf[@"kMRMediaRemoteNowPlayingInfoDuration"];
    NSNumber *rt = inf[@"kMRMediaRemoteNowPlayingInfoPlaybackRate"];
    NSDate *ts = inf[@"kMRMediaRemoteNowPlayingInfoTimestamp"];
    if ([du isKindOfClass:NSNumber.class] && du.doubleValue > 0) {
        if (!npProgByBundle) npProgByBundle = [NSMutableDictionary dictionary];
        npProgByBundle[b] = @{@"elapsed": [el isKindOfClass:NSNumber.class] ? el : @0, @"duration": du,
                              @"at": @([ts isKindOfClass:NSDate.class] ? ts.timeIntervalSince1970 : NSDate.date.timeIntervalSince1970),
                              @"rate": [rt isKindOfClass:NSNumber.class] ? rt : @0};
    }
    NSData *art = inf[@"kMRMediaRemoteNowPlayingInfoArtworkData"] ?: inf[@"artworkData"];
    if ([art isKindOfClass:NSData.class] && art.length) {
        if (!npArtByBundle) npArtByBundle = [NSMutableDictionary dictionary];
        npArtByBundle[b] = art;
    }
    NSDictionary *meta = @{@"title": title, @"artist": [artist isKindOfClass:NSString.class] ? artist : @""};
    if (![npMetaByBundle[b] isEqualToDictionary:meta]) {
        npMetaByBundle[b] = meta;
        mslog(@"NP meta %@ (%@): %@ — %@", b, why, title, meta[@"artist"]);
    }
}
// Web audio pages: a browser's page reads its own WebKit player's info (title, artwork, progress), whether
// or not it is Now Playing. Main thread; at most once a second per browser.
static void msRefreshWebInfo(NSDictionary *item) {
    NSString *b = item[@"bundleID"];
    if (![item[@"web"] boolValue] || !b.length || !pGetNowPlayingInfoForPlayer || !pGetLocalOrigin) return;
    static NSMutableDictionary *at;
    if (!at) at = [NSMutableDictionary dictionary];
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - [at[b] doubleValue] < 1) return;
    at[b] = @(now);
    Class cls = objc_getClass("MRPlayerPath");
    id path = nil;
    @try { path = cls ? [[cls alloc] initWithOrigin:pGetLocalOrigin() client:item[@"client"] player:item[@"player"]] : nil; }
    @catch (NSException *e) { return; }
    if (!path) return;
    pGetNowPlayingInfoForPlayer(path, true, mrq, ^(id info) {
        NSDictionary *inf = [info isKindOfClass:NSDictionary.class] ? [info copy] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            msFileNPInfo(b, inf, @"web player");
            if (activeMixerView && ![(UIView *)activeMixerView isHidden]) [(id)activeMixerView performSelector:@selector(refresh)];
        });
    });
}
// When each browser's web audio last played (any thread). A paused browser keeps its page for a while: its audio
// session can't always be tied back to the browser once it stops (iOS 17.0 leaves the host attribution empty).
static NSMutableDictionary *msWebPlayedAt;
static void msWebPlayed(NSString *b) {
    if (!b.length) return;
    @synchronized([NSProcessInfo processInfo]) {
        if (!msWebPlayedAt) msWebPlayedAt = [NSMutableDictionary dictionary];
        msWebPlayedAt[b] = @(NSDate.date.timeIntervalSince1970);
    }
}
static BOOL msWebPlayedRecently(NSString *b) {
    @synchronized([NSProcessInfo processInfo]) { return NSDate.date.timeIntervalSince1970 - [msWebPlayedAt[b] doubleValue] < 30 * 60; }
}
static BOOL msIsWebPage(NSString *b) {
    for (NSDictionary *item in appList) if ([item[@"bundleID"] isEqualToString:b]) return [item[@"web"] boolValue];
    return NO;
}
static void refreshNPInfo(void) {
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - npInfoAt < 1) return;
    npInfoAt = now;
    if (!pGetNowPlayingInfo || !pGetNowPlayingApplicationPID) return;
    pGetNowPlayingApplicationPID(mrq, ^(int pidBefore) {
        pGetNowPlayingInfo(mrq, ^(id info) {
            NSDictionary *inf = [info isKindOfClass:NSDictionary.class] ? [info copy] : nil;
            pGetNowPlayingApplicationPID(mrq, ^(int pidAfter) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (inf) npInfoCache = inf;
                    if (!npMetaByBundle) npMetaByBundle = [NSMutableDictionary dictionary];
                    NSString *title = inf[@"title"] ?: inf[@"kMRMediaRemoteNowPlayingInfoTitle"];
                    if (pidBefore == pidAfter) npOwnerPID = pidAfter;
                    if (pidBefore != pidAfter) {
                        mslog(@"NP meta skipped: Now Playing moved during fetch (%d -> %d)", pidBefore, pidAfter);
                    } else if (pidBefore > 0 && title.length) {
                        NSString *b = bundleForNPPID(pidBefore);
                        if (!b) {
                            static int lastUnknown;
                            if (lastUnknown != pidBefore) { lastUnknown = pidBefore; mslog(@"NP meta: no app for pid %d", pidBefore); }
                        } else msFileNPInfo(b, inf, [NSString stringWithFormat:@"pid %d", pidBefore]);
                    }
                    if (activeMixerView && ![(UIView *)activeMixerView isHidden]) [(id)activeMixerView performSelector:@selector(refresh)];
                });
            });
        });
    });
}

// Apple Music's title and position while another app is Now Playing. MediaRemote's info covers only the Now
// Playing app, and Music has no in-app helper (it doesn't publish through MPNowPlayingInfoCenter), so a song
// change in a Music that wasn't Now Playing went unseen. MediaPlayer's system player is Music's own queue and
// says when its song changes; SpringBoard may read it (kTCCServiceMediaLibrary). Started the first time Music
// is listed. A crash while starting it leaves STARTING behind, and the next SpringBoard skips it.
#define MUSICWATCH_STARTING STATEDIR "/musicwatch.starting"
#define MUSICWATCH_OFF STATEDIR "/musicwatch.off"
@interface NSObject (MixerMediaItem)
- (id)valueForProperty:(NSString *)property;
@end
static id msSystemPlayer;
static int msRunningPID(NSString *bundle);
// The player's getters wait for Music to answer, and iOS starts a closed Music to do it. Starting an app needs
// SpringBoard's main thread, so asking from that thread froze SpringBoard until the launch watchdog gave up
// (stopping Music from the mixer did it). So: ask only while Music is running, and never on the main thread.
static void msMusicRead(NSString *why) {
    static dispatch_queue_t q;
    static BOOL reading, again; // main thread
    id p = msSystemPlayer;
    if (!p || msRunningPID(@"com.apple.Music") <= 0) return;
    if (reading) { again = YES; return; }
    reading = YES;
    if (!q) q = dispatch_queue_create("com.goldenappleguy.mixer.music", DISPATCH_QUEUE_SERIAL);
    dispatch_async(q, ^{
        NSString *title = nil, *artist = nil;
        NSNumber *duration = nil;
        double elapsed = 0;
        NSInteger state = 0;
        @try {
            id item = [p performSelector:@selector(nowPlayingItem)];
            if ([item respondsToSelector:@selector(valueForProperty:)]) {
                title = [item valueForProperty:@"title"];
                artist = [item valueForProperty:@"artist"];
                duration = [item valueForProperty:@"playbackDuration"];
                elapsed = ((double (*)(id, SEL))objc_msgSend)(p, @selector(currentPlaybackTime));
                state = ((NSInteger (*)(id, SEL))objc_msgSend)(p, @selector(playbackState)); // 1 playing
            }
        } @catch (NSException *e) {
            mslog(@"MUSIC read exception %@", e.name);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            reading = NO;
            if ([title isKindOfClass:NSString.class] && title.length) {
                if (!npMetaByBundle) npMetaByBundle = [NSMutableDictionary dictionary];
                NSDictionary *meta = @{@"title": title, @"artist": [artist isKindOfClass:NSString.class] ? artist : @""};
                if (![npMetaByBundle[@"com.apple.Music"] isEqualToDictionary:meta]) {
                    npMetaByBundle[@"com.apple.Music"] = meta;
                    [npArtByBundle removeObjectForKey:@"com.apple.Music"]; // the old song's cover; MediaRemote refills it
                    mslog(@"MUSIC %@: %@ — %@", why, title, meta[@"artist"]);
                }
                if ([duration isKindOfClass:NSNumber.class] && duration.doubleValue > 0 && isfinite(elapsed)) {
                    if (!npProgByBundle) npProgByBundle = [NSMutableDictionary dictionary];
                    npProgByBundle[@"com.apple.Music"] = @{@"elapsed": @(MAX(0, elapsed)), @"duration": duration,
                                                           @"at": @(NSDate.date.timeIntervalSince1970), @"rate": @(state == 1 ? 1 : 0)};
                }
                if (activeMixerView && ![(UIView *)activeMixerView isHidden]) [(id)activeMixerView performSelector:@selector(refresh)];
            }
            if (again) { again = NO; msMusicRead(@"state"); }
        });
    });
}
static void msMusicWatchStart(void) {
    static BOOL tried;
    if (tried || !NSThread.isMainThread) return;
    tried = YES;
    if (access(MUSICWATCH_OFF, F_OK) == 0) { mslog(@"MUSIC watch off (switch file)"); return; }
    if (access(MUSICWATCH_STARTING, F_OK) == 0) {
        mslog(@"MUSIC watch skipped: SpringBoard stopped while starting it last time");
        [@"" writeToFile:@MUSICWATCH_OFF atomically:YES encoding:NSUTF8StringEncoding error:nil];
        unlink(MUSICWATCH_STARTING);
        return;
    }
    [@"" writeToFile:@MUSICWATCH_STARTING atomically:YES encoding:NSUTF8StringEncoding error:nil];
    @try {
        dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer", RTLD_NOW);
        Class c = NSClassFromString(@"MPMusicPlayerController");
        msSystemPlayer = [c respondsToSelector:@selector(systemMusicPlayer)] ? [c performSelector:@selector(systemMusicPlayer)] : nil;
        if (msSystemPlayer) {
            [msSystemPlayer performSelector:@selector(beginGeneratingPlaybackNotifications)];
            for (NSString *name in @[@"MPMusicPlayerControllerNowPlayingItemDidChangeNotification", @"MPMusicPlayerControllerPlaybackStateDidChangeNotification"]) {
                NSString *why = [name containsString:@"Item"] ? @"song" : @"state";
                [[NSNotificationCenter defaultCenter] addObserverForName:name object:msSystemPlayer queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
                    msMusicRead(why);
                }];
            }
            msMusicRead(@"start");
        }
        mslog(@"MUSIC watch %@", msSystemPlayer ? @"started" : @"unavailable");
    } @catch (NSException *e) {
        mslog(@"MUSIC watch exception %@", e.name);
    }
    // SpringBoard survived the start: clear the marker a little later (a crash can come a moment after)
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ unlink(MUSICWATCH_STARTING); });
}

static int msRunningPID(NSString *bundle);
static NSDictionary *metaFor(NSString *bundle) {
    // the container scan (every app's Documents folder) runs on a background queue; callers get
    // the last result at once, and an open mixer refreshes when a scan finds something new.
    static NSDictionary *cache;
    static NSTimeInterval scannedAt;
    static BOOL scanning;
    static dispatch_queue_t scanq;
    if (!scanq) scanq = dispatch_queue_create("com.goldenappleguy.mixer.metascan", DISPATCH_QUEUE_SERIAL);
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (!scanning && now - scannedAt > 3) {
        scanning = YES;
        scannedAt = now;
        dispatch_async(scanq, ^{
            NSMutableDictionary *m = [NSMutableDictionary dictionary];
            @try {
                NSString *base = @"/var/mobile/Containers/Data/Application";
                for (NSString *uuid in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:base error:nil]) {
                    NSString *p = [NSString stringWithFormat:@"%@/%@/Documents/mixer-meta.plist", base, uuid];
                    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
                    NSString *b = d[@"bundle"];
                    if ([b isKindOfClass:NSString.class] && b.length) {
                        // newest writer wins when several rows are stale
                        if (!m[b] || [d[@"updated"] doubleValue] > [m[b][@"updated"] doubleValue]) m[b] = d;
                    }
                }
            } @catch (NSException *e) {}
            NSDictionary *found = [m copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                scanning = NO;
                BOOL changed = cache ? ![cache isEqualToDictionary:found] : found.count > 0;
                cache = found;
                if (changed && activeMixerView && ![(UIView *)activeMixerView isHidden]) [(id)activeMixerView performSelector:@selector(refresh)];
            });
        });
    }
    NSDictionary *d = cache[bundle];
    // stale metadata is worse than none: 10 minutes without a rewrite means the app moved on
    if (d && NSDate.date.timeIntervalSince1970 - [d[@"updated"] doubleValue] < 600) return d;
    // stale titles are dropped, but what the app's commands allow holds while the same app process runs
    // (a paused app stops rewriting the file)
    NSMutableDictionary *caps = nil;
    if (d && msRunningPID(bundle) > 0) {
        for (NSString *k in @[@"canPause", @"canStop", @"canSeek", @"skipBack", @"skipForward"]) {
            if (!d[k]) continue;
            if (!caps) caps = [(npMetaByBundle[bundle] ?: @{}) mutableCopy];
            caps[k] = d[k];
        }
    }
    if (caps) return caps;
    // no helper data (Music, other Apple players, web audio): use what MediaRemote reported while
    // THIS app owned Now Playing (filed by refreshNPInfo), or nothing
    return npMetaByBundle[bundle];
}

static uint64_t appState(NSString *bundle) {
    if (!bundle) return 0;
    if (!stateTokens) stateTokens = [NSMutableDictionary dictionary];
    NSNumber *t = stateTokens[bundle];
    if (!t) {
        int token = -1;
        NSString *name = [@"com.goldenappleguy.mixer.state." stringByAppendingString:bundle];
        if (notify_register_check(name.UTF8String, &token) != NOTIFY_STATUS_OK) return 0;
        stateTokens[bundle] = t = @(token);
        int dtoken;
        notify_register_dispatch(name.UTF8String, &dtoken, dispatch_get_main_queue(), ^(int x) {
            uint64_t v = 0;
            notify_get_state(token, &v);
            mslog(@"app state %@ = %llu", bundle, v);
            if (activeMixerView) [(id)activeMixerView performSelector:@selector(refresh)];
            refreshAppList(); // playback-state changes can suppress or restore compact pages too
        });
    }
    uint64_t v = 0;
    notify_get_state(t.intValue, &v);
    return v;
}
static BOOL msIsWebPage(NSString *b);
static void applyOverride(NSString *bundle) {
    if (!pSetOverriddenNowPlayingApplication) return;
    // a browser page needs no override (its commands go to its own WebKit player): the last app's is cleared, so it
    // doesn't stay Now Playing behind the browser's page
    if (bundle && msIsWebPage(bundle)) bundle = nil;
    if (bundle && access(OVERRIDEOFF, F_OK) == 0) bundle = nil;
    if ((bundle == overriddenBundle) || [bundle isEqualToString:overriddenBundle]) return;
    @try {
        // an app playing through Apple's MediaPlayer service is Now Playing as the service
        NSString *target = bundle;
        for (NSDictionary *item in appList) if ([item[@"service"] boolValue] && [item[@"bundleID"] isEqualToString:bundle]) { target = kPlayerService; break; }
        pSetOverriddenNowPlayingApplication(target);
        mslog(@"OVERRIDE %@ (was %@)%@", bundle ?: @"cleared", overriddenBundle ?: @"none", target != bundle ? @" via the MediaPlayer service" : @"");
        overriddenBundle = [bundle copy];
        if (bundle) {
            // Ask the app (Mixer app helper) to report its state again, then refresh the page.
            NSString *name = [@"com.goldenappleguy.mixer.republish." stringByAppendingString:bundle];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                notify_post(name.UTF8String);
                mslog(@"republish requested from %@", bundle);
            });
        }
    } @catch (NSException *e) { mslog(@"override exception %@", e.name); }
}



static BOOL msPidAlive(int pid) {
    if (pid <= 0) return YES; // auxiliary sessions report no pid; they are not stale proof either way
    return kill(pid, 0) == 0;
}


// ==== Solo prompt ====
// Presentation and interaction are a portrait-only port of Confirm Rotate Reborn's button.
static UIWindow *soloWindow;
static UIView *soloButton;
static NSString *soloCandidate;
static NSString *soloCandidateApp; // the app behind the candidate (the browser for web audio), stored in Auto-Solo Apps
// Now Playing pin: with mixed streams mediaserverd's interruption-based ownership never transfers,
// so ownership flip-flops between concurrent players. The pin makes the newest stream deterministic.
static NSString *npPin;
// May the pin touch the override? Never clobber a user-driven (swipe) or mixer override:
// the pin only writes when nothing is overridden or the current override IS the pin itself.
static BOOL pinMayApply(void) {
    if (!overriddenBundle) return YES;
    if (npPin && [overriddenBundle isEqualToString:npPin]) return YES;
    return NO;
}
static NSMutableSet *soloPlayingBefore;
static NSMutableDictionary *soloLastPlayingAt;
static NSDictionary *soloLastPlayingSet;
static NSMutableDictionary *soloSuppressUntil;
static BOOL soloShown;
static NSUInteger soloHideToken;
static NSUInteger soloAutoToken;
static NSUInteger soloShowToken;
static CAShapeLayer *soloRing;

@interface MSSoloWindow : UIWindow
@end
@implementation MSSoloWindow
// Only the button takes touches; everything else falls through to what is underneath.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return (hit == self || hit == self.rootViewController.view) ? nil : hit;
}
@end

static double soloPrefNumber(NSString *key, double fallback, double min, double max) {
    return msPrefNumber(key, fallback, min, max);
}
static BOOL soloAuto(void) {
    return soloPrefNumber(@"AutoSolo", 0, 0, 1) != 0;
}
static BOOL soloTapToCancel(void) {
    return soloPrefNumber(@"SoloTapToCancel", 1, 0, 1) != 0;
}
static double soloHideAfter(void) {
    return soloPrefNumber(@"SoloHideAfter", 5, 1, 15);
}
static double soloAutoAfter(void) {
    return soloPrefNumber(@"AutoSoloAfter", 3, 1, 10);
}
static BOOL soloHaptics(void) {
    return soloPrefNumber(@"SoloHaptics", 1, 0, 1) != 0;
}
static void soloHaptic(UIImpactFeedbackStyle style) {
    if (soloHaptics()) [[[UIImpactFeedbackGenerator alloc] initWithStyle:style] impactOccurred];
}
static UIUserInterfaceStyle soloThemeStyle(void) {
    NSInteger theme = (NSInteger)round(soloPrefNumber(@"SoloTheme", 0, 0, 2));
    return theme == 1 ? UIUserInterfaceStyleLight : theme == 2 ? UIUserInterfaceStyleDark : UIUserInterfaceStyleUnspecified;
}
static UIColor *soloAccentColor(void) {
    return CRIconColorFor(msPref(@"SoloIconColor"), msPref(@"SoloIconCustomColor"));
}
static CGColorRef soloResolvedCGColor(UIColor *color, UIView *view) {
    UITraitCollection *traits = view ? view.traitCollection : [UITraitCollection currentTraitCollection];
    NSInteger theme = (NSInteger)round(soloPrefNumber(@"SoloTheme", 0, 0, 2));
    if (theme) traits = [UITraitCollection traitCollectionWithTraitsFromCollections:@[traits, [UITraitCollection traitCollectionWithUserInterfaceStyle:soloThemeStyle()]]];
    return [color resolvedColorWithTraitCollection:traits].CGColor;
}

static UIWindowScene *soloScene(void) {
    id app = [UIApplication sharedApplication];
    id manager = [app respondsToSelector:@selector(windowSceneManager)] ? [app performSelector:@selector(windowSceneManager)] : nil;
    id scene = [manager respondsToSelector:@selector(embeddedDisplayWindowScene)] ? [manager performSelector:@selector(embeddedDisplayWindowScene)] : nil;
    if ([scene isKindOfClass:[UIWindowScene class]]) return scene;
    for (UIScene *candidate in [UIApplication sharedApplication].connectedScenes) {
        if ([candidate isKindOfClass:[UIWindowScene class]]) return (UIWindowScene *)candidate;
    }
    return nil;
}

static void soloCancelAuto(void) {
    soloAutoToken++;
    [soloRing removeAllAnimations];
    [soloRing removeFromSuperlayer];
    soloRing = nil;
}

static void soloHide(BOOL animated);

static void soloScheduleHide(NSTimeInterval delay) {
    NSUInteger token = ++soloHideToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (token != soloHideToken || !soloShown) return;
        mslog(@"solo auto-hide");
        soloHide(YES);
    });
}

static void soloHide(BOOL animated) {
    soloHideToken++;
    soloCancelAuto();
    if (!soloShown) {
        soloCandidate = nil; soloCandidateApp = nil;
        return;
    }
    soloShown = NO;
    UIView *button = soloButton;
    UIWindow *window = soloWindow;
    void (^finish)(void) = ^{
        if (soloShown) return;
        [button removeFromSuperview];
        window.hidden = YES;
        if (soloButton == button) soloButton = nil;
    };
    if (animated) {
        CGAffineTransform t = button.transform;
        [UIView animateWithDuration:0.1 animations:^{
            button.alpha = 0;
            button.transform = CGAffineTransformScale(t, 0.7, 0.7);
        } completion:^(BOOL done) { finish(); }];
    } else {
        finish();
    }
    soloCandidate = nil; soloCandidateApp = nil;
}

// Live streams (ATC radio) turn off pause; the app's own command list (from the in-app helper) says so,
// and stop takes its place when the app offers it. 1 pause, 3 stop.
static unsigned int msPauseCommandFor(NSString *b) {
    NSDictionary *m = b.length ? metaFor(b) : nil;
    if ([m[@"canPause"] isKindOfClass:NSNumber.class] && ![m[@"canPause"] boolValue] && [m[@"canStop"] boolValue]) return 3;
    return 1;
}

static void soloPauseOthers(NSString *candidate) {
    if (!soloLastPlayingSet) return;
    NSMutableArray *targets = [NSMutableArray array];
    for (NSString *b in soloLastPlayingSet) {
        if (candidate && [b isEqualToString:candidate]) continue;
        [targets addObject:b];
    }
    mslog(@"solo %@: pausing %@", candidate, targets);
    // no recursion: each target gets override-then-pause at staggered times; override cleared at the end
    for (NSUInteger i = 0; i < targets.count; i++) {
        NSString *d = targets[i];
        id path = realPathFor(d);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((i * 0.7) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            applyOverride(d);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                unsigned int pc = msPauseCommandFor(d);
                if (pSendCommandToPlayer && pSendCommand) { pSendCommand(pc, nil); return; } // iOS 14: plain, after the override
                if (!pSendCommandToPlayerWithResult) return;
                if (path) pSendCommandToPlayerWithResult(pc, nil, path, 0, mrq, ^(id r) {});
                else pSendCommandToPlayerWithResult(pc, nil, nil, 0, mrq, ^(id r) {});
            });
        });
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((targets.count * 0.7 + 0.5) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        applyOverride(nil);
    });
}

static void soloConfirm(void) {
    if (!soloShown) return;
    mslog(@"solo confirmed for %@", soloCandidate);
    soloHaptic(UIImpactFeedbackStyleMedium);
    NSString *candidate = [soloCandidate copy];
    soloHide(YES);
    soloPauseOthers(candidate);
}

static void soloCancel(void) {
    if (!soloShown) return;
    mslog(@"solo cancelled for %@", soloCandidate);
    soloHaptic(UIImpactFeedbackStyleLight);
    soloHide(YES);
}

static void soloSetAutoListed(NSString *bundle, BOOL add) {
    if (!bundle.length) return;
    id existing = msPref(@"AutoSoloApps");
    NSMutableArray *list = [existing isKindOfClass:[NSArray class]] ? [existing mutableCopy] : [NSMutableArray array];
    [list removeObject:bundle];
    [list removeObject:@"com.apple.WebKit.GPU"]; // web entries are stored under the browser, never the shared WebKit ID
    if (add) [list addObject:bundle];
    CFPreferencesSetAppValue(CFSTR("AutoSoloApps"), (__bridge CFArrayRef)list, CFSTR("com.goldenappleguy.mixer"));
    CFPreferencesAppSynchronize(CFSTR("com.goldenappleguy.mixer"));
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.goldenappleguy.mixer/changed"), NULL, NULL, YES);
}

static void soloConfirmAndAutoList(void) {
    if (!soloShown) return;
    NSString *candidate = [soloCandidate copy];
    if (!candidate.length) {
        mslog(@"solo long press ignored without a candidate");
        soloHide(YES);
        return;
    }
    mslog(@"solo long press: always solo %@", candidate);
    // web audio whose app is unknown is soloed this once but not listed (the shared WebKit ID
    // would match every browser and can't be shown in Settings)
    NSString *listID = soloCandidateApp.length ? soloCandidateApp : ([candidate isEqualToString:@"com.apple.WebKit.GPU"] ? nil : candidate);
    if (listID) soloSetAutoListed(listID, YES);
    else mslog(@"solo long press: app unknown, not listed");
    if (soloHaptics()) [[[UINotificationFeedbackGenerator alloc] init] notificationOccurred:UINotificationFeedbackTypeSuccess];
    soloHide(YES);
    soloPauseOthers(candidate);
}

@interface MSSoloGestures : NSObject
@end
@implementation MSSoloGestures {
    CGPoint _startCenter;
}
- (void)tapped:(UITapGestureRecognizer *)gesture {
    if (soloAuto() && soloTapToCancel()) soloCancel();
    else soloConfirm();
}
- (void)longPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) soloConfirmAndAutoList();
}
- (void)panned:(UIPanGestureRecognizer *)gesture {
    UIView *button = gesture.view;
    UIView *container = button.superview;
    CGPoint translation = [gesture translationInView:container];
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
            _startCenter = button.center;
            soloCancelAuto();
            soloHideToken++;
            break;
        case UIGestureRecognizerStateChanged:
            button.center = CGPointMake(_startCenter.x + translation.x, _startCenter.y + translation.y);
            break;
        default: {
            CGPoint velocity = [gesture velocityInView:container];
            CGFloat distance = hypot(translation.x, translation.y), speed = hypot(velocity.x, velocity.y);
            if (gesture.state == UIGestureRecognizerStateEnded && (distance > 60 || speed > 600)) {
                CGFloat dx = speed > 1 ? velocity.x / speed : translation.x / MAX(distance, 1);
                CGFloat dy = speed > 1 ? velocity.y / speed : translation.y / MAX(distance, 1);
                mslog(@"solo swiped away");
                soloShown = NO;
                soloHideToken++;
                UIWindow *window = soloWindow;
                [UIView animateWithDuration:0.2 animations:^{
                    button.center = CGPointMake(button.center.x + dx * 300, button.center.y + dy * 300);
                    button.alpha = 0;
                } completion:^(BOOL done) {
                    [button removeFromSuperview];
                    if (!soloShown) window.hidden = YES;
                    if (soloButton == button) soloButton = nil;
                }];
                soloCandidate = nil; soloCandidateApp = nil;
            } else {
                [UIView animateWithDuration:0.25 delay:0 usingSpringWithDamping:0.7 initialSpringVelocity:0 options:UIViewAnimationOptionAllowUserInteraction animations:^{
                    button.center = self->_startCenter;
                } completion:nil];
                soloScheduleHide(soloHideAfter());
            }
            break;
        }
    }
}
@end
static MSSoloGestures *soloGestures;

static UIView *soloMakeButton(void) {
    CGFloat size = round(soloPrefNumber(@"SoloSize", 72, 44, 96));
    BOOL rounded = soloPrefNumber(@"SoloShape", 0, 0, 1) == 1;
    UIView *button = [[UIView alloc] initWithFrame:CGRectMake(0, 0, size, size)];
    button.overrideUserInterfaceStyle = soloThemeStyle();
    BOOL cancels = soloAuto() && soloTapToCancel();
    CRBuildButtonLookWithSymbol(button, size, rounded, soloAccentColor(), CRBackgroundColorFor(msPref(@"SoloBackground"), msPref(@"SoloBackgroundColor")),
                                cancels ? @"Mix?" : @"Solo?", cancels ? @"slider.vertical.3" : @"speaker.wave.2.fill");

    if (!soloGestures) soloGestures = [MSSoloGestures new];
    UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:soloGestures action:@selector(longPressed:)];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:soloGestures action:@selector(tapped:)];
    [tap requireGestureRecognizerToFail:longPress];
    [button addGestureRecognizer:tap];
    [button addGestureRecognizer:longPress];
    [button addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:soloGestures action:@selector(panned:)]];

    button.accessibilityLabel = cancels ? @"Keep mixing" : @"Solo this app";
    button.isAccessibilityElement = YES;
    button.accessibilityTraits = UIAccessibilityTraitButton;
    return button;
}

static void soloStartAuto(UIView *button) {
    if (!soloAuto()) return;
    CGFloat size = button.bounds.size.width;
    double delay = soloAutoAfter();
    CGFloat width = MAX(2.5, round(size * 0.05));
    CGRect ringRect = CGRectInset(button.bounds, width / 2, width / 2);
    UIBezierPath *path;
    if (soloPrefNumber(@"SoloShape", 0, 0, 1) == 1) {
        path = [UIBezierPath bezierPathWithRoundedRect:ringRect cornerRadius:size * 0.25 - width / 2];
    } else {
        path = [UIBezierPath bezierPathWithArcCenter:CGPointMake(size / 2, size / 2) radius:ringRect.size.width / 2
                                          startAngle:-M_PI_2 endAngle:3 * M_PI_2 clockwise:YES];
    }
    soloRing = [CAShapeLayer layer];
    soloRing.path = path.CGPath;
    soloRing.fillColor = nil;
    soloRing.strokeColor = soloResolvedCGColor(soloAccentColor(), button);
    soloRing.lineWidth = width;
    soloRing.lineCap = kCALineCapRound;
    soloRing.strokeEnd = 1;
    [button.layer addSublayer:soloRing];
    CABasicAnimation *fill = [CABasicAnimation animationWithKeyPath:@"strokeEnd"];
    fill.fromValue = @0;
    fill.toValue = @1;
    fill.duration = delay;
    [soloRing addAnimation:fill forKey:@"countdown"];

    NSUInteger token = ++soloAutoToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (token != soloAutoToken || !soloShown) return;
        mslog(@"auto-solo countdown");
        soloConfirm();
    });
}

static CGPoint soloButtonCenter(CGFloat size) {
    CGRect bounds = [UIScreen mainScreen].bounds;
    CGFloat w = bounds.size.width, h = bounds.size.height;
    double x = soloPrefNumber(@"SoloPositionX", 50, 0, 100);
    double y;
    id yValue = msPref(@"SoloPositionY");
    if ([yValue respondsToSelector:@selector(doubleValue)]) {
        y = MAX(0, MIN(100, [yValue doubleValue]));
    } else {
        id oldValue = msPref(@"SoloPosition");
        y = [oldValue respondsToSelector:@selector(doubleValue)] ? round(([oldValue doubleValue] + size / 2) / h * 100) : 12;
        y = MAX(0, MIN(100, y));
    }
    CGPoint center = CGPointMake(w * x / 100, h * y / 100);
    CGFloat inset = size / 2 + 12;
    center.x = MAX(inset, MIN(w - inset, center.x));
    center.y = MAX(inset, MIN(h - inset, center.y));
    return center;
}

static void soloShow(NSString *bundle, NSString *appName) {
    UIWindowScene *scene = soloScene();
    if (!scene) return;
    if (soloShown) soloHide(NO);

    if (!soloWindow) {
        soloWindow = [[MSSoloWindow alloc] initWithWindowScene:scene];
        soloWindow.windowLevel = UIWindowLevelAlert + 3200.0;
        soloWindow.backgroundColor = UIColor.clearColor;
        UIViewController *root = [UIViewController new];
        root.view.backgroundColor = UIColor.clearColor;
        soloWindow.rootViewController = root;
    }
    soloWindow.frame = [UIScreen mainScreen].bounds;
    soloWindow.hidden = NO;
    UIView *rootView = soloWindow.rootViewController.view;
    rootView.frame = soloWindow.bounds;
    for (UIView *v in [rootView.subviews copy]) [v removeFromSuperview];

    UIView *button = soloMakeButton();
    CGFloat size = button.bounds.size.width;
    button.center = soloButtonCenter(size);
    button.transform = CGAffineTransformMakeScale(0.6, 0.6);
    button.alpha = 0;
    [rootView addSubview:button];
    soloButton = button;
    soloCandidate = [bundle copy];
    soloShown = YES;
    mslog(@"solo prompt shown for %@", bundle);

    CGFloat opacity = round(soloPrefNumber(@"SoloOpacity", 100, 20, 100)) / 100.0;
    [UIView animateWithDuration:0.12 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0 options:UIViewAnimationOptionAllowUserInteraction animations:^{
        button.alpha = opacity;
        button.transform = CGAffineTransformIdentity;
    } completion:nil];

    soloStartAuto(button);
    soloScheduleHide(soloAuto() ? soloAutoAfter() + 1 : soloHideAfter());
}

static NSSet *msPlayingBundles(void);

// each app's real audio state from the session list (displayID -> @YES playing / @NO paused), for the page's
// play/pause button when the app's own helper state is unknown (Music) and for page 0, which had no correction.

// RemoteCompanion add-on state: com.goldenappleguy.mixer.playing holds how many apps are playing, and
// com.goldenappleguy.mixer.playback fires with state 1 when an app starts playing, 0 when the last one stops.
// The app that started last is kept for "mixerctl last".
static NSString *msAppName(NSString *bundle);
static NSString *msLastStarted;
// when each app last stopped playing (CACurrentMediaTime), for the mixer's rows: main thread
static NSMutableDictionary<NSString *, NSNumber *> *msAppStoppedAt;
// how long an app that stopped keeps its volume pill and its mixer row (Settings > Volume Buttons > Stopped Apps)
static double msAppKeepSeconds(void) { return msPrefNumber(@"AppKeepSeconds", 120, 10, 3600); }
static BOOL msAppStoppedRecently(NSString *b) {
    NSNumber *at = b ? msAppStoppedAt[b] : nil;
    return at && CACurrentMediaTime() - at.doubleValue < msAppKeepSeconds();
}
static void msPublishPlaying(NSSet *now) {
    static int countToken, eventToken;
    static NSSet *before;
    if (!countToken) notify_register_check("com.goldenappleguy.mixer.playing", &countToken);
    if (!eventToken) notify_register_check("com.goldenappleguy.mixer.playback", &eventToken);
    NSMutableSet *started = [now mutableCopy];
    if (before) [started minusSet:before];
    BOOL stopped = before.count > 0 && now.count == 0;
    BOOL changed = !before || ![before isEqualToSet:now];
    before = [now copy];
    if (!changed) return;
    notify_set_state(countToken, now.count);
    notify_post("com.goldenappleguy.mixer.playing");
    if (started.count) {
        NSString *b = started.anyObject;
        msLastStarted = msNameOf(b);
        notify_set_state(eventToken, 1);
        notify_post("com.goldenappleguy.mixer.playback");
        mslog(@"ADDON started %@ (playing %lu)", b, (unsigned long)now.count);
    } else if (stopped) {
        notify_set_state(eventToken, 0);
        notify_post("com.goldenappleguy.mixer.playback");
        mslog(@"ADDON all stopped");
    }
}

static void soloEvaluate(void) {
    if (msOff()) return;
    NSArray *sessions = msLoadSessions();
    {
        NSMutableDictionary *sp = [NSMutableDictionary dictionary];
        for (NSDictionary *s in sessions) {
            NSString *d = s[@"displayID"];
            if (![d isKindOfClass:NSString.class]) continue;
            int pid = [s[@"pid"] intValue];
            if (pid > 0 && kill(pid, 0) != 0 && errno != EPERM) continue;
            if ([s[@"playing"] boolValue] || !sp[d]) sp[d] = @([s[@"playing"] boolValue]);
            if ([d isEqualToString:@"com.apple.WebKit.GPU"]) {
                NSString *host = webkitParentByPID[@(pid)] ?: s[@"host"];
                if ([host isKindOfClass:NSString.class] && host.length && ([s[@"playing"] boolValue] || !sp[host])) sp[host] = @([s[@"playing"] boolValue]);
                if ([host isKindOfClass:NSString.class] && [s[@"playing"] boolValue]) msWebPlayed(host);
            }
        }
        sessionPlaying = [sp copy];
        // stop times for Stopped Apps, from every playing session (ambient and mixing ones too, unlike the solo set)
        static NSSet *wasPlaying;
        NSSet *nowPlaying = [sp keysOfEntriesPassingTest:^BOOL(id k, NSNumber *v, BOOL *stop) { return v.boolValue; }];
        if (!msAppStoppedAt) msAppStoppedAt = [NSMutableDictionary dictionary];
        for (NSString *b in wasPlaying) if (![nowPlaying containsObject:b]) msAppStoppedAt[b] = @(CACurrentMediaTime());
        wasPlaying = nowPlaying;
    }
    NSMutableDictionary *playing = [NSMutableDictionary dictionary];
    for (NSDictionary *s in sessions) {
        NSString *d = s[@"displayID"];
        if (!d || ![s[@"playing"] boolValue]) continue;
        // AmbientSound is Apple's "play alongside others" category (muted autoplay video, e.g. Apollo):
        // it never interrupts anything on stock iOS, so it is never a new stream to solo or pin.
        if ([s[@"category"] isEqualToString:@"AmbientSound"]) continue;
        // likewise any app that itself asked to mix (its own style is mix/duck, published by MixerAudio
        // 0.7.4 as "mixes"): Discord plays its sounds as mixable media, which re-pinned Now Playing all day.
        if ([s[@"mixes"] boolValue]) continue;
        int pid = [s[@"pid"] intValue];
        if (pid > 0 && kill(pid, 0) != 0) continue;
        playing[d] = @1;
    }
    NSMutableSet *now = [NSMutableSet setWithArray:playing.allKeys];
    msPublishPlaying(now);
    if (!soloPlayingBefore) soloPlayingBefore = [NSMutableSet set];
    if (!soloLastPlayingAt) soloLastPlayingAt = [NSMutableDictionary dictionary];
    NSTimeInterval nowT = NSDate.date.timeIntervalSince1970;
    // the last time each app was seen playing: now for those playing, and the moment it stopped for those
    // that just stopped (an app that played for an hour and paused a second ago played a second ago)
    for (NSString *d in soloPlayingBefore) if (![now containsObject:d]) soloLastPlayingAt[d] = @(nowT);
    NSDictionary *playingAtBefore = [soloLastPlayingAt copy];
    for (NSString *d in now) soloLastPlayingAt[d] = @(nowT);
    // Settings > Solo > Cooldown: an app that played this recently isn't new (pause and play again)
    double cooldown = soloPrefNumber(@"SoloCooldown", 5, 0, 60);
    // pin maintenance: keep the pin in force, drop dead pins, follow the music when only one stream keeps playing
    if (npPin && [now containsObject:npPin] && !overriddenBundle) applyOverride(npPin);
    if (npPin && ![now containsObject:npPin]) {
        BOOL pinAlive = NO;
        for (NSDictionary *s in sessions) if ([s[@"displayID"] isEqualToString:npPin]) { pinAlive = YES; break; }
        if (!pinAlive) {
            mslog(@"NP pin %@ gone", npPin);
            if (pinMayApply() && [overriddenBundle isEqualToString:npPin]) applyOverride(nil);
            npPin = nil;
        } else if (now.count == 1 && !ccVisible) {
            NSString *sole = now.anyObject;
            if (![sole isEqualToString:npPin]) {
                mslog(@"NP pin transfer %@ -> %@ (sole player)", npPin, sole);
                // ask before replacing the pin (same bug as the newcomer, fixed in 1.9.7): the transfer never
                // applied, so Control Center opened on the paused app and auto-jumped to the playing one (17:47:00)
                BOOL mayApply = pinMayApply();
                npPin = [sole copy];
                if (mayApply) applyOverride(sole);
                refreshAppList();
            }
        }
    }
    // a genuinely new source: playing now, absent or silent for more than five seconds before this evaluation,
    // a real launchable app, and something else is playing too
    for (NSString *d in now) {
        NSNumber *lastAt = playingAtBefore[d];
        if ([soloPlayingBefore containsObject:d]) continue;
        if (lastAt && nowT - lastAt.doubleValue <= cooldown) { mslog(@"newcomer %@ ignored: played %.1f s ago (cooldown %.0f s)", d, nowT - lastAt.doubleValue, cooldown); continue; }
        if (now.count < 2) continue;
        NSNumber *supPin = soloSuppressUntil[d];
        if (supPin && nowT < supPin.doubleValue) { mslog(@"newcomer %@ ignored: started by the user from Control Center or the mixer", d); continue; }
        if (![d isEqualToString:npPin]) {
            mslog(@"NP pin newcomer %@", d);
            // ask before replacing the pin. Asking after made a second newcomer fail the check (the override
            // still named the old pin), so it never became Now Playing or page 0 (17:37:00).
            BOOL mayApply = pinMayApply();
            npPin = [d copy];
            if (mayApply) applyOverride(d);
            // re-sort now, so the newcomer is page 0 (the app list may have been built just before the pin)
            refreshAppList();
        }
        if ([soloCandidate isEqualToString:d]) continue;
        NSNumber *sup = soloSuppressUntil[d];
        if (sup && NSDate.date.timeIntervalSince1970 < sup.doubleValue) continue;
        @try {
            Class ac = objc_getClass("SBApplicationController");
            id ctl = ac ? ((id (*)(id, SEL))objc_msgSend)(ac, @selector(sharedInstance)) : nil;
            // web audio's session is com.apple.WebKit.GPU, not an app: name the prompt after the
            // browser (or app) hosting it. The candidate stays the session ID, which is what gets paused/kept.
            NSString *appID = d;
            BOOL appKnown = YES; // NO when web audio's app is a guess; then it never matches or joins Auto-Solo
            if ([d isEqualToString:@"com.apple.WebKit.GPU"]) {
                appID = nil;
                for (NSDictionary *s in sessions) {
                    if (![s[@"displayID"] isEqualToString:d] || ![s[@"playing"] boolValue]) continue;
                    appID = webkitParentByPID[@([s[@"pid"] intValue])] ?: s[@"host"];
                    if (appID.length) break;
                }
                if ([appID isEqualToString:@"com.apple.SafariViewService"]) {
                    // an in-app browser: it belongs to the app showing it, which is the front app
                    appID = nil;
                    @try {
                        id sb = UIApplication.sharedApplication;
                        id front = [sb respondsToSelector:@selector(_accessibilityFrontMostApplication)] ? ((id (*)(id, SEL))objc_msgSend)(sb, @selector(_accessibilityFrontMostApplication)) : nil;
                        NSString *fb = [front respondsToSelector:@selector(bundleIdentifier)] ? ((id (*)(id, SEL))objc_msgSend)(front, @selector(bundleIdentifier)) : nil;
                        if ([fb isKindOfClass:NSString.class] && fb.length) appID = fb;
                    } @catch (NSException *e) {}
                }
                if (![appID length]) { appID = @"com.apple.mobilesafari"; appKnown = NO; }
            }
            id app = ctl ? ((id (*)(id, SEL, id))objc_msgSend)(ctl, @selector(applicationWithBundleIdentifier:), appID) : nil;
            if (!app) { mslog(@"solo: no app for %@ (%@)", d, appID); continue; }
            NSString *name = nil;
            if ([app respondsToSelector:@selector(displayName)]) name = ((id (*)(id, SEL))objc_msgSend)(app, @selector(displayName));
            soloLastPlayingSet = [playing copy];
            id listed = msPref(@"AutoSoloApps");
            if (appKnown && [listed isKindOfClass:[NSArray class]] && [listed containsObject:appID]) {
                mslog(@"auto-solo list: %@", d);
                soloPauseOthers(d);
                break;
            }
            // Settings > Solo Button off: no prompt; everything keeps playing (Auto-Solo Apps above still pause)
            id soloButton = msPref(@"SoloButton");
            if ([soloButton respondsToSelector:@selector(boolValue)] && ![soloButton boolValue]) { mslog(@"solo button off: %@ keeps mixing", d); break; }
            NSUInteger token = ++soloShowToken;
            NSString *candidate = [d copy];
            NSString *candidateApp = appKnown ? [appID copy] : nil;
            double delay = soloPrefNumber(@"SoloShowAfter", 0, 0, 3);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (token != soloShowToken) return;
                if (![msPlayingBundles() containsObject:candidate]) return;
                soloCandidate = [candidate copy];
                soloShow(candidate, name ?: candidate);
                // after soloShow, which hides any prompt already up (clearing the app with it)
                if (soloShown) soloCandidateApp = candidateApp;
            });
        } @catch (NSException *e) { mslog(@"solo exception %@", e.name); }
        break;
    }
    static NSString *soloLastLog;
    NSString *desc = [playing.allKeys componentsJoinedByString:@","];
    if (![desc isEqualToString:soloLastLog]) {
        mslog(@"solo eval playing: %@", desc.length ? desc : @"(none)");
        soloLastLog = [desc copy];
    }
    [soloPlayingBefore setSet:now];
    soloLastPlayingSet = [playing copy];
}

// The playing truth, same as solo detection uses: sessions.plist playing flag + live pid.
static NSSet *msPlayingBundles(void) {
    NSArray *sessions = msLoadSessions();
    NSMutableSet *out = [NSMutableSet set];
    for (NSDictionary *s in sessions) {
        NSString *d = s[@"displayID"];
        if (!d || ![s[@"playing"] boolValue]) continue;
        if ([s[@"category"] isEqualToString:@"AmbientSound"] || [s[@"mixes"] boolValue]) continue; // see soloEvaluate
        int pid = [s[@"pid"] intValue];
        if (pid > 0 && kill(pid, 0) != 0) continue;
        [out addObject:d];
    }
    return out;
}

// pid of a running app, 0 if not running. Uses SBApplicationController: call only after SpringBoard has started.
static int msRunningPID(NSString *bundle) {
    @try {
        Class ac = objc_getClass("SBApplicationController");
        id ctl = ac ? ((id (*)(id, SEL))objc_msgSend)(ac, @selector(sharedInstance)) : nil;
        id app = ctl ? ((id (*)(id, SEL, id))objc_msgSend)(ctl, @selector(applicationWithBundleIdentifier:), bundle) : nil;
        if (!app || ![app respondsToSelector:@selector(processState)]) return 0;
        id ps = ((id (*)(id, SEL))objc_msgSend)(app, @selector(processState));
        if (!ps || ![ps respondsToSelector:@selector(pid)]) return 0;
        int pid = ((int (*)(id, SEL))objc_msgSend)(ps, @selector(pid));
        return (pid > 0 && kill(pid, 0) == 0) ? pid : 0;
    } @catch (NSException *e) { return 0; }
}

static BOOL userDrivenSelection;

static void finalizeList(NSArray *items, int nowPID, NSDictionary *excludedParents) {
    // An app playing through Apple's MediaPlayer service can also be a client of its own: one page, the
    // service's, since that is where its playback is
    NSMutableSet *viaService = [NSMutableSet set];
    for (NSDictionary *item in items) if ([item[@"service"] boolValue]) [viaService addObject:item[@"bundleID"]];
    if (viaService.count) {
        NSMutableArray *kept = [NSMutableArray array];
        for (NSDictionary *item in items) if ([item[@"service"] boolValue] || ![viaService containsObject:item[@"bundleID"]]) [kept addObject:item];
        items = kept;
    }
    NSMutableArray *sorted = [[items sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"pid"] compare:b[@"pid"]];
    }] mutableCopy];
    // a browser can have several WebKit clients (a GPU process per profile, an old one still listed): one page,
    // the newest; and an app that is also a client of its own keeps that page
    {
        NSMutableSet *seen = [NSMutableSet set];
        for (NSDictionary *item in sorted) if (![item[@"web"] boolValue]) [seen addObject:item[@"bundleID"]];
        for (NSInteger i = (NSInteger)sorted.count - 1; i >= 0; i--) {
            if (![sorted[i][@"web"] boolValue]) continue;
            if ([seen containsObject:sorted[i][@"bundleID"]]) [sorted removeObjectAtIndex:i];
            else [seen addObject:sorted[i][@"bundleID"]];
        }
    }
    // MediaRemote remembers clients long after they go idle, which is where dead "not playing"
    // pages come from. An app earns a page only while it is playing per its own published state,
    // or still holds a live audio session (paused-but-resumable). The real Now Playing app is
    // always kept regardless, since it anchors page 0.
    NSArray *liveSessions = msLoadSessions();
    NSMutableSet *live = [NSMutableSet set];
    NSMutableSet *livePlayers = [NSMutableSet set]; // live MediaPlayback sessions that interrupt others
    NSMutableSet *playingPlayers = [NSMutableSet set];
    for (NSDictionary *s in liveSessions) {
        if (!s[@"displayID"] || !msPidAlive([s[@"pid"] intValue])) continue;
        // web audio counts for its browser too (the browser's page)
        NSString *host = [s[@"displayID"] isEqualToString:@"com.apple.WebKit.GPU"] ? (excludedParents[@([s[@"pid"] intValue])] ?: s[@"host"]) : nil;
        for (NSString *k in host.length ? @[s[@"displayID"], host] : @[s[@"displayID"]]) {
            [live addObject:k];
            if ([s[@"category"] isEqual:@"MediaPlayback"] && ![s[@"mixes"] boolValue]) {
                [livePlayers addObject:k];
                if ([s[@"playing"] boolValue]) [playingPlayers addObject:k];
            }
        }
    }
    for (NSInteger i = (NSInteger)sorted.count - 1; i >= 0; i--) {
        NSString *b = sorted[i][@"bundleID"];
        if (stoppedStreams[b]) {
            NSMutableDictionary *ss = [stoppedStreams[b] isKindOfClass:NSDictionary.class] ? stoppedStreams[b] : nil;
            if (!ss) { ss = [@{@"at": stoppedStreams[b]} mutableCopy]; stoppedStreams[b] = ss; }
            uint64_t st2 = appState(b);
            if (st2 != 1) ss[@"sawPaused"] = @1;
            BOOL grace = NSDate.date.timeIntervalSince1970 - [ss[@"at"] doubleValue] < 6;
            if (!grace && st2 == 1 && ss[@"sawPaused"]) [stoppedStreams removeObjectForKey:b];
            else { [sorted removeObjectAtIndex:i]; continue; }
        }
        if ([sorted[i][@"pid"] intValue] == nowPID) continue;
        uint64_t st = appState(b);
        if (st == 1) continue;
        // a live audio session alone isn't enough. Discord holds one for its sounds but reports no
        // media at all, and its page was an empty "Not Playing" that also knocked Now Playing off page 0.
        // Same rule as the mixer's play/pause: the app reports a paused state, or it's an Apple player
        // (Music) that MediaRemote tracks itself.
        if ([live containsObject:b] && (st == 2 || [b hasPrefix:@"com.apple."])) continue;
        // players without the in-app helper report no state at all; a real (non-mixing) playback
        // session is enough for them. Discord's session mixes, so it stays out.
        // ...but only with something to show: playing now, or MediaRemote reported a title for it.
        // An idle player session alone (YouTube/Plexamp opened, nothing played) would be an empty page.
        if (st == 0 && [livePlayers containsObject:b] && ([playingPlayers containsObject:b] || npMetaByBundle[b])) continue;
        // a paused browser page (with a title) stays for a while after it last played
        if ([sorted[i][@"web"] boolValue] && npMetaByBundle[b] && msWebPlayedRecently(b)) continue;
        // no session list at all means MixerAudio isn't running (iOS 14/15 have no audiomxd for it):
        // there's nothing to judge by, so keep what MediaRemote lists instead of dropping every other app
        if (!liveSessions) continue;
        mslog(@"excluded %@ (state %llu, %@)", b, st, [live containsObject:b] ? @"reports no media" : @"no live session");
        [sorted removeObjectAtIndex:i];
    }
    NSDictionary *nowItem = nil;
    for (NSDictionary *item in sorted) if ([item[@"pid"] intValue] == nowPID) { nowItem = item; break; }
    NSDictionary *nowItemFound = nowItem;
    if (nowItem) {
        [sorted removeObject:nowItem];
        [sorted insertObject:nowItem atIndex:0];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        NSDictionary *nowItem = nowItemFound;
        // web audio Now Playing: the pid may be the browser's own (SpringBoard's app list: main thread only)
        if (!nowItem && nowPID > 0)
            for (NSDictionary *item in sorted)
                if ([item[@"web"] boolValue] && msRunningPID(item[@"bundleID"]) == nowPID) {
                    nowItem = item;
                    [sorted removeObject:item];
                    [sorted insertObject:item atIndex:0];
                    break;
                }
        // MediaRemote can name the Now Playing pid before its client list has the client (a player service
        // starting up). Look again shortly, a few times, so the page doesn't wait for Control Center to open.
        static int retryPID, retries;
        if (nowPID > 0 && !nowItem && !excludedParents[@(nowPID)]) {
            if (retryPID != nowPID) { retryPID = nowPID; retries = 0; }
            if (retries < 3) {
                retries++;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ refreshAppList(); });
            }
        }
        // Page 0 is the real Now Playing app: the one before any override Mixer applied.
        if (!overriddenBundle) {
            baseNowPlaying = [nowItem[@"bundleID"] copy];
            baseNowPlayingKnown = YES;
            stockOwnerBundle = nowItem ? [nowItem[@"bundleID"] copy] : [excludedParents[@(nowPID)] copy];
        }
        // MediaRemote's client pid IS the WebKit GPU pid: the freshest host map. Kept up to date during an
        // override too (a pin transfer to web audio overrides at once, which left the row named "Web").
        {
            NSMutableDictionary *merged = [NSMutableDictionary dictionary];
            for (NSNumber *k in webkitParentByPID) if (kill(k.intValue, 0) == 0) merged[k] = webkitParentByPID[k];
            [merged addEntriesFromDictionary:excludedParents];
            webkitParentByPID = merged;
        }
        NSDictionary *head = nil;
        // while Control Center is open, page 0 keeps the app it showed when CC opened, even if iOS moves
        // Now Playing (a swipe's override, a pin transfer). Otherwise swiping back to page 0 showed whatever
        // iOS now called Now Playing, often the page just left (15:39:12).
        if (ccVisible && ccHead) {
            for (NSDictionary *item in sorted) if ([item[@"bundleID"] isEqualToString:ccHead]) { head = item; break; }
        }
        // the newest stream (pinned as Now Playing, as iOS shows it) is page 0. Before, page 0 was the app that
        // was Now Playing before the pin or the pin itself, depending on whether the list was built ~20 ms before or
        // after the pin (17:25 vs 17:34), and the stock page flashed the pinned app first.
        if (!head && npPin && [overriddenBundle isEqualToString:npPin])
            for (NSDictionary *item in sorted) if ([item[@"bundleID"] isEqualToString:npPin]) { head = item; break; }
        // pinned web audio ("com.apple.WebKit.GPU"): the browser page that is playing, else the first one
        if (!head && [npPin isEqualToString:@"com.apple.WebKit.GPU"] && [overriddenBundle isEqualToString:npPin]) {
            for (NSDictionary *item in sorted) if ([item[@"web"] boolValue] && [sessionPlaying[item[@"bundleID"]] boolValue]) { head = item; break; }
            if (!head) for (NSDictionary *item in sorted) if ([item[@"web"] boolValue]) { head = item; break; }
        }
        if (!head) for (NSDictionary *item in sorted) if (baseNowPlaying && [item[@"bundleID"] isEqualToString:baseNowPlaying]) { head = item; break; }
        if (!head && !overriddenBundle) head = nowItem;
        if (!head && ((baseNowPlayingKnown && !baseNowPlaying) || (!nowItem && !overriddenBundle) || baseNowPlaying)) {
            head = @{@"bundleID": @"__stock", @"displayName": @"Now Playing", @"stock": @YES};
        }
        if (ccVisible && !ccHead && head && ![head[@"stock"] boolValue] && [head[@"bundleID"] length]) {
            ccHead = [head[@"bundleID"] copy];
            mslog(@"page 0 locked to %@ while Control Center is open", ccHead);
        }
        NSMutableArray *rest = [NSMutableArray array];
        if (ccVisible && appList.count) {
            // Keep the other pages in a fixed order while Control Center is open.
            for (NSDictionary *old in appList)
                for (NSDictionary *item in sorted)
                    if (item != head && [item[@"bundleID"] isEqualToString:old[@"bundleID"]]) { [rest addObject:item]; break; }
        }
        for (NSDictionary *item in sorted) if (item != head && ![rest containsObject:item]) [rest addObject:item];
        NSMutableArray *ordered = [NSMutableArray array];
        if (head) [ordered addObject:head];
        [ordered addObjectsFromArray:rest];
        for (NSDictionary *item in ordered) if ([item[@"bundleID"] isEqualToString:@"com.apple.Music"]) { msMusicWatchStart(); break; }
        for (NSUInteger i = 0; i < ordered.count; i++) {
            if (![ordered[i][@"service"] boolValue] && ![ordered[i][@"web"] boolValue]) continue;
            NSMutableDictionary *named = [ordered[i] mutableCopy];
            named[@"displayName"] = msAppName(named[@"bundleID"]); // SpringBoard's app list: main thread only
            ordered[i] = named;
        }
        appList = [ordered copy];
        dispatch_async(dispatch_get_main_queue(), ^{ [(id)activeMixerView performSelector:@selector(refresh)]; });
        NSMutableArray *names = [NSMutableArray array];
        for (NSDictionary *item in appList) [names addObject:[NSString stringWithFormat:@"%@/%@", item[@"bundleID"], item[@"playerID"] ?: @"?"]];
        mslog(@"apps %lu nowpid=%d: %@", (unsigned long)appList.count, nowPID, [names componentsJoinedByString:@", "]);
    });
}

// MediaRemote clients of web audio (WebKit processes with a host app), by pid, main thread. iOS 14 sends
// web play/pause to this client directly: a bare command there sometimes went to iOS's default player instead
// (launched Spotify) even while web audio was Now Playing.
static NSDictionary *webClientByPID;
static NSSet *mrClientBundles; // every app with a MediaRemote client, listed or not (replaced whole)

// The app a WebKit process works for, from RunningBoard: web processes are hosted by their app. Needed when
// MediaRemote has no client for the page (it hasn't played since the app opened) and iOS 17.0 leaves the
// audio session's host attribution empty. Main thread (SBApplicationController); cached per pid.
static NSString *msWebHostByRBS(int pid) {
    if (pid <= 0 || ![NSThread isMainThread]) return nil;
    static NSMutableDictionary *cache;
    if (!cache) cache = [NSMutableDictionary dictionary];
    id hit = cache[@(pid)];
    if (hit) return [hit isKindOfClass:NSString.class] ? hit : nil;
    NSString *bundle = nil;
    @try {
        Class pidCls = objc_getClass("RBSProcessIdentifier"), handleCls = objc_getClass("RBSProcessHandle");
        id ident = pidCls ? ((id (*)(id, SEL, int))objc_msgSend)(pidCls, NSSelectorFromString(@"identifierWithPid:"), pid) : nil;
        id handle = ident ? ((id (*)(id, SEL, id, id *))objc_msgSend)(handleCls, NSSelectorFromString(@"handleForIdentifier:error:"), ident, NULL) : nil;
        id host = [handle respondsToSelector:NSSelectorFromString(@"hostProcess")] ? [handle valueForKey:@"hostProcess"] : nil;
        int hpid = [host respondsToSelector:NSSelectorFromString(@"pid")] ? ((int (*)(id, SEL))objc_msgSend)(host, NSSelectorFromString(@"pid")) : 0;
        if (hpid > 0) {
            Class ac = objc_getClass("SBApplicationController");
            id ctl = ac ? ((id (*)(id, SEL))objc_msgSend)(ac, @selector(sharedInstance)) : nil;
            id app = [ctl respondsToSelector:@selector(applicationWithPid:)] ? ((id (*)(id, SEL, int))objc_msgSend)(ctl, @selector(applicationWithPid:), hpid) : nil;
            if ([app respondsToSelector:@selector(bundleIdentifier)]) bundle = [app bundleIdentifier];
        }
        mslog(@"web pid %d hosted by pid %d (%@)", pid, hpid, bundle ?: @"unknown");
    } @catch (NSException *e) { mslog(@"web host lookup exception %@", e.name); }
    for (NSNumber *k in [cache.allKeys copy]) if (kill(k.intValue, 0) != 0) [cache removeObjectForKey:k];
    cache[@(pid)] = bundle ?: (id)NSNull.null;
    return bundle;
}
static BOOL msWebAddressedSend(unsigned int cmd, int pid) {
    if (!pSendCommandToPlayer || !pSendCommandToPlayerWithResult || !pGetLocalOrigin) return NO; // iOS 14 only
    id client = pid > 0 ? webClientByPID[@(pid)] : nil;
    if (!client && webClientByPID.count == 1) client = webClientByPID.allValues.firstObject;
    Class cls = objc_getClass("MRPlayerPath");
    if (!client || !cls) { mslog(@"web addressed cmd %u: no client for pid %d", cmd, pid); return NO; }
    id path = nil;
    @try { path = [[cls alloc] initWithOrigin:pGetLocalOrigin() client:client player:nil]; }
    @catch (NSException *e) { mslog(@"web path exception %@", e.name); return NO; }
    if (!path) return NO;
    NSTimeInterval t0 = NSDate.date.timeIntervalSince1970;
    Boolean ok = pSendCommandToPlayerWithResult(cmd, nil, path, 0, mrq, ^(id r) {
        id err = [r respondsToSelector:@selector(sendError)] ? ((id (*)(id, SEL))objc_msgSend)(r, @selector(sendError)) : nil;
        mslog(@"web addressed cmd %u: answer after %.2fs error %@", cmd, NSDate.date.timeIntervalSince1970 - t0, err);
    });
    mslog(@"web addressed cmd %u to pid %d sent %d", cmd, pid, ok);
    return YES;
}

static void refreshAppList(void) {
    if (msOff() || !msStarted) return;
    if (!pGetNowPlayingClients || !pGetPlayersForClient || !pGetLocalOrigin || !pGetNowPlayingApplicationPID) {
        mslog(@"refresh: missing MediaRemote symbols");
        return;
    }
    pGetNowPlayingApplicationPID(mrq, ^(int nowPID) {
        pGetNowPlayingClients(mrq, ^(NSArray *clients) {
            @autoreleasepool {
                NSMutableDictionary *excludedParents = [NSMutableDictionary dictionary];
                NSMutableDictionary *webClients = [NSMutableDictionary dictionary];
                NSMutableDictionary *serviceParents = [NSMutableDictionary dictionary];
                if (!clients || ![clients isKindOfClass:NSArray.class]) {
                    mslog(@"refresh: bad clients");
                    finalizeList(@[], nowPID, nil);
                    return;
                }
                NSMutableSet *clientBundles = [NSMutableSet set];
                for (id client in clients) {
                    NSString *cb = pClientGetBundleIdentifier ? pClientGetBundleIdentifier(client) : nil;
                    if (cb.length) [clientBundles addObject:cb];
                }
                NSSet *clientSet = [clientBundles copy];
                dispatch_async(dispatch_get_main_queue(), ^{ mrClientBundles = clientSet; });
                NSMutableArray *items = [NSMutableArray array];
                __block NSInteger pending = 0;
                id origin = pGetLocalOrigin();
                for (id client in clients) {
                    NSString *bundle = pClientGetBundleIdentifier ? pClientGetBundleIdentifier(client) : nil;
                    NSString *parent = pClientGetParentAppBundleIdentifier ? pClientGetParentAppBundleIdentifier(client) : nil;
                    int pid = pClientGetProcessIdentifier ? pClientGetProcessIdentifier(client) : -1;
                    NSString *display = pClientGetDisplayName ? pClientGetDisplayName(client) : nil;
                    // Apple's MediaPlayer service playing for an app (Apple Music Classical) is that app's page;
                    // its player is where the app's commands go
                    BOOL service = parent.length && [bundle isEqualToString:kPlayerService];
                    if (service) {
                        if (pid > 0) serviceParents[@(pid)] = parent;
                        bundle = parent;
                        display = nil;
                    }
                    BOOL web = NO;
                    if (!bundle.length || [bundle isEqualToString:@"com.apple.WebKit.GPU"] || (parent.length && !service)) {
                        if (parent.length && pid > 0) excludedParents[@(pid)] = parent;
                        // web audio with a known browser: a page of its own, as the browser (its WebKit player)
                        web = parent.length && pid > 0 && ![parent isEqualToString:@"com.apple.SafariViewService"] && access(WEBPAGESOFF, F_OK) != 0 && pGetNowPlayingInfoForPlayer;
                        if (pid > 0 && (parent.length || [bundle isEqualToString:@"com.apple.WebKit.GPU"])) webClients[@(pid)] = client;
                        if (bundle.length) mslog(@"excluded %@ parent=%@", bundle, parent ?: @"");
                        static BOOL pidMapLogged;
                        if (!pidMapLogged && parent.length) {
                            pidMapLogged = YES;
                            mslog(@"np pidmap client=%d nowpid=%d parent=%@", pid, nowPID, parent);
                        }
                        if (!web) continue;
                        bundle = parent;
                        display = nil;
                    }
                    pending++;
                    pGetPlayersForClient(client, origin, mrq, ^(NSArray *players) {
                        @autoreleasepool {
                            if (players && [players isKindOfClass:NSArray.class] && players.count) {
                                id player = players.firstObject;
                                NSString *playerID = pPlayerGetIdentifier ? pPlayerGetIdentifier(player) : nil;
                                if (playerID.length) {
                                    NSMutableDictionary *item = [@{@"bundleID": bundle, @"playerID": playerID, @"pid": @(pid), @"displayName": display ?: bundle, @"client": client, @"player": player} mutableCopy];
                                    if (service) item[@"service"] = @YES;
                                    if (web) item[@"web"] = @YES;
                                    [items addObject:item];
                                } else mslog(@"excluded %@ no player identifier", bundle);
                            } else mslog(@"excluded %@ no player", bundle);
                            pending--;
                            if (pending == 0) finalizeList(items, nowPID, [excludedParents copy]);
                        }
                    });
                }
                NSDictionary *wc = [webClients copy];
                NSDictionary *sp = [serviceParents copy];
                BOOL changed = ![sp isEqualToDictionary:serviceParentByPID ?: @{}];
                serviceParentByPID = sp;
                if (changed) dispatch_async(dispatch_get_main_queue(), ^{ msSyncServiceVolumeFile(); msWriteMixFilter(); });
                dispatch_async(dispatch_get_main_queue(), ^{ webClientByPID = wc; });
                if (pending == 0) finalizeList(items, nowPID, [excludedParents copy]);
            }
        });
    });
}



@interface MPCPlayerChangeRequest : NSObject
@end
@interface MPCPlayerResponse : NSObject
@end
@interface MPCPlayerPath : NSObject
@end
@interface NSObject (MSPress)
- (NSArray *)commands;
- (id)controller;
- (id)resolvedPlayerPath;
- (id)playerPath;
- (unsigned int)command;
- (id)sendError;
- (id)handlerReturnStatuses;
@end




// one progress clock for the module and the mixer. MediaRemote's last snapshot for this app,
// advanced only while the app plays (a paused app's snapshot rate is stale, so time is counted here, per
// call, instead of from the snapshot's rate). nil when MediaRemote never reported this app's position.
static NSMutableDictionary *msProgTrack; // bundle -> {snap: at, elapsed, t}
// YTHideProgress (GoldenAppleGuy's YouTube tweak) publishes its system player settings as notify state:
// bit 1 published, 2 "Hide in Now Playing" on, 4 its system player hooks loaded, 16 the channel filter leaves the
// playing video out. When it hides YouTube's bar in Now Playing, Mixer's player and mixer hide it too. Not
// installed = state 0 = nothing hidden.
#define MSYTHPSTATE "com.goldenappleguy.ythideprogress.state"
static BOOL msHideYouTubeProgress(NSString *b) {
    if (![b isEqualToString:@"com.google.ios.youtube"]) return NO;
    static int tok = -1;
    if (tok == -1 && notify_register_check(MSYTHPSTATE, &tok) != NOTIFY_STATUS_OK) { tok = -1; return NO; }
    uint64_t st = 0;
    notify_get_state(tok, &st);
    return (st & 1) && (st & 2) && (st & 4) && !(st & 16);
}
static NSDictionary *msProgressFor(NSString *b, BOOL playing) {
    if (msHideYouTubeProgress(b)) return nil;
    NSDictionary *pr = b ? npProgByBundle[b] : nil;
    if (!pr) return nil;
    if (!msProgTrack) msProgTrack = [NSMutableDictionary dictionary];
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    NSDictionary *tk = msProgTrack[b];
    double elapsed;
    if (!tk || ![tk[@"snap"] isEqual:pr[@"at"]]) {
        elapsed = [pr[@"elapsed"] doubleValue] + ([pr[@"rate"] doubleValue] > 0 ? now - [pr[@"at"] doubleValue] : 0);
    } else {
        elapsed = [tk[@"elapsed"] doubleValue] + (playing ? now - [tk[@"t"] doubleValue] : 0);
    }
    double duration = [pr[@"duration"] doubleValue];
    elapsed = MAX(0, MIN(elapsed, duration));
    msProgTrack[b] = @{@"snap": pr[@"at"], @"elapsed": @(elapsed), @"t": @(now)};
    return @{@"elapsed": @(elapsed), @"duration": @(duration)};
}

// After a seek: show the new position at once instead of waiting for MediaRemote's next snapshot.
static void msProgressSeeked(NSString *b, double elapsed, BOOL playing) {
    NSDictionary *pr = npProgByBundle[b];
    if (!pr) return;
    NSMutableDictionary *m = [pr mutableCopy];
    m[@"elapsed"] = @(elapsed);
    m[@"at"] = @(NSDate.date.timeIntervalSince1970);
    m[@"rate"] = @(playing ? 1 : 0);
    npProgByBundle[b] = m;
}

// Now Playing's pid asked fresh (the cached npOwnerPID lags). A bare command sent while nothing is Now
// Playing goes to iOS's default player and launches it (iOS 14 drops paused web audio from Now Playing within
// seconds, and the next play launched Spotify). Calls back on the main queue; 0 = nothing, -1 = no answer.
static void msFreshNPPID(void (^done)(int pid)) {
    if (!pGetNowPlayingApplicationPID) { done(-1); return; }
    dispatch_async(mrq, ^{
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block int np = -1;
        pGetNowPlayingApplicationPID(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(int pid) { np = pid; dispatch_semaphore_signal(sem); });
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC));
        int r = np;
        dispatch_async(dispatch_get_main_queue(), ^{ done(r); });
    });
}
// web audio that is no longer Now Playing: the command goes to the browser itself, never launching anything
static BOOL msSendToBrowser(unsigned int cmd, NSString *host) {
    if (!host.length || [host isEqualToString:@"com.apple.WebKit.GPU"] || !pSendCommandToApp) return NO;
    Boolean ok = pSendCommandToApp(cmd, NULL, NULL, (__bridge CFStringRef)host, 0, mrq, ^(id unused) {});
    mslog(@"web cmd %u to %@ (not Now Playing, no launch) sent %d", cmd, host, ok);
    return ok;
}

// ---- Per-app volume mixer ----
// Long-press expansion of the CC media player is covered by MSMixerView: one row per active audio
// session (audiomxd publishes sessions.plist), volume slider per row (ducking applied in audiomxd),
// play/pause for native apps through the real MediaRemote player path. Web rows: volume only.
#define MIXDIRP "/var/mobile/Library/Caches/com.apple.audiomxd/"
// volumes.plist sits next to whichever sessions.plist is in use (iOS 14/15: MixerAudio14/15 in mediaserverd reads it)
#define VOLFILEP msVolumesPath().UTF8String
#define SESFILEP MIXDIRP "sessions.plist"
#define BOOSTP msBoostPath().UTF8String // the limiter settings; the audio part reads it
#define AVOLNOTE "com.goldenappleguy.mixer.audio.volumes"
#define MIXEROFFPATH STATEDIR "/mixer.off"

// MixerAudio can't tell which app a MediaPlayer service session plays for (the service leaves its host
// attribution empty), so it reads the service's key: keep that key at the volume of the app the service plays
// for now, whichever way the app's volume was set (slider, mixerctl, the RemoteCompanion add-on).
static void msSyncServiceVolume(NSMutableDictionary *vols) {
    NSSet *apps = [NSSet setWithArray:serviceParentByPID.allValues ?: @[]];
    if (apps.count != 1) return; // none, or several apps at once: leave the key as the slider last set it
    NSNumber *v = vols[apps.anyObject];
    if (v) vols[kPlayerService] = v;
    else [vols removeObjectForKey:kPlayerService];
}
static void msSyncServiceVolumeFile(void) {
    dispatch_async(fileq, ^{
        @try {
            NSDictionary *before = [NSDictionary dictionaryWithContentsOfFile:@(VOLFILEP)] ?: @{};
            NSMutableDictionary *vols = [before mutableCopy];
            msSyncServiceVolume(vols);
            if ([vols isEqualToDictionary:before]) return;
            [[vols copy] writeToFile:@(VOLFILEP) atomically:YES];
            notify_post(AVOLNOTE);
        } @catch (NSException *e) {}
    });
}
// Volume boost (iOS 14, 15 and 17+): per-app volumes up to MaxBoost. Off by default; without it nothing above 100% is written.
static BOOL msVolumeBoost(void) { return [msPref(@"VolumeBoost") boolValue]; }
static double msMaxBoost(void) { return [msPref(@"MaxBoost") integerValue] == 150 ? 1.5 : 2.0; }
// every supported iOS has a boost engine (iOS 16 runs MixerAudio15's); levels stay at 100% until the limiter has an output
static BOOL msBoostSupported(void) { return YES; }
static double msVolumeTop(void) { return msBoostSupported() && msVolumeBoost() ? msMaxBoost() : 1.0; }

static void mixerWriteVolumeKeys(NSArray *keys, float v) {
    v = fminf(fmaxf(v, 0.0f), (float)msVolumeTop());
    dispatch_async(fileq, ^{
        @try {
            NSMutableDictionary *vols = [[NSDictionary dictionaryWithContentsOfFile:@(VOLFILEP)] mutableCopy] ?: [NSMutableDictionary dictionary];
            for (NSString *k in keys) {
                if (![k isKindOfClass:NSString.class] || !k.length) continue;
                if (fabsf(v - 1.0f) >= 0.001f) vols[k] = @(v);
                else [vols removeObjectForKey:k];
            }
            msSyncServiceVolume(vols);
            [[vols copy] writeToFile:@(VOLFILEP) atomically:YES];
            notify_post(AVOLNOTE);
        } @catch (NSException *e) { mslog(@"mixer write exception %@", e.name); }
    });
}
// Reset every saved app volume back to 100% (empty volumes.plist) and clear saved pre-mute levels.
// Returns 1 if any volume changed, 0 if all were already at 100%, or -1 if writing failed.
static int msResetAllVolumes(void) {
    __block int result = 0;
    dispatch_sync(fileq, ^{
        @try {
            NSString *path = @(VOLFILEP);
            NSDictionary *before = [NSDictionary dictionaryWithContentsOfFile:path];
            BOOL hadNonDefault = NO;
            for (NSString *k in before) {
                id val = before[k];
                if ([val respondsToSelector:@selector(floatValue)] && fabsf([val floatValue] - 1.0f) >= 0.001f) {
                    hadNonDefault = YES;
                    break;
                }
            }
            if (before.count) {
                if (![@{} writeToFile:path atomically:YES]) {
                    mslog(@"volume reset write failed: %@", path);
                    result = -1;
                    return;
                }
                notify_post(AVOLNOTE);
            }
            NSString *mutedPath = @STATEDIR "/muted.plist";
            if ([NSFileManager.defaultManager fileExistsAtPath:mutedPath]) {
                [NSFileManager.defaultManager removeItemAtPath:mutedPath error:nil];
            }
            result = hadNonDefault ? 1 : 0;
        } @catch (NSException *e) {
            mslog(@"volume reset exception %@", e.name);
            result = -1;
        }
    });
    return result;
}
// The limit came down (Volume Boost off, or a lower Maximum Boost): per-app volumes above it come down too.
#define MXEQ_BANDS_SB 10 // the equalizer's bands (audio/EQ.h MXEQ_BANDS)
static float msMasterValue = -1; // Master Boost as set (< 0: not read yet); see msReadMasterBoost
static void msClampBoost(void) {
    float top = (float)msVolumeTop();
    if (msMasterValue > top) msMasterValue = top; // Volume Boost off or a lower maximum: master comes down too
    dispatch_async(fileq, ^{
        @try {
            NSMutableDictionary *vols = [[NSDictionary dictionaryWithContentsOfFile:@(VOLFILEP)] mutableCopy];
            BOOL changed = NO;
            for (NSString *k in vols.allKeys) {
                if ([vols[k] floatValue] <= top + 0.001f) continue;
                if (top > 1.001f) vols[k] = @(top);
                else [vols removeObjectForKey:k]; // 100% is stored as no entry
                changed = YES;
            }
            if (changed) {
                [[vols copy] writeToFile:@(VOLFILEP) atomically:YES];
                notify_post(AVOLNOTE);
            }
        } @catch (NSException *e) { mslog(@"boost reset exception %@", e.name); }
    });
}
// The apps playing now or lately (Stopped Apps), for the volume pills: {id, keys, volume}, with the mixer rows' rules
// (web audio under its browser, an app playing through Apple's MediaPlayer service under the app, hidden apps left
// out). Playing apps come first.
static NSArray<NSDictionary *> *msPlayingVolumeApps(void) {
    NSArray *sessions = msLoadSessions();
    NSDictionary *vols = [NSDictionary dictionaryWithContentsOfFile:@(VOLFILEP)] ?: @{};
    NSMutableDictionary<NSString *, NSMutableDictionary *> *byID = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (NSDictionary *s in sessions) {
        NSString *d = s[@"displayID"];
        if (![d isKindOfClass:NSString.class]) continue;
        BOOL playingNow = [s[@"playing"] boolValue];
        if (!playingNow && !msAppStoppedRecently(d)) continue;
        if ([d isEqualToString:@"com.apple.MediaRemoteUI"] || [d hasPrefix:@"com.apple.accessibility.HearingCore"] || [d hasPrefix:@"com.apple.WebKit.WebContent"]) continue;
        int pid = [s[@"pid"] intValue];
        if (pid > 0 && kill(pid, 0) != 0 && errno != EPERM) continue;
        NSString *rawD = [s[@"rawID"] isKindOfClass:NSString.class] ? s[@"rawID"] : d;
        NSString *rowID = d;
        NSMutableArray *keys = [NSMutableArray arrayWithObject:d];
        if ([d isEqualToString:@"com.apple.WebKit.GPU"]) {
            NSString *host = webkitParentByPID[@(pid)] ?: s[@"host"] ?: msWebHostByRBS(pid);
            if ([host isKindOfClass:NSString.class] && host.length && ![host isEqualToString:@"com.apple.SafariViewService"]) {
                rowID = host;
                [keys addObject:host];
            }
        }
        if (![keys containsObject:rawD]) [keys addObject:rawD];
        if (msHidden(rowID)) continue;
        NSMutableDictionary *m = byID[rowID];
        if (!m) {
            m = [@{@"id": rowID, @"keys": [NSMutableArray array]} mutableCopy];
            byID[rowID] = m;
            [order addObject:rowID];
        }
        if (playingNow) m[@"playing"] = @YES;
        for (NSString *k in keys) if (![m[@"keys"] containsObject:k]) [m[@"keys"] addObject:k];
    }
    NSMutableArray *out = [NSMutableArray array];
    [order sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [byID[b][@"playing"] boolValue] - [byID[a][@"playing"] boolValue];
    }];
    for (NSString *rowID in order) {
        NSMutableDictionary *m = byID[rowID];
        // the level the mixer row shows: the app's own key first
        NSNumber *v = vols[rowID];
        for (NSString *k in m[@"keys"]) if (!v) v = vols[k];
        m[@"volume"] = @(MIN(v ? v.floatValue : 1.0f, (float)msVolumeTop()));
        [out addObject:m];
    }
    return out;
}
static void mixerWriteVolumeRow(NSDictionary *row, float v) {
    NSArray *keys = row[@"volKeys"];
    if (![keys isKindOfClass:NSArray.class] || !keys.count) keys = row[@"volKey"] ? @[row[@"volKey"]] : (row[@"displayID"] ? @[row[@"displayID"]] : @[]);
    mixerWriteVolumeKeys(keys, v);
}


// Marks a press Mixer is about to send (time in ms on a Darwin state), so other SpringBoard tweaks that take over
// play presses (Zefy Reborn's Quick Play) can leave Mixer's presses for the app they're meant for.
static void msMarkPress(void) {
    static int token = -1;
    if (token < 0 && notify_register_check("com.goldenappleguy.mixer.press", &token) != NOTIFY_STATUS_OK) { token = -1; return; }
    notify_set_state(token, (uint64_t)(NSDate.date.timeIntervalSince1970 * 1000));
}

static NSString *mixerOverride, *mixerOverridePrev;
static NSMutableDictionary *pendingPlay; // displayID -> {@"playing", @"at"}: optimistic state until scans converge

static UIImage *msPillImage(CGFloat size, CGFloat alpha, BOOL filled) {
    CGRect r = CGRectMake(0, 0, size, size);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:r.size];
    UIImage *img = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [[UIColor colorWithWhite:1 alpha:alpha] setFill];
        UIBezierPath *p = [UIBezierPath bezierPathWithRoundedRect:r cornerRadius:size / 2];
        [p fill];
    }];
    return [img resizableImageWithCapInsets:UIEdgeInsetsMake(0, size / 2, 0, size / 2) resizingMode:UIImageResizingModeStretch];
}

// The limiter settings as audiomxd reads them from boost.plist. Read on the main thread.
static BOOL msLimiterOn(void) {
    NSNumber *on = msPref(@"Limiter");
    return on ? on.boolValue : YES;
}
// A limiter number from prefs, kept in range
static double msLimiterValue(NSString *key, double def, double min, double max) {
    NSNumber *n = msPref(key);
    double v = [n isKindOfClass:NSNumber.class] ? n.doubleValue : def;
    return isfinite(v) ? MAX(min, MIN(max, v)) : def;
}
// Master Boost (iOS 17+, audiomxd): one multiplier on top of each app's own volume, for real apps only (daemons,
// calls and ringtones keep their level). Needs Volume Boost; clamped to the maximum. Kept in boost.plist.
// the audio part writes eq.ready once its output stage is in (the equalizer and master boost run there)
static BOOL msMasterSupported(void) { return access("/var/mobile/Library/Caches/com.apple.audiomxd/eq.ready", F_OK) == 0; }
static float msReadMasterBoost(void) {
    if (msMasterValue < 0) {
        NSNumber *m = [NSDictionary dictionaryWithContentsOfFile:@(BOOSTP)][@"master"];
        msMasterValue = [m isKindOfClass:NSNumber.class] ? m.floatValue : 1.0f;
    }
    if (!msMasterSupported()) return 1.0f;
    return fminf(fmaxf(msMasterValue, 1.0f), (float)msVolumeTop());
}
// The apps master boost applies to: bundle IDs of real, launchable apps among the audio sessions (main thread)
static NSArray *msLastBoostApps;
static BOOL msIsLaunchableApp(NSString *bundle) {
    BOOL real = NO;
    @try {
        Class ac = objc_getClass("SBApplicationController");
        id ctl = ac ? ((id (*)(id, SEL))objc_msgSend)(ac, @selector(sharedInstance)) : nil;
        if (ctl && [ctl respondsToSelector:@selector(applicationWithBundleIdentifier:)])
            real = ((id (*)(id, SEL, id))objc_msgSend)(ctl, @selector(applicationWithBundleIdentifier:), bundle) != nil;
    } @catch (NSException *e) {
    }
    return real;
}
// boost.plist: master boost, its apps and the limiter settings from prefs, for the audio part
static void msWriteBoostPlist(void) {
    @try {
        [@{@"master": @(msReadMasterBoost()),
           @"apps": msLastBoostApps ?: @[],
           @"limiter": @(msLimiterOn()),
           @"ceilingDB": @(msLimiterValue(@"LimiterCeilingDB", -1, -12, 0)),
           @"releaseMs": @(msLimiterValue(@"LimiterReleaseMs", 80, 10, 1000)),
           @"holdMs": @(msLimiterValue(@"LimiterHoldMs", 5, 0, 50)),
           @"loudness": @(msLimiterValue(@"Loudness", 50, 0, 100)),
           @"speakerBoost": @(msLimiterValue(@"SpeakerBoost", 100, 100, 200) / 100.0)} writeToFile:@(BOOSTP) atomically:YES];
        notify_post(AVOLNOTE);
    } @catch (NSException *e) { mslog(@"boost write exception %@", e.name); }
}
// The one writer for the master value (master row, mixerctl boost). Returns what applies after clamping.
static float msWriteMasterBoost(float v) {
    msMasterValue = fminf(fmaxf(v, 1.0f), (float)msVolumeTop());
    msWriteBoostPlist();
    return msReadMasterBoost();
}
// Recompute the apps list from the sessions (SpringBoard's app controller: main thread). Written only when it changes.
static void msUpdateBoostApps(void) {
    NSMutableSet *set = [NSMutableSet set];
    for (NSDictionary *s in msLoadSessions()) {
        NSString *host = [s[@"host"] isKindOfClass:NSString.class] ? s[@"host"] : nil;
        NSString *candidate = host.length ? host : s[@"displayID"];
        if ([candidate isKindOfClass:NSString.class] && candidate.length && msIsLaunchableApp(candidate)) [set addObject:candidate];
    }
    NSArray *apps = [set.allObjects sortedArrayUsingSelector:@selector(compare:)];
    if ([apps isEqualToArray:msLastBoostApps]) return;
    msLastBoostApps = apps;
    msWriteBoostPlist();
}

// ---- Equalizer (iOS 17+, audiomxd): a 10-band curve on the phone's sound, one per kind of output. SpringBoard keeps
// the curves (prefs EQCurves: { speaker|bluetooth|other: [10 x dB] }, EQPresetNames: the preset each one was set
// from), knows which output is in use and writes eq.plist for the audio part. Settings: EQEnabled (shows the EQ),
// EQOff (the panel's switch), EQSameAll (one curve for every output, kept in the "other" slot),
// EQPreampAuto / EQPreamp (dB, used when automatic preamp is off). User presets: EQUserPresets { name: [10] }.
#define MSEQNOTE "com.goldenappleguy.mixer.audio.eq"
#define MSEQClasses (@[@"speaker", @"bluetooth", @"other"])
static BOOL msRouteIsBuiltIn(void);
static BOOL msRouteIsAirPlay(void);
static AVAudioSessionPortDescription *msRoutePort(void);
// the equalizer runs in the output stage of whichever daemon has it: audiomxd (iOS 17+) or mediaserverd (iOS 14-16)
static BOOL msEQSupported(void) { return access([msAudioDir() stringByAppendingPathComponent:@"eq.ready"].UTF8String, F_OK) == 0; }
static BOOL msEQEnabled(void) { return msEQSupported() && [msPref(@"EQEnabled") boolValue]; }
static BOOL msEQOn(void) { return msEQEnabled() && ![msPref(@"EQOff") boolValue]; }
static BOOL msEQSameAll(void) { return [msPref(@"EQSameAll") boolValue]; }
// The kind of output in use: 0 iPhone speaker (or receiver), 1 Bluetooth, 2 anything else (wired, USB, car, AirPlay)
static NSUInteger msEQRouteClass(void) {
    if (msRouteIsBuiltIn()) return 0;
    if (msRouteIsAirPlay()) return 2;
    NSString *t = msRoutePort().portType;
    if ([t isEqualToString:AVAudioSessionPortBluetoothA2DP] || [t isEqualToString:AVAudioSessionPortBluetoothHFP] ||
        [t isEqualToString:AVAudioSessionPortBluetoothLE]) return 1;
    return 2;
}
static NSString *msEQClassName(NSUInteger c) { return @[@"iPhone Speaker", @"Bluetooth", @"Other Outputs"][MIN(c, 2u)]; }
// the slot a curve is kept in: its own, or the shared one ("other") when one curve serves every output
static NSString *msEQSlot(NSUInteger c) { return msEQSameAll() ? @"other" : MSEQClasses[MIN(c, 2u)]; }

static NSArray<NSString *> *msEQPresetNames(void) {
    return @[@"Flat", @"Bass Boost", @"Treble Boost", @"Vocal", @"Loudness", @"Late Night"];
}
static NSArray<NSNumber *> *msEQPresetGains(NSString *name) {
    static NSDictionary *builtIn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        builtIn = @{
            @"Flat": @[@0, @0, @0, @0, @0, @0, @0, @0, @0, @0],
            @"Bass Boost": @[@6, @5, @4, @2, @0, @0, @0, @0, @0, @0],
            @"Treble Boost": @[@0, @0, @0, @0, @0, @1, @2, @4, @5, @6],
            @"Vocal": @[@-2, @-2, @-1, @0, @2, @4, @4, @2, @0, @-1],
            @"Loudness": @[@6, @4, @1, @0, @-1, @-1, @0, @1, @4, @5],
            @"Late Night": @[@-6, @-4, @-2, @0, @1, @2, @2, @1, @0, @-1],
        };
    });
    id g = builtIn[name];
    if (!g) {
        NSDictionary *user = [msPref(@"EQUserPresets") isKindOfClass:NSDictionary.class] ? msPref(@"EQUserPresets") : nil;
        g = user[name];
    }
    return [g isKindOfClass:NSArray.class] && [g count] == MXEQ_BANDS_SB ? g : nil;
}

// SpringBoard's copy of the settings (prefs are written behind it, so a slider drag stays cheap)
static NSMutableDictionary *msEQCurves; // slot -> NSMutableArray of 10 NSNumber (dB)
static NSMutableDictionary *msEQNames;  // slot -> preset name, or absent when edited by hand
static void msEQLoadCurves(void) {
    if (msEQCurves) return;
    msEQCurves = [NSMutableDictionary dictionary];
    msEQNames = [NSMutableDictionary dictionary];
    NSDictionary *saved = [msPref(@"EQCurves") isKindOfClass:NSDictionary.class] ? msPref(@"EQCurves") : @{};
    NSDictionary *names = [msPref(@"EQPresetNames") isKindOfClass:NSDictionary.class] ? msPref(@"EQPresetNames") : @{};
    for (NSString *slot in MSEQClasses) {
        NSMutableArray *g = [NSMutableArray array];
        NSArray *a = [saved[slot] isKindOfClass:NSArray.class] ? saved[slot] : @[];
        for (int b = 0; b < MXEQ_BANDS_SB; b++) {
            id v = b < (int)a.count ? a[b] : nil;
            float x = [v respondsToSelector:@selector(floatValue)] ? [v floatValue] : 0;
            [g addObject:@(isfinite(x) ? fminf(fmaxf(roundf(x * 2) / 2, -12), 12) : 0)];
        }
        msEQCurves[slot] = g;
        if ([names[slot] isKindOfClass:NSString.class]) msEQNames[slot] = names[slot];
    }
}
static NSArray<NSNumber *> *msEQGains(NSString *slot) { msEQLoadCurves(); return [msEQCurves[slot] copy]; }
static NSString *msEQName(NSString *slot) {
    msEQLoadCurves();
    if (msEQNames[slot]) return msEQNames[slot];
    for (NSNumber *g in msEQCurves[slot]) if (fabsf(g.floatValue) > 0.01f) return @"Custom";
    return @"Flat";
}
static float msEQAutoPre(NSArray<NSNumber *> *g) {
    float top = 0;
    for (NSNumber *x in g) top = fmaxf(top, x.floatValue);
    return top > 0 ? -top : 0.0f;
}
static float msEQPreamp(NSArray<NSNumber *> *g) {
    id a = msPref(@"EQPreampAuto");
    BOOL autoPre = ![a respondsToSelector:@selector(boolValue)] || [a boolValue];
    if (autoPre) return msEQAutoPre(g);
    id p = msPref(@"EQPreamp");
    return [p respondsToSelector:@selector(floatValue)] ? fminf(fmaxf([p floatValue], -12), 0) : 0;
}

// eq.plist for the audio part. Written when it changes; the audio part applies it at once.
static void msWriteEQPlist(void) {
    if (!msEQSupported()) return;
    NSMutableArray *curves = [NSMutableArray array];
    for (NSUInteger c = 0; c < 3; c++) {
        NSArray *g = msEQGains(msEQSlot(c));
        [curves addObject:@{@"gains": g, @"pre": @(msEQPreamp(g))}];
    }
    NSDictionary *next = @{@"on": @(msEQOn()), @"route": @(msEQRouteClass()), @"curves": curves};
    static NSDictionary *last;
    if ([next isEqualToDictionary:last]) return;
    if ([next writeToFile:[msAudioDir() stringByAppendingPathComponent:@"eq.plist"] atomically:YES]) {
        if (![next[@"on"] isEqual:last[@"on"]] || ![next[@"route"] isEqual:last[@"route"]])
            mslog(@"EQ %@, output %@", msEQOn() ? @"on" : @"off", msEQClassName(msEQRouteClass()));
        last = next;
        notify_post(MSEQNOTE);
    }
}
// Saving to prefs (not on every slider step): curves and names
static void msEQSave(void) {
    static BOOL pending;
    if (pending) return;
    pending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        pending = NO;
        CFPreferencesSetAppValue(CFSTR("EQCurves"), (__bridge CFPropertyListRef)[msEQCurves copy], CFSTR("com.goldenappleguy.mixer"));
        CFPreferencesSetAppValue(CFSTR("EQPresetNames"), (__bridge CFPropertyListRef)[msEQNames copy], CFSTR("com.goldenappleguy.mixer"));
        CFPreferencesAppSynchronize(CFSTR("com.goldenappleguy.mixer"));
        msReloadPrefs();
    });
}
// Changes to the curve of the output in use (or the shared one)
static void msEQSetBand(NSString *slot, NSUInteger band, float dB) {
    msEQLoadCurves();
    if (band >= MXEQ_BANDS_SB || !msEQCurves[slot]) return;
    msEQCurves[slot][band] = @(fminf(fmaxf(roundf(dB * 2) / 2, -12), 12));
    [msEQNames removeObjectForKey:slot];
    msWriteEQPlist();
    msEQSave();
}
static BOOL msEQApplyPreset(NSString *slot, NSString *name) {
    NSArray *g = msEQPresetGains(name);
    msEQLoadCurves();
    if (!g || !msEQCurves[slot]) return NO;
    msEQCurves[slot] = [g mutableCopy];
    msEQNames[slot] = name;
    msWriteEQPlist();
    msEQSave();
    return YES;
}

// Volume sliders above 100%: a buzz when a drag enters the 100% zone, and the value sticks to 100% inside it
static BOOL msSnapZone;
static void msSnapToUnity(UISlider *s) {
    if (msVolumeTop() <= 1.0) return;
    if (fabsf(s.value - 1.0f) >= 0.04f) { msSnapZone = NO; return; }
    if (!msSnapZone) {
        msSnapZone = YES;
        static UISelectionFeedbackGenerator *gen;
        if (!gen) gen = [UISelectionFeedbackGenerator new];
        [gen selectionChanged];
    }
    s.value = 1.0f;
}
// A notch at 100% on a slider that runs past it (drawn over the track; under the white thumb it is invisible)
static void msAddUnityNotch(UISlider *s) {
    CGRect track = [s trackRectForBounds:s.bounds];
    CGRect thumb = [s thumbRectForBounds:s.bounds trackRect:track value:1.0f];
    UIView *n = [[UIView alloc] initWithFrame:CGRectMake(CGRectGetMidX(thumb) - 1, CGRectGetMidY(track) - 4, 2, 8)];
    n.backgroundColor = [UIColor colorWithWhite:1 alpha:0.5];
    n.layer.cornerRadius = 1;
    n.userInteractionEnabled = NO;
    [s addSubview:n];
}

// Compact "making sound" badge: Apple's own equalizer vocabulary for exactly the binary fact the
// data can honestly state. Animates only while visible and playing.
@interface MSEqView : UIView
@property (nonatomic) BOOL running;
@end

@implementation MSEqView {
    NSArray *_bars;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.opaque = NO;
    self.backgroundColor = UIColor.clearColor;
    self.userInteractionEnabled = NO;
    self.hidden = YES;
    NSMutableArray *bars = [NSMutableArray array];
    static const CGFloat bw = 2.5, gap = 2.0;
    for (int i = 0; i < 3; i++) {
        UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(i * (bw + gap), 0, bw, frame.size.height)];
        bar.backgroundColor = [UIColor colorWithWhite:1 alpha:0.85];
        bar.layer.cornerRadius = bw / 2;
        [self addSubview:bar];
        [bars addObject:bar];
    }
    _bars = [bars copy];
    return self;
}

- (void)setRunning:(BOOL)running {
    if (running == _running) return;
    _running = running;
    self.hidden = !running;
    int i = 0;
    for (UIView *bar in _bars) {
        [bar.layer removeAllAnimations];
        if (running) {
            bar.layer.anchorPoint = CGPointMake(0.5, 1.0);
            CGRect f = bar.frame;
            f.origin.y = self.bounds.size.height - f.size.height;
            bar.frame = f;
            CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"transform.scale.y"];
            a.fromValue = @(0.2);
            a.toValue = @(1.0);
            a.duration = 0.45 + 0.14 * i;
            a.autoreverses = YES;
            a.repeatCount = HUGE_VALF;
            a.timeOffset = 0.21 * i;
            a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [bar.layer addAnimation:a forKey:@"eq"];
        } else {
            bar.transform = CGAffineTransformIdentity;
        }
        i++;
    }
}
@end

// ---- per-app output (iOS 17+). Mixer's audiomxd part (audio/Outputs.h) reads outputs.plist { displayID: "speaker" }
// and moves the app's audio live; no entry = the app follows the phone's output.
#define MSOUTFILE "/var/mobile/Library/Caches/com.apple.audiomxd/outputs.plist"
#define MSOUTREADY "/var/mobile/Library/Caches/com.apple.audiomxd/outputs.ready"
#define MSOUTNOTE "com.goldenappleguy.mixer.audio.outputs"
// each app's microphone with Bluetooth headphones, read by the audio part: { bundle ID: "phone" | "headset" };
// apps not in it follow Settings > Use iPhone Microphone (PhoneMic)
#define MSMICFILE "/var/mobile/Library/Caches/com.apple.audiomxd/mics.plist"
static NSString *const MSAppOutputsChanged = @"MSAppOutputsChanged";
static BOOL msMultiOutput(void) {
    // the audiomxd part says per-app output works on this iOS (it writes the file once its hooks are in)
    return access(MSOUTREADY, F_OK) == 0;
}
// The iPhone Speaker volume (Output Volume modules) lives in notify state, which a reboot clears: until Control
// Center loads a module the speaker would play at full level. Sent again here from the modules' saved setting.
#define MSSPKVOL "com.goldenappleguy.mixer.speaker.volume"
// The level is iOS's own media volume for the built-in speaker, the one the speaker uses with nothing connected: apps
// Mixer sends to the iPhone Speaker play at it, so a 0 saved there (turned down on the speaker some time) silenced them
// whatever Mixer's slider said. So the slider sets that volume (iOS 17: AVSystemController's ...ForRoute... calls,
// which reach a route that isn't the current one), and MSSPKIOS tells the audio part to put no gain of its own on top.
#define MSSPKIOS "com.goldenappleguy.mixer.speaker.ioslevel" // state 1: iOS's speaker volume carries the level
static id msSystemController(void) {
    Class k = NSClassFromString(@"AVSystemController");
    SEL s = NSSelectorFromString(@"sharedAVSystemController");
    return [k respondsToSelector:s] ? ((id (*)(id, SEL))objc_msgSend)(k, s) : nil;
}
static BOOL msIOSSpeakerVolume(float *out) {
    id c = msSystemController();
    SEL g = NSSelectorFromString(@"getVolumeForRoute:forCategory:mode:route:deviceIdentifier:andRouteSubtype:");
    if (![c respondsToSelector:g]) return NO;
    float v = -1;
    BOOL ok = ((BOOL (*)(id, SEL, float *, NSString *, NSString *, NSString *, NSString *, NSString *))objc_msgSend)(
        c, g, &v, @"Audio/Video", @"Default", @"Speaker", @"Speaker", nil);
    if (!ok || !(v >= 0 && v <= 1)) return NO;
    *out = v;
    return YES;
}
static void msSetIOSLevelFlag(BOOL on) {
    static int tok;
    if (!tok && notify_register_check(MSSPKIOS, &tok) != NOTIFY_STATUS_OK) { tok = 0; return; }
    uint64_t cur = 0;
    notify_get_state(tok, &cur);
    if ((cur == 1) == on) return;
    notify_set_state(tok, on ? 1 : 0);
    notify_post(MSSPKIOS);
}
// iOS's speaker volume to v; YES once iOS holds it (then the audio part's own gain stays at 1)
static BOOL msApplyIOSSpeakerVolume(float v) {
    float cur;
    if (!msIOSSpeakerVolume(&cur)) return NO;
    if (fabsf(cur - v) >= 0.002f) {
        id c = msSystemController();
        SEL s = NSSelectorFromString(@"setVolumeForRouteTo:forCategory:mode:route:deviceIdentifier:andRouteSubtype:");
        ((BOOL (*)(id, SEL, float, NSString *, NSString *, NSString *, NSString *, NSString *))objc_msgSend)(
            c, s, v, @"Audio/Video", @"Default", @"Speaker", @"Speaker", nil);
        if (!msIOSSpeakerVolume(&cur) || fabsf(cur - v) >= 0.01f) {
            mslog(@"OUTPUT speaker volume: iOS kept %.0f%% (asked %.0f%%)", cur * 100, v * 100);
            return NO;
        }
    }
    return YES;
}
// Every speaker volume change comes through here: the modules, the volume buttons, an app's own slider (app/Tweak.x)
static void msWatchSpeakerVolume(void) {
    static int tok;
    if (tok) return;
    notify_register_dispatch(MSSPKVOL, &tok, dispatch_get_main_queue(), ^(int t) {
        uint64_t cur = 0;
        notify_get_state(t, &cur);
        if (!cur) return;
        float v = fminf((cur - 1) / 1000.0f, 1);
        if (msMultiOutput() && msRouteIsBuiltIn()) msApplyIOSSpeakerVolume(v); // with another output, iOS's stays at 100%
        NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:@"com.goldenappleguy.mixer.outputvolume"];
        id old = [d objectForKey:@"speakerVolume"];
        if ([old isKindOfClass:NSNumber.class] && fabsf([old floatValue] - v) < 0.0005f) return;
        [d setFloat:v forKey:@"speakerVolume"];
    });
}
// iOS's speaker volume changed outside Mixer (the buttons with nothing connected): take it as the level, so the next
// change from Mixer doesn't jump back. At launch and when the phone's output changes.
static void msAdoptIOSSpeakerVolume(void) {
    float v;
    if (!msMultiOutput() || !msRouteIsBuiltIn() || !msIOSSpeakerVolume(&v)) return;
    static int tok;
    if (!tok && notify_register_check(MSSPKVOL, &tok) != NOTIFY_STATUS_OK) { tok = 0; return; }
    uint64_t cur = 0;
    notify_get_state(tok, &cur);
    uint64_t want = (uint64_t)lroundf(fminf(fmaxf(v, 0), 1) * 1000) + 1;
    if (cur && llabs((long long)cur - (long long)want) <= 2) return;
    notify_set_state(tok, want);
    notify_post(MSSPKVOL); // the watcher saves it and sets the flag; the modules and app sliders follow
    notify_post("com.goldenappleguy.mixer.outputvolume.changed");
    mslog(@"OUTPUT speaker volume follows iOS: %.0f%%", v * 100);
}
// iOS applies its speaker volume only when the speaker output starts, not while another output is in use (a change then
// never reaches the sound; a 0 saved on the speaker silenced apps sent there). So with another output in use, iOS's
// speaker volume is held at 100% and Mixer's audio part turns the speaker down to Mixer's level; on the speaker
// itself, iOS's volume is the level (set from it, and taken from it when the buttons change it).
static float msSpeakerLevel(void);
static CFAbsoluteTime msLastRouteChange; // main thread
static BOOL msAnyAppOnSpeaker(void) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:@MSOUTFILE];
    for (id v in d.allValues) if ([v isEqual:@"speaker"]) return YES;
    return NO;
}
static void msSyncIOSSpeaker(void) {
    if (!msMultiOutput()) return;
    msSetIOSLevelFlag(NO); // the audio part's own gain always applies on the speaker output
    // held at 100% only while an app is sent to the speaker: otherwise iOS keeps Mixer's level, so the speaker never
    // comes back at full volume without Mixer there to turn it down (removed, or not running)
    if (msRouteIsBuiltIn() || !msAnyAppOnSpeaker()) {
        float v = msSpeakerLevel();
        if (v >= 0) msApplyIOSSpeakerVolume(v);
    } else if (msApplyIOSSpeakerVolume(1.0f)) mslog(@"OUTPUT iOS speaker volume held at 100%% (Mixer sets the level)");
}
static float msSpeakerLevel(void) {
    static int tok;
    if (!tok && notify_register_check(MSSPKVOL, &tok) != NOTIFY_STATUS_OK) { tok = 0; return -1; }
    uint64_t cur = 0;
    notify_get_state(tok, &cur);
    return cur ? fminf((cur - 1) / 1000.0f, 1) : -1;
}
static void msRestoreSpeakerVolume(void) {
    msWatchSpeakerVolume();
    msAdoptIOSSpeakerVolume(); // on the speaker, iOS's own value wins (changed while Mixer wasn't running)
    static int tok; // kept registered: notifyd keeps a name's state only while someone is
    if (!tok && notify_register_check(MSSPKVOL, &tok) != NOTIFY_STATUS_OK) { tok = 0; return; }
    uint64_t cur = 0;
    notify_get_state(tok, &cur);
    id v = [[[NSUserDefaults alloc] initWithSuiteName:@"com.goldenappleguy.mixer.outputvolume"] objectForKey:@"speakerVolume"];
    if (!cur && [v isKindOfClass:NSNumber.class]) {
        notify_set_state(tok, (uint64_t)lroundf(fminf(fmaxf([v floatValue], 0), 1) * 1000) + 1);
        notify_post(MSSPKVOL);
        mslog(@"OUTPUT speaker volume restored to %.0f%%", [v floatValue] * 100);
    }
    msSyncIOSSpeaker();
}
// ---- volume buttons with two outputs (iOS 17+, Settings > Volume Buttons). While the phone's output is headphones (or a
// car, AirPlay), a press moves it and the iPhone Speaker by the same step, and Mixer's own volume display shows a slider for each
// (iOS's display shows only one). Otherwise the buttons work as usual. Main thread.
static id msVolumeController(void);
static BOOL msRouteIsBuiltIn(void);
static NSString *msRouteSymbol(void);
#define MSOVCHANGED "com.goldenappleguy.mixer.outputvolume.changed"
static NSUserDefaults *msOutputVolumeDefaults(void) {
    static NSUserDefaults *d; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [[NSUserDefaults alloc] initWithSuiteName:@"com.goldenappleguy.mixer.outputvolume"]; });
    return d;
}
static float msSpeakerVolume(void) {
    id v = [msOutputVolumeDefaults() objectForKey:@"speakerVolume"];
    return [v isKindOfClass:NSNumber.class] ? [v floatValue] : 1.0f;
}
static void msSetSpeakerVolume(float v) {
    v = fminf(fmaxf(v, 0), 1);
    [msOutputVolumeDefaults() setFloat:v forKey:@"speakerVolume"];
    static int tok;
    if (!tok && notify_register_check(MSSPKVOL, &tok) != NOTIFY_STATUS_OK) { tok = 0; return; }
    notify_set_state(tok, (uint64_t)lroundf(v * 1000) + 1);
    notify_post(MSSPKVOL);
    notify_post(MSOVCHANGED); // the Output Volume modules follow
}
static id msSystemController(void);
// The phone's output's media volume, asked of iOS's audio service. Not MPVolumeController's volumeValue: that takes the
// level of any volume change iOS announces, and setting the iPhone Speaker's volume (Mixer's speaker level) is one,
// so it would report the speaker's level as the phone's output's.
static float msRouteVolume(void) {
    id sc = msSystemController();
    SEL g = NSSelectorFromString(@"getActiveCategoryVolume:andName:");
    if ([sc respondsToSelector:g]) {
        float v = -1; NSString *name = nil;
        BOOL ok = ((BOOL (*)(id, SEL, float *, NSString **))objc_msgSend)(sc, g, &v, &name);
        if (ok && v >= 0 && v <= 1) return v;
    }
    id c = msVolumeController();
    SEL s = NSSelectorFromString(@"volumeValue");
    return [c respondsToSelector:s] ? ((float (*)(id, SEL))objc_msgSend)(c, s) : AVAudioSession.sharedInstance.outputVolume;
}
static void msSetRouteVolume(float v) {
    id c = msVolumeController();
    SEL s = NSSelectorFromString(@"setVolumeValue:");
    if ([c respondsToSelector:s]) ((void (*)(id, SEL, float))objc_msgSend)(c, s, fminf(fmaxf(v, 0), 1));
}
// media volume only (not a call or the ringer), with the phone's output somewhere other than the speaker
static BOOL msTwoOutputs(void) {
    // the speaker counts whether or not anything plays there yet: its level is kept for when something does
    if (!msMultiOutput() || msRouteIsBuiltIn()) return NO;
    Class k = NSClassFromString(@"AVSystemController");
    id c = [k respondsToSelector:NSSelectorFromString(@"sharedAVSystemController")] ? ((id (*)(id, SEL))objc_msgSend)(k, NSSelectorFromString(@"sharedAVSystemController")) : nil;
    SEL g = NSSelectorFromString(@"getActiveCategoryVolume:andName:");
    if (![c respondsToSelector:g]) return NO;
    float v = 0; NSString *name = nil;
    ((BOOL (*)(id, SEL, float *, NSString **))objc_msgSend)(c, g, &v, &name);
    return [name isEqualToString:@"Audio/Video"];
}

// the display: a panel under the status bar, one row per output (symbol + slider), gone 2 s after the last change.
// Its window only takes touches on the panel; the sliders can be dragged.
static void msSetAppOutput(NSString *app, NSString *output);
#define MSOutSide 34.0 // an app pill's output button
#define MSOutGap 8.0
@interface MSVolumeWindow : UIWindow
@end
@implementation MSVolumeWindow
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    UIView *v = [super hitTest:p withEvent:e];
    // the pills' plain panel (room around the pills and output buttons) passes touches to the app behind it
    if (v.class == UIView.class && v.superview == self.rootViewController.view) return nil;
    return v == self || v == self.rootViewController.view ? nil : v;
}
// never the key window: SpringBoard's volume button recognizers follow the key window
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)_canBecomeKeyWindow { return NO; }
- (BOOL)_canAffectStatusBarAppearance { return NO; }
- (void)makeKeyWindow {}
@end
static __weak id msVolumeControlInstance; // SpringBoard's SBVolumeControl, seen on the first press
// During a run of presses the route's level is counted on from the last target: iOS applies each step a moment later,
// so reading it per press often gave the level before the previous step and the pill stepped back and forth. It is
// read for real once the presses stop. Dragging the pill sets it too.
static float msPressRouteTarget;
static CFTimeInterval msLastPressAt;
static NSUInteger msPressRun;
@interface MSVolumeHUD : NSObject
+ (instancetype)shared;
- (void)showRoute:(float)route speaker:(float)speaker;
- (void)hideNow;
- (BOOL)isShowing;
- (void)layoutPills;
- (void)placeIcons;
- (void)refreshAppOutputs;
@end
// the display's root: shown on the lock screen too (UIKit hides a controller's views there unless it says YES)
@interface MSVolumeRootController : UIViewController
@end
@implementation MSVolumeRootController
- (BOOL)_canShowWhileLocked { return YES; }
// sized (first shown) or turned: the pills go where iOS puts its own for this shape
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [[MSVolumeHUD shared] layoutPills];
    [[MSVolumeHUD shared] placeIcons];
}
@end
static float msControlValue(UIControl *c) { return [c respondsToSelector:@selector(value)] ? ((float (*)(id, SEL))objc_msgSend)(c, @selector(value)) : 0; }
static void msControlSetNow(UIControl *c, float v) {
    SEL sa = @selector(setValue:animated:);
    if ([c respondsToSelector:sa]) ((void (*)(id, SEL, float, BOOL))objc_msgSend)(c, sa, v, NO);
    else if ([c respondsToSelector:@selector(setValue:)]) ((void (*)(id, SEL, float))objc_msgSend)(c, @selector(setValue:), v);
}
// Moves a slider toward a level with a critically damped spring, one step per screen refresh (settles in about
// 0.25 s). A new target bends the motion already under way, so quick presses glide instead of restarting, and the
// same target again changes nothing. The slider's own animated setter runs Control Center's slow spring (the pills
// trailed the presses), and its fill ignores UIView animations.
@interface MSSliderEaser : NSObject
+ (void)ease:(UIControl *)c to:(float)v;
+ (void)glide:(UIControl *)c to:(float)v over:(double)secs;
@end
@implementation MSSliderEaser {
    CADisplayLink *_link;
    CFTimeInterval _last;
    NSMapTable<UIControl *, NSMutableArray<NSNumber *> *> *_runs; // control -> [position, velocity, target]
}
+ (instancetype)shared { static MSSliderEaser *e; static dispatch_once_t once; dispatch_once(&once, ^{ e = [MSSliderEaser new]; }); return e; }
+ (void)ease:(UIControl *)c to:(float)v { [[self shared] ease:c to:v freq:24]; }
// a steady glide that reaches v in secs: for a stream of changes that arrive a few times a second (an app's own
// volume slider), so the control moves the whole time instead of jumping and stopping
+ (void)glide:(UIControl *)c to:(float)v over:(double)secs { [[self shared] ease:c to:v freq:-secs]; }
- (void)ease:(UIControl *)c to:(float)v freq:(double)freq {
    if (!c) return;
    if (!_runs) _runs = [NSMapTable weakToStrongObjectsMapTable];
    NSMutableArray<NSNumber *> *r = [_runs objectForKey:c];
    if (r) { r[2] = @(v); r[3] = @(freq); }
    else {
        float from = msControlValue(c);
        if (fabsf(from - v) < 0.001f) return;
        r = [@[@(from), @0.0, @(v), @(freq)] mutableCopy];
        [_runs setObject:r forKey:c];
    }
    if (freq < 0) r[1] = @((v - r[0].doubleValue) / MAX(-freq, 0.016)); // glide: the speed that arrives on time
    if (!_link) {
        _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
        [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        _link.paused = YES;
    }
    if (_link.paused) { _last = CACurrentMediaTime(); _link.paused = NO; }
}
- (void)tick:(CADisplayLink *)link {
    CFTimeInterval now = CACurrentMediaTime();
    double dt = MIN(MAX(now - _last, 0.001), 1.0 / 30); // a dropped frame doesn't jump
    _last = now;
    NSMutableArray *done = [NSMutableArray array];
    for (UIControl *c in _runs) {
        NSMutableArray<NSNumber *> *r = [_runs objectForKey:c];
        const double w = r[3].doubleValue; // spring frequency, critically damped: 24 settles in about 0.25 s
        if (w < 0) { // glide: steady speed, stops on the target
            double x = r[0].doubleValue, vel = r[1].doubleValue, target = r[2].doubleValue;
            double nx = x + vel * dt;
            if (vel == 0 || (vel > 0 ? nx >= target : nx <= target)) { nx = target; [done addObject:c]; }
            r[0] = @(nx);
            if (!c.isTracking) msControlSetNow(c, (float)nx);
            else [done addObject:c];
            continue;
        }
        double x = r[0].doubleValue, vel = r[1].doubleValue, target = r[2].doubleValue;
        for (double left = dt; left > 1e-6; left -= 1.0 / 240) { // small steps: a stiff spring stays stable at 30 fps
            double h = MIN(left, 1.0 / 240);
            double acc = w * w * (target - x) - 2 * w * vel;
            vel += acc * h;
            x += vel * h;
        }
        if (fabs(target - x) < 0.001 && fabs(vel) < 0.01) { x = target; [done addObject:c]; }
        r[0] = @(x); r[1] = @(vel);
        if (!c.isTracking) msControlSetNow(c, (float)x);
        else [done addObject:c]; // a finger has it
    }
    for (UIControl *c in done) [_runs removeObjectForKey:c];
    if (!_runs.count) link.paused = YES;
}
@end
static void msControlSetValue(UIControl *c, float v, BOOL animated) {
    if (animated) [MSSliderEaser ease:c to:v];
    else msControlSetNow(c, v);
}
@implementation MSVolumeHUD {
    MSVolumeWindow *_window;
    id _stockHidden; // SpringBoard's own "volume HUD hidden" assertion, held while ours shows
    UIView *_panel;  // what fades in and out: the two pills, or the fallback panel
    UIControl *_route, *_speaker;
    UIImageView *_routeIcon; // fallback panel only
    NSString *_routeGlyph;
    NSTimer *_hide;
    id _pillSettings; // SpringBoard's SBElasticHUDSettings, when the pills are SpringBoard's
    BOOL _pillsWide;
    BOOL _followsVolume;
    CFTimeInterval _lastOutsideAt; // the last outside change that moved the pill
    // one pill per app playing (its volume, as in the mixer), after the two outputs' pills
    NSMutableArray<UIControl *> *_apps;
    NSArray<NSDictionary *> *_appRows;
    float _appTop;      // the apps' highest level (100%, or 150/200% with Volume Boost): a pill's full length
    BOOL _appAtSnap;    // the dragged app pill is held at 100%
    NSMutableArray<UIButton *> *_appOuts; // under each app pill (beside it sideways): where it plays, a tap switches
}
+ (instancetype)shared { static MSVolumeHUD *h; static dispatch_once_t once; dispatch_once(&once, ^{ h = [MSVolumeHUD new]; }); return h; }
- (void)watch:(UIControl *)c action:(SEL)action {
    [c addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    [c addTarget:self action:@selector(touched) forControlEvents:UIControlEventTouchDown];
    [c addTarget:self action:@selector(released) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
}
// SpringBoard's own volume pill (SBElasticSliderView, iOS 16+) at SpringBoard's own size and place: by the volume
// buttons on the left edge. Two of them side by side, the phone's output then the iPhone Speaker.
- (double)setting:(NSString *)key from:(id)settings {
    id v = nil;
    @try { v = [settings valueForKey:key]; } @catch (NSException *e) {}
    return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 0;
}
- (BOOL)buildPillsIn:(UIView *)root {
    Class pill = NSClassFromString(@"SBElasticSliderView"), domain = NSClassFromString(@"SBElasticHUDDomain");
    id settings = [domain respondsToSelector:@selector(rootSettings)] ? ((id (*)(id, SEL))objc_msgSend)(domain, @selector(rootSettings)) : nil;
    if (!pill || !settings) return NO;
    // state 1 is the full pill iOS shows when touched (iOS 17: 47 x 148), with its glyph and draggable; state 2 is the
    // thin bar shown during presses (7 x 134), too thin for two outputs' glyphs
    double w = [self setting:@"portraitState1Width" from:settings], h = [self setting:@"portraitState1Height" from:settings];
    double cy = [self setting:@"volumeButtonsCenterY" from:settings];
    mslog(@"VOLUME pills: portrait %.0fx%.0f landscape %.0fx%.0f, x %.0f, top %.0f, centre y %.0f, corner %.2f / %.2f",
          w, h, [self setting:@"landscapeState1Width" from:settings], [self setting:@"landscapeState1Height" from:settings],
          [self setting:@"onscreenLeadingMargin" from:settings], [self setting:@"onscreenTopMargin" from:settings], cy,
          [self setting:@"portraitCornerRadiusFraction" from:settings], [self setting:@"landscapeCornerRadiusFraction" from:settings]);
    if (w < 10 || h < 40 || cy < h / 2) return NO;
    _pillSettings = settings;
    _panel = [[UIView alloc] initWithFrame:CGRectZero];
    [root addSubview:_panel];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightSemibold];
    for (int i = 0; i < 2; i++) {
        UIControl *s = [[pill alloc] initWithFrame:CGRectMake(0, 0, w, h)];
        if (i == 1 && [s respondsToSelector:@selector(setGlyphImage:)])
            ((void (*)(id, SEL, id))objc_msgSend)(s, @selector(setGlyphImage:), [[UIImage systemImageNamed:@"iphone.gen3" withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]);
        [_panel addSubview:s];
        if (i == 0) _route = s; else _speaker = s;
    }
    [self layoutPills];
    return YES;
}
// Where iOS puts its own pill: upright by the volume buttons in portrait; lying along the top edge, centred, when the
// screen is wider than tall (a turned Home Screen, iPad). Mixer's two sit side by side, or one above the other.
- (void)layoutPills {
    id st = _pillSettings;
    UIView *root = _panel.superview;
    if (!st || !root) return;
    CGSize b = root.bounds.size;
    if (b.width < 1 || b.height < 1) return; // not sized yet: laid out again once it is
    BOOL wide = b.width > b.height;
    if (wide == _pillsWide && !CGRectIsEmpty(_panel.frame)) return;
    _pillsWide = wide;
    double w, h, frac;
    if (!wide) {
        w = [self setting:@"portraitState1Width" from:st]; h = [self setting:@"portraitState1Height" from:st];
        frac = [self setting:@"portraitCornerRadiusFraction" from:st];
        double x = [self setting:@"onscreenLeadingMargin" from:st], cy = [self setting:@"volumeButtonsCenterY" from:st];
        NSUInteger n = 2 + _apps.count;
        _panel.frame = CGRectMake(x, cy - h / 2, w * n + 10 * (n - 1), h + (_appOuts.count ? MSOutGap + MSOutSide : 0));
    } else {
        w = [self setting:@"landscapeState1Width" from:st]; h = [self setting:@"landscapeState1Height" from:st];
        frac = [self setting:@"landscapeCornerRadiusFraction" from:st];
        if (w < 40 || h < 10) { w = [self setting:@"portraitState1Height" from:st]; h = [self setting:@"portraitState1Width" from:st]; }
        if (w < h) { double t = w; w = h; h = t; } // lying down
        double top = MAX([self setting:@"onscreenTopMargin" from:st], root.safeAreaInsets.top);
        NSUInteger n = 2 + _apps.count;
        _panel.frame = CGRectMake((b.width - w) / 2, top, w + (_appOuts.count ? MSOutGap + MSOutSide : 0), h * n + 10 * (n - 1));
    }
    NSMutableArray *pills = [NSMutableArray arrayWithObjects:_route, _speaker, nil];
    if (_apps.count) [pills addObjectsFromArray:_apps];
    for (NSUInteger i = 0; i < pills.count; i++) {
        UIControl *s = pills[i];
        s.frame = wide ? CGRectMake(0, i * (h + 10), w, h) : CGRectMake(i * (w + 10), 0, w, h);
        if ([s respondsToSelector:@selector(setAxis:)]) ((void (*)(id, SEL, long long))objc_msgSend)(s, @selector(setAxis:), wide ? 1 : 2);
        if ([s respondsToSelector:@selector(setContinuousSliderCornerRadius:)] && frac > 0)
            ((void (*)(id, SEL, double))objc_msgSend)(s, @selector(setContinuousSliderCornerRadius:), MIN(w, h) * frac);
    }
    for (NSUInteger i = 0; i < _appOuts.count && i < _apps.count; i++) {
        CGRect f = _apps[i].frame;
        _appOuts[i].frame = wide ? CGRectMake(CGRectGetMaxX(f) + MSOutGap, CGRectGetMidY(f) - MSOutSide / 2, MSOutSide, MSOutSide)
                                 : CGRectMake(CGRectGetMidX(f) - MSOutSide / 2, CGRectGetMaxY(f) + MSOutGap, MSOutSide, MSOutSide);
    }
}
- (void)buildPanelIn:(UIView *)root {
    UIVisualEffectView *panel = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];
    panel.layer.cornerRadius = 24;
    panel.layer.cornerCurve = kCACornerCurveContinuous;
    panel.clipsToBounds = YES;
    panel.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:panel];
    _panel = panel;
    UISlider *(^slider)(void) = ^UISlider *{
        UISlider *s = [UISlider new];
        s.minimumTrackTintColor = UIColor.whiteColor;
        s.maximumTrackTintColor = [UIColor colorWithWhite:1 alpha:0.25];
        s.thumbTintColor = UIColor.whiteColor;
        return s;
    };
    UIStackView *(^row)(UIImageView *, UIView *) = ^UIStackView *(UIImageView *icon, UIView *s) {
        icon.tintColor = UIColor.whiteColor;
        icon.contentMode = UIViewContentModeScaleAspectFit;
        icon.preferredSymbolConfiguration = [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightSemibold];
        [icon.widthAnchor constraintEqualToConstant:28].active = YES;
        UIStackView *r = [[UIStackView alloc] initWithArrangedSubviews:@[icon, s]];
        r.spacing = 12;
        r.alignment = UIStackViewAlignmentCenter;
        return r;
    };
    _route = slider();
    _speaker = slider();
    _routeIcon = [UIImageView new];
    UIStackView *rows = [[UIStackView alloc] initWithArrangedSubviews:@[row(_routeIcon, _route), row([[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"iphone.gen3"]], _speaker)]];
    rows.axis = UILayoutConstraintAxisVertical;
    rows.spacing = 10;
    rows.translatesAutoresizingMaskIntoConstraints = NO;
    [panel.contentView addSubview:rows];
    [NSLayoutConstraint activateConstraints:@[
        [panel.topAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.topAnchor constant:8],
        [panel.centerXAnchor constraintEqualToAnchor:root.centerXAnchor],
        [panel.widthAnchor constraintEqualToConstant:MIN(UIScreen.mainScreen.bounds.size.width - 32, 340)],
        [rows.topAnchor constraintEqualToAnchor:panel.contentView.topAnchor constant:14],
        [rows.bottomAnchor constraintEqualToAnchor:panel.contentView.bottomAnchor constant:-14],
        [rows.leadingAnchor constraintEqualToAnchor:panel.contentView.leadingAnchor constant:16],
        [rows.trailingAnchor constraintEqualToAnchor:panel.contentView.trailingAnchor constant:-18],
    ]];
}
// The phone's output volume changed somewhere else while the pills show (an app's own slider, Control Center):
// the pill follows. Changes from a press are the press's own (its target may lead iOS's value): left alone.
- (void)systemVolumeChanged:(NSNotification *)n {
    if (!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(), ^{ [self systemVolumeChanged:n]; }); return; }
    if (![self isShowing] || [self anyTracking] || CACurrentMediaTime() - msLastPressAt < 0.6) return;
    NSString *cat = n.userInfo[@"AVSystemController_AudioCategoryNotificationParameter"];
    if ([cat isKindOfClass:NSString.class] && ![cat hasPrefix:@"Audio/Video"]) return; // the ringer, a call
    float v = msRouteVolume(); // the notification carries no level on iOS 17 (and comes twice): read it
    if (fabsf(v - msControlValue(_route)) < 0.004f) return;
    msPressRouteTarget = v;
    // iOS sends these about every 0.11 s during a drag, so the pill glides over the time since the last one
    CFTimeInterval now = CACurrentMediaTime(), gap = now - _lastOutsideAt;
    _lastOutsideAt = now;
    [MSSliderEaser glide:_route to:v over:(gap > 0.03 && gap < 0.3) ? gap : 0.12];
    [self armHide];
}
- (void)build {
    if (!_followsVolume) {
        _followsVolume = YES;
        for (NSString *name in @[@"AVSystemController_SystemVolumeDidChangeNotification", @"SystemVolumeDidChange"])
            [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(systemVolumeChanged:) name:name object:nil];
    }
    // the phone's own screen: a CarPlay scene is a window scene too, and can be the active one in a car
    UIWindowScene *scene = nil;
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        if (![sc isKindOfClass:UIWindowScene.class] || ((UIWindowScene *)sc).screen != UIScreen.mainScreen) continue;
        if (!scene || sc.activationState == UISceneActivationStateForegroundActive) scene = (UIWindowScene *)sc;
    }
    _window = scene ? [[MSVolumeWindow alloc] initWithWindowScene:scene] : [[MSVolumeWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    _window.windowLevel = UIWindowLevelAlert + 10;
    _window.backgroundColor = UIColor.clearColor;
    MSVolumeRootController *vc = [MSVolumeRootController new];
    vc.view.backgroundColor = UIColor.clearColor;
    _window.rootViewController = vc;
    BOOL pills = NO;
    @try { pills = [self buildPillsIn:vc.view]; } @catch (NSException *e) { mslog(@"VOLUME pills failed: %@", e.reason); pills = NO; }
    if (!pills) { [_panel removeFromSuperview]; _route = _speaker = nil; [self buildPanelIn:vc.view]; }
    [self watch:_route action:@selector(routeMoved)];
    [self watch:_speaker action:@selector(speakerMoved)];
    _route.accessibilityLabel = @"Phone Output Volume";
    _speaker.accessibilityLabel = @"iPhone Speaker Volume";
}
- (void)showRoute:(float)route speaker:(float)speaker {
    if (_window && (!_window.windowScene || _window.windowScene.screen != UIScreen.mainScreen)) { // its scene went away
        [_hide invalidate];
        _window.hidden = YES;
        _window = nil; _panel = nil; _route = _speaker = nil; _routeIcon = nil; _routeGlyph = nil; _pillSettings = nil;
        _apps = nil; _appRows = nil;
    }
    if (!_window) [self build];
    [self syncApps];
    [self layoutPills];
    [self placeIcons];
    NSString *glyph = msRouteSymbol();
    if (![glyph isEqualToString:_routeGlyph]) {
        _routeGlyph = glyph;
        UIImage *img = [UIImage systemImageNamed:glyph withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightSemibold]] ?: [UIImage systemImageNamed:@"headphones"];
        if (_routeIcon) _routeIcon.image = img;
        else if ([_route respondsToSelector:@selector(setGlyphImage:)]) ((void (*)(id, SEL, id))objc_msgSend)(_route, @selector(setGlyphImage:), [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]);
    }
    if (!_route.isTracking) msControlSetValue(_route, route, !_window.hidden);
    if (!_speaker.isTracking) msControlSetValue(_speaker, speaker, !_window.hidden);
    if (!_stockHidden) {
        id vc = [NSClassFromString(@"SBVolumeControl") respondsToSelector:NSSelectorFromString(@"sharedInstance")] ? ((id (*)(id, SEL))objc_msgSend)(NSClassFromString(@"SBVolumeControl"), NSSelectorFromString(@"sharedInstance")) : nil;
        if (!vc) vc = msVolumeControlInstance;
        SEL acq = NSSelectorFromString(@"acquireVolumeHUDHiddenAssertionForReason:");
        if ([vc respondsToSelector:acq]) _stockHidden = ((id (*)(id, SEL, id))objc_msgSend)(vc, acq, @"Mixer");
        SEL hideNow = NSSelectorFromString(@"hideVolumeHUDIfVisible");
        if ([vc respondsToSelector:hideNow]) ((void (*)(id, SEL))objc_msgSend)(vc, hideNow);
    }
    if (_window.hidden || _panel.alpha < 1) {
        _window.hidden = NO;
        [_window layoutIfNeeded]; // sizes the root on first show, so the pills are placed for this shape before they fade in
        [UIView animateWithDuration:0.2 animations:^{ self->_panel.alpha = 1; }];
    }
    [self armHide];
}
- (BOOL)isShowing { return _window && !_window.hidden && _panel.alpha > 0; }
- (BOOL)anyTracking {
    if (_route.isTracking || _speaker.isTracking) return YES;
    for (UIControl *c in _apps) if (c.isTracking) return YES;
    return NO;
}
// An app's icon for its pill's glyph: rounded, at the glyph's size, drawn as is (not tinted like a symbol)
static UIImage *msPillIcon(NSString *bundle) {
    if (!bundle.length || [bundle isEqualToString:@"com.apple.WebKit.GPU"]) bundle = @"com.apple.mobilesafari";
    SEL sel = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
    UIImage *icon = [UIImage respondsToSelector:sel] ? ((UIImage *(*)(id, SEL, NSString *, int, CGFloat))objc_msgSend)(UIImage.class, sel, bundle, 2, UIScreen.mainScreen.scale) : nil;
    if (!icon) return [UIImage systemImageNamed:@"app"];
    CGFloat side = 22;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, side, side) cornerRadius:side * 0.225] addClip];
        [icon drawInRect:CGRectMake(0, 0, side, side)];
    }];
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}
// The apps playing now get a pill each (pills only, not the fallback panel); a new set of apps rebuilds them. Each
// pill shows the app's volume as a share of the highest level, like the mixer's slider.
- (void)syncApps {
    if (!_pillSettings || !_panel) return;
    NSArray<NSDictionary *> *rows = msPlayingVolumeApps();
    // as many as fit beside the two output pills: 3 upright, 2 sideways (playing apps come first)
    CGSize sz = _panel.superview.bounds.size;
    NSUInteger cap = sz.width > sz.height ? 2 : 3;
    if (rows.count > cap) rows = [rows subarrayWithRange:NSMakeRange(0, cap)];
    _appTop = (float)msVolumeTop();
    NSArray *ids = [rows valueForKey:@"id"], *had = [_appRows valueForKey:@"id"] ?: @[];
    if (![ids isEqualToArray:had]) {
        for (UIControl *c in _apps) [c removeFromSuperview];
        for (UIButton *b in _appOuts) [b removeFromSuperview];
        _apps = [NSMutableArray array];
        _appOuts = msMultiOutput() ? [NSMutableArray array] : nil; // per-app output works here (iOS 17+)
        Class pill = NSClassFromString(@"SBElasticSliderView");
        CGRect f = _route.bounds;
        for (NSDictionary *row in rows) {
            UIControl *c = [[pill alloc] initWithFrame:f];
            // iOS cuts a pill's glyph out of the pill (destOut), so a coloured icon came out grey. The pill gets a clear
            // glyph of the icon's size (it still places it, and nothing is cut out); the icon goes beside it in the same
            // view, so it moves with the pill when it stretches (placeIcons)
            UIImage *icon = msPillIcon(row[@"id"]);
            UIImage *clear = [[[UIGraphicsImageRenderer alloc] initWithSize:icon.size] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {}];
            clear = [clear imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
            if ([c respondsToSelector:@selector(setGlyphImage:)]) ((void (*)(id, SEL, id))objc_msgSend)(c, @selector(setGlyphImage:), clear);
            UIImageView *iv = [[UIImageView alloc] initWithImage:icon];
            iv.userInteractionEnabled = NO;
            iv.tag = 0x4d53; // 'MS'
            objc_setAssociatedObject(c, "msGlyph", clear, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(c, "msIcon", iv, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            c.accessibilityLabel = [NSString stringWithFormat:@"%@ Volume", msNameOf(row[@"id"]) ?: row[@"id"]];
            [self watch:c action:@selector(appMoved:)];
            [_panel addSubview:c];
            [_apps addObject:c];
            if (_appOuts) {
                UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
                b.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.85];
                b.layer.cornerRadius = MSOutSide / 2;
                b.tintColor = UIColor.whiteColor;
                [b addTarget:self action:@selector(appOutputTapped:) forControlEvents:UIControlEventTouchUpInside];
                [_panel addSubview:b];
                [_appOuts addObject:b];
            }
        }
        _panel.frame = CGRectZero; // laid out again for the new count
    }
    _appRows = rows;
    [self refreshAppOutputs];
    for (NSUInteger i = 0; i < _apps.count && i < rows.count; i++) {
        UIControl *c = _apps[i];
        if (c.isTracking) continue;
        msControlSetValue(c, [rows[i][@"volume"] floatValue] / MAX(_appTop, 0.01f), !_window.hidden);
    }
}
// The pill's glyph view: the image view showing the icon we gave it (found once it's laid out)
static UIImageView *msGlyphView(UIView *v, UIImage *img) {
    for (UIView *sub in v.subviews) {
        if (sub.tag == 0x4d53) continue;
        if ([sub isKindOfClass:UIImageView.class] && ((UIImageView *)sub).image == img) return (UIImageView *)sub;
        UIImageView *f = msGlyphView(sub, img);
        if (f) return f;
    }
    return nil;
}
- (void)placeIcons {
    static BOOL told;
    for (UIControl *c in _apps) {
        UIImageView *iv = objc_getAssociatedObject(c, "msIcon");
        UIImage *clear = objc_getAssociatedObject(c, "msGlyph");
        if (![iv isKindOfClass:UIImageView.class]) continue;
        [c layoutIfNeeded];
        UIImageView *g = msGlyphView(c, clear);
        if (!g || CGRectIsEmpty(g.bounds) || !g.superview) { iv.hidden = YES; continue; }
        if (!told) {
            told = YES;
            NSMutableString *chain = [NSMutableString string];
            for (UIView *v = g; v && v != c; v = v.superview)
                [chain appendFormat:@" %@(a%.2f%@)", NSStringFromClass(v.class), v.alpha, v.layer.compositingFilter ? [NSString stringWithFormat:@" %@", v.layer.compositingFilter] : @""];
            mslog(@"VOLUME app pill glyph:%@", chain);
        }
        if (iv.superview != g.superview) [g.superview addSubview:iv];
        iv.frame = g.frame;
        iv.autoresizingMask = g.autoresizingMask;
        iv.hidden = NO;
        [g.superview bringSubviewToFront:iv];
    }
}
// The output button's glyph: the iPhone when the app is set to the speaker, else the phone's output's own kind
- (void)refreshAppOutputs {
    if (!_appOuts.count) return;
    NSDictionary *outs = [NSDictionary dictionaryWithContentsOfFile:@MSOUTFILE] ?: @{};
    NSString *type = msRoutePort().portType;
    NSString *route = msRouteIsAirPlay() ? @"airplayaudio"
        : [type isEqualToString:AVAudioSessionPortCarAudio] ? @"car.fill"
        : ([type isEqualToString:AVAudioSessionPortBluetoothA2DP] || [type isEqualToString:AVAudioSessionPortBluetoothHFP] ||
           [type isEqualToString:AVAudioSessionPortBluetoothLE] || [type isEqualToString:AVAudioSessionPortHeadphones]) ? @"headphones"
        : @"hifispeaker.fill";
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightSemibold];
    for (NSUInteger i = 0; i < _appOuts.count && i < _appRows.count; i++) {
        NSString *app = _appRows[i][@"id"];
        BOOL spk = [outs[app] isEqual:@"speaker"];
        UIButton *b = _appOuts[i];
        [b setImage:[UIImage systemImageNamed:spk ? @"iphone" : route withConfiguration:cfg] forState:UIControlStateNormal];
        b.accessibilityLabel = [NSString stringWithFormat:@"%@ Output", msNameOf(app) ?: app];
        b.accessibilityValue = spk ? @"iPhone Speaker" : @"Phone Output";
    }
}
- (void)appOutputTapped:(UIButton *)b {
    NSUInteger i = [_appOuts indexOfObject:b];
    if (i == NSNotFound || i >= _appRows.count) return;
    NSString *app = _appRows[i][@"id"];
    NSDictionary *outs = [NSDictionary dictionaryWithContentsOfFile:@MSOUTFILE] ?: @{};
    BOOL spk = [outs[app] isEqual:@"speaker"];
    msSetAppOutput(app, spk ? nil : @"speaker");
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    [self refreshAppOutputs];
    [self armHide];
}
- (void)appMoved:(UIControl *)c {
    NSUInteger i = [_apps indexOfObject:c];
    if (i == NSNotFound || i >= _appRows.count) return;
    float frac = msControlValue(c), v = frac * _appTop;
    // above 100% is possible: the pill catches 100% within 5% of its length, with a tap, and holds it until the finger
    // is 8% away, so 100% is easy to land on and to leave
    if (_appTop > 1.001f) {
        float off = fabsf(frac - 1.0f / _appTop);
        BOOL near = off < (_appAtSnap ? 0.08f : 0.05f);
        if (near) {
            v = 1.0f;
            msControlSetNow(c, 1.0f / _appTop); // the pill shows it held there too
            if (!_appAtSnap) {
                _appAtSnap = YES;
                [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
            }
        } else _appAtSnap = NO;
    }
    mixerWriteVolumeKeys(_appRows[i][@"keys"], v);
    [self armHide];
}
- (void)armHide {
    [_hide invalidate];
    _hide = [NSTimer scheduledTimerWithTimeInterval:2.0 target:self selector:@selector(hide) userInfo:nil repeats:NO];
}
- (void)hide {
    if ([self anyTracking]) { [self armHide]; return; }
    [UIView animateWithDuration:0.25 animations:^{ self->_panel.alpha = 0; } completion:^(BOOL done) {
        if (self->_panel.alpha != 0) return;
        self->_window.hidden = YES;
        SEL inv = NSSelectorFromString(@"invalidate");
        if ([self->_stockHidden respondsToSelector:inv]) ((void (*)(id, SEL))objc_msgSend)(self->_stockHidden, inv);
        self->_stockHidden = nil;
    }];
}
- (void)hideNow {
    if (!_window || _window.hidden) return;
    [_hide invalidate];
    [_panel.layer removeAllAnimations];
    _panel.alpha = 0;
    _window.hidden = YES;
    SEL inv = NSSelectorFromString(@"invalidate");
    if ([_stockHidden respondsToSelector:inv]) ((void (*)(id, SEL))objc_msgSend)(_stockHidden, inv);
    _stockHidden = nil;
}
- (void)touched { [_hide invalidate]; _appAtSnap = NO; }
- (void)released { [self armHide]; }
- (void)routeMoved {
    msPressRouteTarget = msControlValue(_route);
    msSetRouteVolume(msPressRouteTarget);
}
- (void)speakerMoved { msSetSpeakerVolume(msControlValue(_speaker)); }
@end

static void (*msOrigChangeVolume)(id, SEL, float);
// Settings > Volume Buttons > Change All Outputs (on by default)
static BOOL msVolumeButtonsAll(void) { return msPrefNumber(@"VolumeButtonsAll", 1, 0, 1) != 0; }
static void msChangeVolume(id self, SEL _cmd, float delta) {
    msVolumeControlInstance = self;
    if (!msVolumeButtonsAll() || !msTwoOutputs()) {
        msPressRun++; // a pending re-check from an earlier press doesn't bring Mixer's display back
        [[MSVolumeHUD shared] hideNow]; // iOS's own display shows for this press: let it (Mixer's holds it hidden)
        msOrigChangeVolume(self, _cmd, delta);
        return;
    }
    CFTimeInterval now = CACurrentMediaTime();
    float base = now - msLastPressAt < 1.0 ? msPressRouteTarget : msRouteVolume();
    msLastPressAt = now;
    msOrigChangeVolume(self, _cmd, delta); // the phone's output, as iOS does it (its display stays hidden: see MSVolumeHUD)
    msPressRouteTarget = fminf(fmaxf(base + delta, 0), 1);
    float speaker = fminf(fmaxf(msSpeakerVolume() + delta, 0), 1);
    msSetSpeakerVolume(speaker);
    [[MSVolumeHUD shared] showRoute:msPressRouteTarget speaker:speaker];
    NSUInteger run = ++msPressRun;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        // still pressing, or Mixer's display is gone (faded, or the phone is back to one output): nothing to correct
        if (run != msPressRun || ![[MSVolumeHUD shared] isShowing] || !msTwoOutputs()) return;
        msPressRouteTarget = msRouteVolume();
        [[MSVolumeHUD shared] showRoute:msPressRouteTarget speaker:msSpeakerVolume()];
    });
}
static void msInstallVolumeButtonHooks(void) {
    static BOOL done;
    if (done || NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 17) return;
    typedef void (*MSHookMessageEx_t)(Class, SEL, IMP, IMP *);
    MSHookMessageEx_t hook = (MSHookMessageEx_t)dlsym(RTLD_DEFAULT, "MSHookMessageEx");
    Class k = NSClassFromString(@"SBVolumeControl");
    SEL change = NSSelectorFromString(@"changeVolumeByDelta:");
    if (!hook || !k || !class_getInstanceMethod(k, change) || !class_getInstanceMethod(k, NSSelectorFromString(@"acquireVolumeHUDHiddenAssertionForReason:"))) { mslog(@"VOLUME buttons: SBVolumeControl methods missing, not hooked"); return; }
    done = YES;
    hook(k, change, (IMP)msChangeVolume, (IMP *)&msOrigChangeVolume);
}
// ---- audio self-heal. Mixer's audio part loads when the audio daemon starts. If the daemon restarted while tweaks were
// off (safe mode), it runs without it until it restarts again: no mixing, no per-app volume. The audio part publishes
// its daemon's pid. Safe mode ends with a respring, so SpringBoard looks right after it starts (a few times in the first
// minutes) and, when the running daemon isn't Mixer's, stops it once: iOS starts it again, with Mixer. Never during a
// call or while audio plays. Later, opening Control Center looks again (no timer runs): then the mixer only shows a
// note, and a tap on it restarts the audio. Switch audioheal.off: never by itself.
#define MSAUDIOPID "com.goldenappleguy.mixer.audio.pid"
static BOOL msAudioMissing; // main thread: shown in the mixer
static const char *msAudioDaemonName(void) { return access("/usr/libexec/audiomxd", F_OK) == 0 ? "audiomxd" : "mediaserverd"; }
static int msAudioDaemonPID(void) {
    const char *want = msAudioDaemonName();
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t len = 0;
    if (sysctl(mib, 4, NULL, &len, NULL, 0) != 0 || !len) return 0;
    len += len / 4;
    struct kinfo_proc *procs = malloc(len);
    if (!procs) return 0;
    int found = 0;
    if (sysctl(mib, 4, procs, &len, NULL, 0) == 0)
        for (size_t i = 0; i < len / sizeof *procs; i++)
            if (!strncmp(procs[i].kp_proc.p_comm, want, MAXCOMLEN)) { found = procs[i].kp_proc.p_pid; break; }
    free(procs);
    return found;
}
// 0 = Mixer's audio part is in the running daemon (or no daemon runs), else the daemon's pid
static int msAudioDaemonWithoutMixer(void) {
    static int tok;
    if (!tok && notify_register_check(MSAUDIOPID, &tok) != NOTIFY_STATUS_OK) { tok = 0; return 0; }
    uint64_t loaded = 0;
    notify_get_state(tok, &loaded);
    int daemon = msAudioDaemonPID();
    return daemon > 0 && (uint64_t)daemon != loaded ? daemon : 0;
}
static void msSetAudioMissing(BOOL missing) {
    if (msAudioMissing == missing) return;
    msAudioMissing = missing;
    if (activeMixerView && ![(UIView *)activeMixerView isHidden]) [(id)activeMixerView performSelector:@selector(rebuild)];
}
static void msAudioHealthCheck(BOOL mayRestart);
static BOOL msCallActive(void) {
    static id observer;
    if (!observer) { Class c = NSClassFromString(@"CXCallObserver"); observer = c ? [c new] : nil; }
    @try { for (id call in [observer valueForKey:@"calls"]) if (![[call valueForKey:@"hasEnded"] boolValue]) return YES; } @catch (NSException *e) {}
    return NO;
}
// user: a tap on the mixer's note (no limits but a call). Otherwise once per daemon, twice per SpringBoard, idle only.
static void msRestartAudioDaemon(int daemon, BOOL user) {
    static NSMutableSet *tried;
    static int tries;
    if (!tried) tried = [NSMutableSet set];
    NSString *why = nil;
    if (msCallActive()) why = @"a call is active";
    else if (!user && access(AUDIOHEALOFF, F_OK) == 0) why = @"audioheal.off";
    else if (!user && ([tried containsObject:@(daemon)] || tries >= 2)) why = @"already tried";
    else if (!user && AVAudioSession.sharedInstance.otherAudioPlaying) why = @"audio is playing";
    if (why) { mslog(@"AUDIO %s (pid %d) runs without Mixer's audio part: not restarted (%@)", msAudioDaemonName(), daemon, why); return; }
    if (!user) { tries++; [tried addObject:@(daemon)]; }
    int r = kill(daemon, SIGTERM);
    mslog(@"AUDIO %s (pid %d) runs without Mixer's audio part: restarted it%@%@", msAudioDaemonName(), daemon, user ? @" (tap)" : @"",
          r == 0 ? @"" : [NSString stringWithFormat:@" FAILED (errno %d)", errno]);
    // the new daemon publishes within a second: look again, which also takes the mixer's note away
    if (r == 0) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ msAudioHealthCheck(NO); });
}
// Looks once; a mismatch is checked again 5 s later (a daemon that is just starting publishes within a second).
static void msAudioHealthCheck(BOOL mayRestart) {
    static BOOL confirming;
    if (confirming) return;
    if (!msAudioDaemonWithoutMixer()) {
        if (msAudioMissing) mslog(@"AUDIO %s has Mixer's audio part again", msAudioDaemonName());
        msSetAudioMissing(NO);
        return;
    }
    confirming = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        confirming = NO;
        int daemon = msAudioDaemonWithoutMixer();
        msSetAudioMissing(daemon != 0);
        if (daemon && mayRestart) msRestartAudioDaemon(daemon, NO);
        else if (daemon) mslog(@"AUDIO %s (pid %d) runs without Mixer's audio part", msAudioDaemonName(), daemon);
    });
}
static void msAudioHealthCheck(BOOL mayRestart);
static void msUserRestartAudio(void) {
    int daemon = msAudioDaemonWithoutMixer();
    if (daemon) msRestartAudioDaemon(daemon, YES);
    else msSetAudioMissing(NO);
}
static void msStartAudioHealth(void) {
    static BOOL started;
    if (started) return;
    started = YES;
    // right after a respring (safe mode ends with one), when audio is most likely idle: now and a few times more
    for (NSNumber *t in @[@0, @35, @90, @180])
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(t.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ msAudioHealthCheck(YES); });
}
static void msAudioHealthOnControlCenter(void) {
    static CFAbsoluteTime last;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - last < 60) return;
    last = now;
    msAudioHealthCheck(NO);
}
static NSString *msAppOutput(NSString *app) {
    if (!app) return nil;
    id v = [NSDictionary dictionaryWithContentsOfFile:@MSOUTFILE][app];
    return [v isKindOfClass:NSString.class] ? v : nil;
}
// Each app's in-app part reads com.goldenappleguy.mixer.speaker.<app> (1 = on the iPhone Speaker): it then ignores
// "headphones removed", asks iOS not to interrupt it when the headphones go, and its volume sliders set the
// Speaker's volume (app/Tweak.x). Main thread.
#define MSOUTREADYNOTE "com.goldenappleguy.mixer.outputs.ready" // state 1: per-app output works (apps show Mixer's menu)
static void msPublishSpeakerApps(void) {
    static int readyTok = -1;
    if (readyTok == -1 && notify_register_check(MSOUTREADYNOTE, &readyTok) != NOTIFY_STATUS_OK) readyTok = -1;
    if (readyTok != -1) notify_set_state(readyTok, msMultiOutput() ? 1 : 0);
    static NSMutableDictionary<NSString *, NSNumber *> *tokens;
    static NSMutableDictionary<NSString *, NSNumber *> *published;
    if (!published) published = [NSMutableDictionary dictionary];
    if (!tokens) tokens = [NSMutableDictionary dictionary];
    NSDictionary *rules = [NSDictionary dictionaryWithContentsOfFile:@MSOUTFILE];
    NSMutableSet *apps = [NSMutableSet setWithArray:tokens.allKeys];
    [apps addObjectsFromArray:rules.allKeys];
    for (NSString *app in apps) {
        if (![app isKindOfClass:NSString.class]) continue;
        NSNumber *t = tokens[app];
        int tok;
        if (t) tok = t.intValue;
        else if (notify_register_check([@"com.goldenappleguy.mixer.speaker." stringByAppendingString:app].UTF8String, &tok) == NOTIFY_STATUS_OK) tokens[app] = @(tok);
        else continue;
        uint64_t on = [rules[app] isEqual:@"speaker"] ? 1 : 0;
        notify_set_state(tok, on); // registered tokens keep the state alive
        // a running app re-applies its session preference when this changes (see app/Tweak.x)
        if (!published[app] || published[app].unsignedLongLongValue != on) {
            published[app] = @(on);
            notify_post([@"com.goldenappleguy.mixer.speaker." stringByAppendingString:app].UTF8String);
        }
    }
}
static void msSetAppOutput(NSString *app, NSString *output) {
    if (!app) return;
    NSMutableDictionary *d = [[NSDictionary dictionaryWithContentsOfFile:@MSOUTFILE] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (output) d[app] = output; else [d removeObjectForKey:app];
    [d writeToFile:@MSOUTFILE atomically:YES];
    msPublishSpeakerApps();
    notify_post(MSOUTNOTE);
    msSyncIOSSpeaker();
    mslog(@"OUTPUT %@ -> %@", app, output ?: @"phone output");
    [NSNotificationCenter.defaultCenter postNotificationName:MSAppOutputsChanged object:nil];
}
// the phone's current output, through MediaPlayer's volume controller (follows AirPlay, unlike SpringBoard's own session)
static id msVolumeController(void) {
    static id c; static dispatch_once_t once;
    dispatch_once(&once, ^{ Class k = NSClassFromString(@"MPVolumeController"); c = k ? [k new] : nil; });
    return c;
}
static NSString *msRouteLabel(void) {
    id c = msVolumeController();
    NSString *l = [c respondsToSelector:NSSelectorFromString(@"volumeControlLabel")] ? ((NSString *(*)(id, SEL))objc_msgSend)(c, NSSelectorFromString(@"volumeControlLabel")) : nil;
    return [l isKindOfClass:NSString.class] && l.length ? l : nil;
}
static AVAudioSessionPortDescription *msRoutePort(void) { return AVAudioSession.sharedInstance.currentRoute.outputs.firstObject; }
static BOOL msRouteIsAirPlay(void) {
    NSString *l = msRouteLabel();
    AVAudioSessionPortDescription *o = msRoutePort();
    if ([o.portType isEqualToString:AVAudioSessionPortAirPlay]) return YES;
    if (!l || (o.portName && [l isEqualToString:o.portName])) return NO;
    return ![l isEqualToString:UIDevice.currentDevice.model] && ![l isEqualToString:UIDevice.currentDevice.name] && ![l isEqualToString:@"iPhone"];
}
static BOOL msRouteIsBuiltIn(void) {
    if (msRouteIsAirPlay()) return NO;
    NSString *t = msRoutePort().portType;
    return !t || [t isEqualToString:AVAudioSessionPortBuiltInSpeaker] || [t isEqualToString:AVAudioSessionPortBuiltInReceiver];
}
static NSString *msRouteName(void) {
    if (msRouteIsBuiltIn()) return @"iPhone";
    return msRouteLabel() ?: msRoutePort().portName ?: @"Headphones";
}
// ---- the phone's output's battery levels (iOS 17+): MediaControls' route controller, as iOS's own picker shows them.
// Published for the apps' output cards (MXBattery.h). Main thread.
static uint64_t msBatteryState;
static id msOutputRouteController;
static uint64_t msReadBattery(void) {
    id rc = msOutputRouteController;
    SEL sr = NSSelectorFromString(@"systemOutputDeviceRoute"), sb = NSSelectorFromString(@"batteryLevel");
    id route = [rc respondsToSelector:sr] ? ((id (*)(id, SEL))objc_msgSend)(rc, sr) : nil;
    id b = [route respondsToSelector:sb] ? ((id (*)(id, SEL))objc_msgSend)(route, sb) : nil;
    if (!b) return 0;
    // levels come as fractions (0.8) or percentages (80): fractions only when none is above 1, so a 1% level isn't 100%
    NSMutableArray *vals = [NSMutableArray array];
    BOOL fractions = YES;
    for (NSString *k in @[@"leftPercentage", @"rightPercentage", @"casePercentage", @"singlePercentage"]) {
        SEL s = NSSelectorFromString(k);
        id n = [b respondsToSelector:s] ? ((id (*)(id, SEL))objc_msgSend)(b, s) : nil;
        if (![n isKindOfClass:NSNumber.class]) n = @0;
        if ([n doubleValue] > 1.0) fractions = NO;
        [vals addObject:n];
    }
    uint64_t state = 0; int shift = 0;
    for (NSNumber *n in vals) {
        double v = n.doubleValue * (fractions ? 100 : 1);
        if (v > 0) state |= (uint64_t)(MIN(lround(v), 100) + 1) << shift;
        shift += 8;
    }
    return state;
}
static void msPublishBattery(void) {
    uint64_t s = msReadBattery();
    if (s == msBatteryState) return;
    msBatteryState = s;
    static int tok = -1;
    if (tok == -1 && notify_register_check(MXBATTERYNOTE, &tok) != NOTIFY_STATUS_OK) tok = -1;
    if (tok != -1) notify_set_state(tok, s);
    notify_post(MXBATTERYNOTE);
    mslog(@"route battery: %@", mxBatteryText(s) ?: @"none");
}
@interface MSBatteryWatch : NSObject
@end
@implementation MSBatteryWatch
- (void)systemOutputDeviceRouteControllerDidUpdateOutputDevices:(id)c { dispatch_async(dispatch_get_main_queue(), ^{ msPublishBattery(); }); }
- (void)systemOutputDeviceRouteControllerDidUpdateOutputDeviceProperties:(id)c { dispatch_async(dispatch_get_main_queue(), ^{ msPublishBattery(); }); }
@end
static void msStartBatteryWatch(void) {
    if (msOutputRouteController || NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 17) return;
    dlopen("/System/Library/PrivateFrameworks/MediaControls.framework/MediaControls", RTLD_LAZY);
    Class k = NSClassFromString(@"MRUSystemOutputDeviceRouteController");
    if (!k) return;
    @try {
        msOutputRouteController = [k new];
        static MSBatteryWatch *watch; watch = [MSBatteryWatch new];
        SEL add = NSSelectorFromString(@"addObserver:");
        if ([msOutputRouteController respondsToSelector:add]) ((void (*)(id, SEL, id))objc_msgSend)(msOutputRouteController, add, watch);
    } @catch (NSException *e) { msOutputRouteController = nil; return; }
    msPublishBattery();
}
// "AirPods Pro" menus: the battery levels after "Phone Output"
static NSString *msPhoneOutputSubtitle(void) {
    NSString *b = mxBatteryText(msBatteryState);
    return b ? [@"Phone Output  ·  " stringByAppendingString:b] : @"Phone Output";
}
static NSString *msRouteSymbol(void) {
    if (msRouteIsAirPlay()) {
        NSString *l = msRouteLabel().lowercaseString;
        return [l containsString:@"tv"] ? @"appletv.fill" : [l containsString:@"homepod"] ? @"homepod.fill" : @"airplayaudio";
    }
    if (msRouteIsBuiltIn()) return @"iphone.gen3";
    AVAudioSessionPortDescription *o = msRoutePort();
    NSString *n = o.portName.lowercaseString ?: @"";
    if ([n containsString:@"airpods max"]) return @"airpodsmax";
    if ([n containsString:@"airpods pro"]) return @"airpodspro";
    if ([n containsString:@"airpods"]) return @"airpods";
    if ([o.portType isEqualToString:AVAudioSessionPortCarAudio]) return @"car.fill";
    return @"headphones";
}

// output button. A round button (no animated glyph) that opens iOS's own output picker by pressing the
// button inside a hidden AVRoutePickerView. Shared by the mixer rows and Mixer Player (through MSMediaBridge
// +outputButton:, which gives the bare glyph with no circle so it can be larger). A press lights it briefly.
@interface MSOutputButton : UIButton
@property (nonatomic, strong) UIView *picker;
@property (nonatomic, strong) UIView *glow;
@property (nonatomic) BOOL plain;
@property (nonatomic) CGFloat glyphSize;
// per-app output: the app this button picks an output for (a mixer row or a Mixer Player page)
@property (nonatomic, copy) NSString *app;
@property (nonatomic) BOOL isMixerGlyph; // made with another symbol (Mixer Player's mixer button): not an output glyph
@end
@implementation MSOutputButton
+ (instancetype)buttonWithSize:(CGFloat)size { return [self buttonWithSize:size plain:NO]; }
+ (instancetype)buttonWithSize:(CGFloat)size plain:(BOOL)plain { return [self buttonWithSize:size plain:plain symbol:nil]; }
// symbol: another glyph in the same style (Mixer Player's mixer button); such a button has no picker, and
// its owner adds the action.
+ (instancetype)buttonWithSize:(CGFloat)size plain:(BOOL)plain symbol:(NSString *)symbol {
    MSOutputButton *b = [MSOutputButton buttonWithType:UIButtonTypeCustom];
    b.frame = CGRectMake(0, 0, size, size);
    b.plain = plain;
    b.backgroundColor = plain ? UIColor.clearColor : [UIColor colorWithWhite:1 alpha:0.16];
    b.layer.cornerRadius = size / 2;
    b.clipsToBounds = YES;
    b.adjustsImageWhenHighlighted = NO;
    // the press light: a white disc behind the glyph that fades in on touch and out after
    b.glow = [[UIView alloc] initWithFrame:b.bounds];
    b.glow.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    b.glow.backgroundColor = [UIColor colorWithWhite:1 alpha:plain ? 0.28 : 0.3];
    b.glow.userInteractionEnabled = NO;
    b.glow.alpha = 0;
    [b addSubview:b.glow];
    b.glyphSize = size * (plain ? 0.58 : 0.42);
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:b.glyphSize weight:UIImageSymbolWeightSemibold];
    [b setImage:[UIImage systemImageNamed:symbol ?: @"airplayaudio" withConfiguration:cfg] forState:UIControlStateNormal];
    b.tintColor = UIColor.whiteColor;
    b.accessibilityLabel = symbol ? @"Volume Mixer" : @"Output";
    b.isMixerGlyph = symbol != nil;
    if (!symbol) {
        [NSNotificationCenter.defaultCenter addObserver:b selector:@selector(routeChanged) name:AVAudioSessionRouteChangeNotification object:nil];
        [b refreshGlyph];
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dlopen("/System/Library/Frameworks/AVKit.framework/AVKit", RTLD_NOW); });
    Class rpc = symbol ? Nil : NSClassFromString(@"AVRoutePickerView");
    if (rpc) {
        b.picker = [[rpc alloc] initWithFrame:b.bounds];
        b.picker.alpha = 0;
        b.picker.userInteractionEnabled = NO;
        SEL pv = NSSelectorFromString(@"setPrioritizesVideoDevices:");
        if ([b.picker respondsToSelector:pv]) ((void (*)(id, SEL, BOOL))objc_msgSend)(b.picker, pv, NO);
        [b addSubview:b.picker];
    }
    [b addTarget:b action:@selector(pressDown) forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
    [b addTarget:b action:@selector(pressUp) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];
    if (!symbol) [b addTarget:b action:@selector(tapped) forControlEvents:UIControlEventTouchUpInside];
    return b;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = MIN(self.bounds.size.width, self.bounds.size.height) / 2;
    [self sendSubviewToBack:self.glow];
}
- (void)pressDown {
    [self.glow.layer removeAllAnimations];
    [UIView animateWithDuration:0.08 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.glow.alpha = 1;
        self.imageView.transform = CGAffineTransformMakeScale(0.9, 0.9);
    } completion:nil];
}
- (void)pressUp {
    [UIView animateWithDuration:0.35 delay:0.05 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
        self.glow.alpha = 0;
        self.imageView.transform = CGAffineTransformIdentity;
    } completion:nil];
}
static UIButton *msFindButton(UIView *v) {
    for (UIView *c in v.subviews) {
        if ([c isKindOfClass:UIButton.class]) return (UIButton *)c;
        UIButton *f = msFindButton(c);
        if (f) return f;
    }
    return nil;
}
- (NSString *)currentApp { return self.app; }
- (void)setApp:(NSString *)app { _app = [app copy]; [self setupAppMenu]; }
// With the audiomxd part installed, a tap opens a menu: the phone's output, iPhone Speaker (when the phone plays
// somewhere else), and Other Outputs (iOS's picker, for the whole phone). Without it, a tap opens iOS's picker as before.
- (void)setupAppMenu {
    if (!self.app || self.isMixerGlyph) return;
    if (!msMultiOutput()) { // not (or no longer) there: a tap opens iOS's picker
        self.showsMenuAsPrimaryAction = NO;
        self.menu = nil;
        [self refreshGlyph];
        return;
    }
    if (self.menu) { [self refreshGlyph]; return; }
    __weak MSOutputButton *weakSelf = self;
    if (@available(iOS 15.0, *)) { // the menu is built each time it opens (uncached deferred element)
        UIDeferredMenuElement *items = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^done)(NSArray<UIMenuElement *> *)) {
            MSOutputButton *me = weakSelf;
            done(me ? [me menuItems] : @[]);
        }];
        self.menu = [UIMenu menuWithTitle:@"" children:@[items]];
    } else return;
    self.showsMenuAsPrimaryAction = YES;
    [NSNotificationCenter.defaultCenter removeObserver:self name:MSAppOutputsChanged object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshGlyph) name:MSAppOutputsChanged object:nil];
    [self refreshGlyph];
}
- (NSArray<UIMenuElement *> *)menuItems {
    NSString *app = [self currentApp];
    if (!app) return @[];
    BOOL speaker = [msAppOutput(app) isEqualToString:@"speaker"];
    BOOL builtIn = msRouteIsBuiltIn();
    NSMutableArray *items = [NSMutableArray array];
    UIAction *route = [UIAction actionWithTitle:msRouteName() image:[UIImage systemImageNamed:msRouteSymbol()] identifier:nil handler:^(UIAction *a) { msSetAppOutput(app, nil); }];
    route.state = speaker && !builtIn ? UIMenuElementStateOff : UIMenuElementStateOn;
    if (@available(iOS 15.0, *)) route.subtitle = msPhoneOutputSubtitle();
    [items addObject:route];
    if (!builtIn) {
        UIAction *spk = [UIAction actionWithTitle:@"iPhone Speaker" image:[UIImage systemImageNamed:@"iphone.gen3"] identifier:nil handler:^(UIAction *a) { msSetAppOutput(app, @"speaker"); }];
        spk.state = speaker ? UIMenuElementStateOn : UIMenuElementStateOff;
        [items addObject:spk];
    }
    __weak MSOutputButton *weakSelf = self;
    UIAction *other = [UIAction actionWithTitle:@"Other Outputs" image:[UIImage systemImageNamed:@"airplayaudio"] identifier:nil handler:^(UIAction *a) {
        // after the menu has gone
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf openPicker]; });
    }];
    [items addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[other]]];
    return items;
}
// the glyph shows the device the app plays on: an iPhone while the app is on the speaker and something else is
// the phone's output, otherwise the phone's output itself (AirPods Pro, headphones, car, Apple TV...)
- (void)refreshGlyph {
    if (self.isMixerGlyph) return;
    NSString *app = [self currentApp];
    // a rule left in outputs.plist does nothing while the audiomxd part has per-app output off
    BOOL speaker = app && msMultiOutput() && [msAppOutput(app) isEqualToString:@"speaker"] && !msRouteIsBuiltIn();
    NSString *sym = speaker ? @"iphone.gen3" : msRouteSymbol();
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:self.glyphSize ?: 18 weight:UIImageSymbolWeightSemibold];
    UIImage *img = [UIImage systemImageNamed:sym withConfiguration:cfg] ?: [UIImage systemImageNamed:@"airplayaudio" withConfiguration:cfg];
    [self setImage:img forState:UIControlStateNormal];
}
- (void)routeChanged { dispatch_async(dispatch_get_main_queue(), ^{ [self refreshGlyph]; }); }
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) return;
    // the route may have changed while it was off screen, and audiomxd may have restarted (outputs.ready comes back
    // once its hooks are in): the menu is set up or taken away here too
    if (self.app) [self setupAppMenu];
    else [self refreshGlyph];
}
- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }
- (void)tapped {
    if (self.showsMenuAsPrimaryAction) return; // the menu handles it
    [self openPicker];
}
- (void)openPicker {
    UIButton *inner = msFindButton(self.picker);
    mslog(@"OUTPUT picker %@", inner ? @"opened" : @"MISSING inner button");
    [inner sendActionsForControlEvents:UIControlEventTouchUpInside];
}
@end

// Closes Control Center and opens the app (mixer icon, player artwork)
// SpringBoard's Control Center object: SBControlCenterController's shared instance through iOS 17,
// SBControlCenterCoordinator's on iOS 18 (the controller became per screen and lost +sharedInstance). Both answer
// isPresented/isVisible/presentAnimated:/dismissAnimated:. nil if neither exists.
static id msCCController(void) {
    for (NSString *n in @[@"SBControlCenterController", @"SBControlCenterCoordinator"]) {
        Class c = objc_getClass(n.UTF8String);
        if (![c respondsToSelector:@selector(sharedInstance)]) continue;
        @try {
            id o = ((id (*)(id, SEL))objc_msgSend)(c, @selector(sharedInstance));
            if (o) return o;
        } @catch (NSException *e) {}
    }
    return nil;
}

static void msOpenApp(NSString *b) {
    if (!b.length) return;
    @try {
        id ctl = msCCController();
        if ([ctl respondsToSelector:@selector(dismissAnimated:)]) ((void (*)(id, SEL, BOOL))objc_msgSend)(ctl, @selector(dismissAnimated:), YES);
        UIApplication *app = UIApplication.sharedApplication;
        SEL launch = NSSelectorFromString(@"launchApplicationWithIdentifier:suspended:");
        if ([app respondsToSelector:launch]) {
            ((BOOL (*)(id, SEL, NSString *, BOOL))objc_msgSend)(app, launch, b, NO);
        } else {
            Class ws = objc_getClass("LSApplicationWorkspace");
            id w = ws ? ((id (*)(id, SEL))objc_msgSend)(ws, NSSelectorFromString(@"defaultWorkspace")) : nil;
            SEL open = NSSelectorFromString(@"openApplicationWithBundleID:");
            if ([w respondsToSelector:open]) ((BOOL (*)(id, SEL, NSString *))objc_msgSend)(w, open, b);
        }
    } @catch (NSException *e) { mslog(@"open %@ exception %@", b, e.name); }
}

// A tap that opens an app while the phone is locked goes through the tapped module's own Control Center context
// (openApplication:completionHandler:, what Apple's app modules use): it asks for Face ID or the passcode and opens
// the app after. Mixer's plain open started the app behind the lock screen, and SBSRequestPasscodeUnlockAlertUI
// called from inside SpringBoard returned at once without asking.
static BOOL msUILocked(void) {
    id m = [objc_getClass("SBLockScreenManager") respondsToSelector:@selector(sharedInstance)] ? [objc_getClass("SBLockScreenManager") performSelector:@selector(sharedInstance)] : nil;
    return [m respondsToSelector:@selector(isUILocked)] && ((BOOL (*)(id, SEL))objc_msgSend)(m, @selector(isUILocked));
}
static id msModuleContextFor(UIView *view) {
    for (UIResponder *r = view; r; r = r.nextResponder) {
        if (![r respondsToSelector:@selector(contentModuleContext)]) continue;
        id ctx = ((id (*)(id, SEL))objc_msgSend)(r, @selector(contentModuleContext));
        if ([ctx respondsToSelector:@selector(openApplication:completionHandler:)]) return ctx;
    }
    return nil;
}
static void msOpenAppByUser(NSString *b, UIView *from) {
    if (!b.length) return;
    id ctx = msUILocked() ? msModuleContextFor(from) : nil;
    if (!ctx) { msOpenApp(b); return; }
    mslog(@"open %@: locked, opening through Control Center", b);
    ((void (*)(id, SEL, NSString *, id))objc_msgSend)(ctx, @selector(openApplication:completionHandler:), b, ^(id result) {
        mslog(@"open %@: Control Center finished (%p)", b, result);
    });
}

@class MSMediaBridge;
@interface NSObject (MSMediaBridgePlaying)
+ (BOOL)isPlaying:(NSString *)b;
@end
// ---- The equalizer panel: opened from the EQ button in Mixer Volumes' top row, over the mixer. Edits the curve of
// the output in use (or the shared curve). Tag 999997 so the mixer's rebuild leaves it in place.
static void msSetPref(NSString *key, id value);
@interface MSEQPanel : UIView
@property (nonatomic, strong) UISwitch *onSwitch;
@property (nonatomic, strong) UILabel *outputLabel;
@property (nonatomic, strong) UIButton *presetButton;
@property (nonatomic, strong) NSMutableArray<UISlider *> *sliders;
@property (nonatomic, strong) NSMutableArray<UILabel *> *valueLabels;
@property (nonatomic, copy) NSString *slot;
@property (nonatomic, copy) void (^onClose)(void);
- (void)reload;
@end

@implementation MSEQPanel {
    id _routeObserver;
    NSTimeInterval _lastCommit;
    CGSize _built;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.tag = 999997;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.backgroundColor = UIColor.clearColor;
    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    blur.frame = self.bounds;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    blur.userInteractionEnabled = NO;
    [self addSubview:blur];
    __weak typeof(self) weakSelf = self;
    _routeObserver = [NSNotificationCenter.defaultCenter addObserverForName:AVAudioSessionRouteChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf reload]; });
    }];
    return self;
}
- (void)dealloc { if (_routeObserver) [NSNotificationCenter.defaultCenter removeObserver:_routeObserver]; }

- (void)layoutSubviews {
    [super layoutSubviews];
    if (CGSizeEqualToSize(self.bounds.size, _built)) return;
    _built = self.bounds.size;
    [self build];
}

- (void)build {
    for (UIView *v in [self.subviews copy]) if (![v isKindOfClass:UIVisualEffectView.class]) [v removeFromSuperview];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    if (w < 100 || h < 120) return;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(8, 10, 36, 32);
    [close setImage:[UIImage systemImageNamed:@"chevron.left" withConfiguration:cfg] forState:UIControlStateNormal];
    close.tintColor = UIColor.whiteColor;
    close.accessibilityLabel = @"Back";
    [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:close];
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(48, 10, w - 48 - 70, 32)];
    title.text = @"Equalizer";
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    [self addSubview:title];
    self.onSwitch = [UISwitch new];
    self.onSwitch.frame = CGRectMake(w - 12 - self.onSwitch.bounds.size.width, 11, self.onSwitch.bounds.size.width, self.onSwitch.bounds.size.height);
    self.onSwitch.accessibilityLabel = @"Equalizer";
    [self.onSwitch addTarget:self action:@selector(switchChanged:) forControlEvents:UIControlEventValueChanged];
    [self addSubview:self.onSwitch];
    self.outputLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 50, w * 0.5 - 16, 28)];
    self.outputLabel.textColor = [UIColor colorWithWhite:1 alpha:0.7];
    self.outputLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    self.outputLabel.adjustsFontSizeToFitWidth = YES;
    [self addSubview:self.outputLabel];
    self.presetButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.presetButton.frame = CGRectMake(w * 0.5, 50, w * 0.5 - 12, 28);
    self.presetButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
    self.presetButton.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    self.presetButton.tintColor = UIColor.whiteColor;
    self.presetButton.showsMenuAsPrimaryAction = YES;
    self.presetButton.accessibilityLabel = @"Preset";
    [self addSubview:self.presetButton];
    // ten columns: value on top, vertical slider, frequency below
    CGFloat top = 86, bottom = h - 12, colW = (w - 16) / MXEQ_BANDS_SB;
    CGFloat sliderLen = MAX(60, bottom - top - 40);
    UIView *cols = [[UIView alloc] initWithFrame:CGRectMake(8, top, w - 16, bottom - top)];
    cols.autoresizingMask = UIViewAutoresizingNone;
    [self addSubview:cols];
    // a line at 0 dB behind the sliders
    UIView *zero = [[UIView alloc] initWithFrame:CGRectMake(0, 18 + sliderLen / 2, cols.bounds.size.width, 1)];
    zero.backgroundColor = [UIColor colorWithWhite:1 alpha:0.15];
    [cols addSubview:zero];
    NSArray *freqs = @[@"31", @"62", @"125", @"250", @"500", @"1k", @"2k", @"4k", @"8k", @"16k"];
    self.sliders = [NSMutableArray array];
    self.valueLabels = [NSMutableArray array];
    for (int b = 0; b < MXEQ_BANDS_SB; b++) {
        CGFloat cx = colW * (b + 0.5);
        UILabel *val = [[UILabel alloc] initWithFrame:CGRectMake(cx - colW / 2, 0, colW, 16)];
        val.textColor = [UIColor colorWithWhite:1 alpha:0.8];
        val.font = [UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightMedium];
        val.textAlignment = NSTextAlignmentCenter;
        val.adjustsFontSizeToFitWidth = YES;
        [cols addSubview:val];
        [self.valueLabels addObject:val];
        UISlider *sl = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, sliderLen, 28)];
        sl.minimumValue = -12;
        sl.maximumValue = 12;
        [sl setMinimumTrackImage:msPillImage(4, 0.9, YES) forState:UIControlStateNormal];
        [sl setMaximumTrackImage:msPillImage(4, 0.25, YES) forState:UIControlStateNormal];
        [sl setThumbImage:msPillImage(18, 1.0, YES) forState:UIControlStateNormal];
        sl.transform = CGAffineTransformMakeRotation(-M_PI_2);
        sl.center = CGPointMake(cx, 18 + sliderLen / 2);
        sl.tag = b;
        sl.accessibilityLabel = [NSString stringWithFormat:@"%@ Hz", freqs[b]];
        [sl addTarget:self action:@selector(bandChanged:) forControlEvents:UIControlEventValueChanged];
        [sl addTarget:self action:@selector(bandDone:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        UITapGestureRecognizer *dbl = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(bandDoubleTapped:)];
        dbl.numberOfTapsRequired = 2;
        [sl addGestureRecognizer:dbl];
        [cols addSubview:sl];
        [self.sliders addObject:sl];
        UILabel *fl = [[UILabel alloc] initWithFrame:CGRectMake(cx - colW / 2, 18 + sliderLen + 4, colW, 14)];
        fl.text = freqs[b];
        fl.textColor = [UIColor colorWithWhite:1 alpha:0.6];
        fl.font = [UIFont systemFontOfSize:10 weight:UIFontWeightMedium];
        fl.textAlignment = NSTextAlignmentCenter;
        [cols addSubview:fl];
    }
    [self reload];
}

- (void)reload {
    if (!self.sliders.count) return;
    NSUInteger cls = msEQRouteClass();
    self.slot = msEQSlot(cls);
    self.onSwitch.on = msEQOn();
    self.outputLabel.text = msEQSameAll() ? @"All Outputs" : msEQClassName(cls);
    NSArray<NSNumber *> *g = msEQGains(self.slot);
    for (int b = 0; b < MXEQ_BANDS_SB && b < (int)g.count; b++) {
        if (!self.sliders[b].tracking) self.sliders[b].value = g[b].floatValue;
        self.valueLabels[b].text = [self dbText:g[b].floatValue];
    }
    [self.presetButton setTitle:[msEQName(self.slot) stringByAppendingString:@" ▾"] forState:UIControlStateNormal];
    self.presetButton.menu = [self presetMenu];
    for (UISlider *sl in self.sliders) sl.alpha = self.onSwitch.on ? 1.0 : 0.45;
}
- (NSString *)dbText:(float)v { return fabsf(v) < 0.05f ? @"0" : [NSString stringWithFormat:@"%+.*f", fmodf(fabsf(v), 1) > 0.01f ? 1 : 0, v]; }

- (UIMenu *)presetMenu {
    __weak typeof(self) weakSelf = self;
    NSString *current = msEQName(self.slot);
    NSMutableArray *builtIn = [NSMutableArray array];
    for (NSString *name in msEQPresetNames()) {
        UIAction *a = [UIAction actionWithTitle:name image:nil identifier:nil handler:^(UIAction *x) { [weakSelf choosePreset:name]; }];
        if ([name isEqualToString:current]) a.state = UIMenuElementStateOn;
        [builtIn addObject:a];
    }
    NSDictionary *user = [msPref(@"EQUserPresets") isKindOfClass:NSDictionary.class] ? msPref(@"EQUserPresets") : @{};
    NSArray *userNames = [user.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    NSMutableArray *mine = [NSMutableArray array], *deletes = [NSMutableArray array];
    for (NSString *name in userNames) {
        UIAction *a = [UIAction actionWithTitle:name image:nil identifier:nil handler:^(UIAction *x) { [weakSelf choosePreset:name]; }];
        if ([name isEqualToString:current]) a.state = UIMenuElementStateOn;
        [mine addObject:a];
        UIAction *d = [UIAction actionWithTitle:name image:nil identifier:nil handler:^(UIAction *x) { [weakSelf deletePreset:name]; }];
        d.attributes = UIMenuElementAttributesDestructive;
        [deletes addObject:d];
    }
    NSMutableArray *items = [NSMutableArray arrayWithObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:builtIn]];
    if (mine.count) [items addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:mine]];
    NSMutableArray *manage = [NSMutableArray array];
    [manage addObject:[UIAction actionWithTitle:@"Save Curve" image:[UIImage systemImageNamed:@"plus"] identifier:nil handler:^(UIAction *x) { [weakSelf saveCurve]; }]];
    if (deletes.count) [manage addObject:[UIMenu menuWithTitle:@"Delete Preset" image:[UIImage systemImageNamed:@"trash"] identifier:nil options:0 children:deletes]];
    [items addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:manage]];
    return [UIMenu menuWithTitle:@"" children:items];
}
- (void)choosePreset:(NSString *)name {
    msEQApplyPreset(self.slot, name);
    if (!msEQOn()) { msSetPref(@"EQOff", @NO); msWriteEQPlist(); } // choosing a preset turns the EQ on
    [self reload];
}
// saved as "Preset 1", "Preset 2"... (no typing in Control Center); its curve becomes the slot's preset
- (void)saveCurve {
    NSMutableDictionary *user = [[msPref(@"EQUserPresets") isKindOfClass:NSDictionary.class] ? msPref(@"EQUserPresets") : @{} mutableCopy];
    NSString *name;
    for (int n = 1; ; n++) { name = [NSString stringWithFormat:@"Preset %d", n]; if (!user[name]) break; }
    user[name] = msEQGains(self.slot);
    msSetPref(@"EQUserPresets", user);
    msEQApplyPreset(self.slot, name);
    [self reload];
}
- (void)deletePreset:(NSString *)name {
    NSMutableDictionary *user = [[msPref(@"EQUserPresets") isKindOfClass:NSDictionary.class] ? msPref(@"EQUserPresets") : @{} mutableCopy];
    [user removeObjectForKey:name];
    msSetPref(@"EQUserPresets", user);
    msEQLoadCurves();
    for (NSString *sl in MSEQClasses) if ([msEQNames[sl] isEqualToString:name]) [msEQNames removeObjectForKey:sl]; // curve stays, now "Custom"
    msEQSave();
    [self reload];
}
- (void)switchChanged:(UISwitch *)sw {
    msSetPref(@"EQOff", @(!sw.on));
    msWriteEQPlist();
    [self reload];
}
- (void)bandChanged:(UISlider *)sl {
    float v = roundf(sl.value * 2) / 2;
    if (fabsf(v) < 0.6f) v = 0; // a little stickiness at 0 dB
    self.valueLabels[sl.tag].text = [self dbText:v];
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - _lastCommit >= 0.05) { // about 20 updates a second while dragging
        _lastCommit = now;
        msEQSetBand(self.slot, sl.tag, v);
        [self.presetButton setTitle:[msEQName(self.slot) stringByAppendingString:@" ▾"] forState:UIControlStateNormal];
    }
}
- (void)bandDone:(UISlider *)sl {
    float v = roundf(sl.value * 2) / 2;
    if (fabsf(v) < 0.6f) v = 0;
    sl.value = v;
    msEQSetBand(self.slot, sl.tag, v);
    [self reload];
}
- (void)bandDoubleTapped:(UITapGestureRecognizer *)gr { // back to 0 dB
    UISlider *sl = (UISlider *)gr.view;
    sl.value = 0;
    msEQSetBand(self.slot, sl.tag, 0);
    [self reload];
}
- (void)closeTapped {
    if (self.onClose) self.onClose();
    [self removeFromSuperview];
}
@end

@interface MSMixerView : UIView <UIGestureRecognizerDelegate, UIScrollViewDelegate>
@property (nonatomic) BOOL paged; // Mixer Volumes at Medium: one app per page, swiped sideways like the player
@property (nonatomic, strong) UIPageControl *pageDots;
- (void)msSetPaged:(BOOL)paged;
@property (nonatomic, copy) NSArray *rowsData;
@property (nonatomic, copy) NSDictionary *vols;
@property (nonatomic) BOOL tracking;
@property (nonatomic) CGFloat builtWidth;
@property (nonatomic) BOOL openRefreshScheduled;
@property (nonatomic, strong) NSTimer *progressTimer;
@property (nonatomic, copy) NSString *seekingID; // row being scrubbed: its bar follows the finger, not the clock
@property (nonatomic, strong) UIScrollView *rowsView; // the rows scroll when they don't fit (landscape, many apps)
@property (nonatomic, strong) UIView *rowsContent;    // the rows, inside rowsView; replaced on each rebuild
- (void)msModuleDidExpand;
- (void)msModuleDidCollapse;
@end

@implementation MSMixerView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.backgroundColor = [UIColor colorWithWhite:0 alpha:0.72];
    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    blur.frame = self.bounds;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    blur.tag = 999999;
    blur.userInteractionEnabled = NO;
    [self addSubview:blur];
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.cornerRadius = 28;
    self.clipsToBounds = YES;
    self.hidden = YES;
    int t;
    __weak typeof(self) weakSelf = self;
    notify_register_dispatch("com.goldenappleguy.mixer.audio.sessions", &t, dispatch_get_main_queue(), ^(int x) {
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf refresh]; });
    });
    [self refresh];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (pRegisterForNowPlayingNotifications) {
            [[NSNotificationCenter defaultCenter] addObserverForName:nowPlayingInfoNotificationName object:nil queue:nil usingBlock:^(NSNotification *n) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (activeMixerView && !activeMixerView.hidden) {
                        npInfoAt = 0; // force past the throttle: the change already happened
                        [(MSMixerView *)activeMixerView refresh];
                    }
                });
            }];
        }
    });
    return self;
}

- (void)scheduleOpenRefreshTick {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!self.hidden && self.superview) { // the instance is reused across open/close, so the chain must not die
            npInfoAt = 0;
            [self refresh];
            [self scheduleOpenRefreshTick];
        } else {
            self.openRefreshScheduled = NO;
            mslog(@"MIXER refresh chain stop");
        }
    });
}

- (void)scheduleOpenRefresh {
    if (self.openRefreshScheduled) return;
    self.openRefreshScheduled = YES;
    mslog(@"MIXER refresh chain start");
    [self scheduleOpenRefreshTick];
}

- (void)msSetPaged:(BOOL)paged {
    if (paged == self.paged) return;
    self.paged = paged;
    [self rebuild];
}

- (void)scrollViewDidScroll:(UIScrollView *)sv {
    if (!self.paged || !self.pageDots || sv.bounds.size.width < 1) return;
    self.pageDots.currentPage = lround(sv.contentOffset.x / sv.bounds.size.width);
}

- (void)msModuleDidExpand {
    self.hidden = NO;
    activeMixerView = self;
    if (!shownMixerViews) shownMixerViews = [NSHashTable weakObjectsHashTable];
    [shownMixerViews addObject:self];
    npInfoAt = 0;
    refreshNPInfo();
    [self refresh];
    [self scheduleOpenRefresh];
    [self.progressTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.progressTimer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
        if (!weakSelf || weakSelf.hidden || !weakSelf.window) { [t invalidate]; return; }
        [weakSelf updateProgress];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.progressTimer forMode:NSRunLoopCommonModes];
}

- (void)msModuleDidCollapse {
    self.hidden = YES;
    [[self viewWithTag:999997] removeFromSuperview]; // the EQ panel closes with the module
    [self.progressTimer invalidate];
    self.progressTimer = nil;
    self.seekingID = nil;
    [shownMixerViews removeObject:self];
    if (activeMixerView == self) {
        // another mixer still showing (Mixer Volumes rows in Control Center after an expanded mixer closes)
        // takes the updates over
        activeMixerView = nil;
        for (MSMixerView *v in shownMixerViews) if (!v.hidden) { activeMixerView = v; break; }
        if (activeMixerView) [activeMixerView refresh];
    }
    if (mixerOverride) {
        applyOverride(mixerOverridePrev);
        mslog(@"MIXER override restored to %@", mixerOverridePrev ?: @"cleared");
        mixerOverride = nil;
        mixerOverridePrev = nil;
    }
}

- (BOOL)isRealApp:(NSString *)displayID {
    static NSMutableDictionary *cache;
    if (!cache) cache = [NSMutableDictionary dictionary];
    NSNumber *c = cache[displayID];
    if (c) return c.boolValue;
    BOOL real = NO;
    @try {
        // LSApplicationProxy hands out proxies for daemons too; SpringBoard's own app
        // controller only knows launchable apps (Music yes, bluetoothd no).
        Class ac = objc_getClass("SBApplicationController");
        id ctl = ac ? ((id (*)(id, SEL))objc_msgSend)(ac, @selector(sharedInstance)) : nil;
        if (ctl && [ctl respondsToSelector:@selector(applicationWithBundleIdentifier:)]) {
            id app = ((id (*)(id, SEL, id))objc_msgSend)(ctl, @selector(applicationWithBundleIdentifier:), displayID);
            real = app != nil;
        }
    } @catch (NSException *e) {
    }
    cache[displayID] = @(real);
    return real;
}

- (NSString *)labelFor:(NSString *)displayID {
    for (NSDictionary *item in appList) {
        if ([item[@"bundleID"] isEqualToString:displayID] && item[@"displayName"]) return item[@"displayName"];
    }
    if ([displayID isEqualToString:@"com.apple.WebKit.GPU"]) return @"Web";
    @try {
        Class ac = objc_getClass("SBApplicationController");
        id ctl = ac ? ((id (*)(id, SEL))objc_msgSend)(ac, @selector(sharedInstance)) : nil;
        id app = ctl ? ((id (*)(id, SEL, id))objc_msgSend)(ctl, @selector(applicationWithBundleIdentifier:), displayID) : nil;
        NSString *name = nil;
        if ([app respondsToSelector:@selector(displayName)]) name = ((id (*)(id, SEL))objc_msgSend)(app, @selector(displayName));
        if (name.length) return name;
    } @catch (NSException *e) {
    }
    NSArray *bits = [displayID componentsSeparatedByString:@"."];
    NSString *last = bits.lastObject ?: displayID;
    return last.length ? [last stringByReplacingCharactersInRange:NSMakeRange(0, 1) withString:[[last substringToIndex:1] uppercaseString]] : displayID;
}

- (UIImage *)iconFor:(NSString *)displayID {
    @try {
        static SEL sel;
        static BOOL checked, has;
        if (!checked) { sel = @selector(_applicationIconImageForBundleIdentifier:format:scale:); has = [UIImage respondsToSelector:sel]; checked = YES; }
        if (has) {
            UIImage *img = ((id (*)(id, SEL, id, int, double))objc_msgSend)(UIImage.class, sel, displayID, 10, 2.0);
            if (img) return img;
        }
    } @catch (NSException *e) {
    }
    return [UIImage systemImageNamed:@"app"];
}

- (void)refresh {
    refreshNPInfo();
    @try {
        NSArray *sessions = msLoadSessions();
        NSMutableDictionary *vols = [[NSDictionary dictionaryWithContentsOfFile:@(VOLFILEP)] mutableCopy] ?: [NSMutableDictionary dictionary];
        NSMutableArray *rows = [NSMutableArray array];
        NSMutableDictionary *byID = [NSMutableDictionary dictionary];
        NSMutableArray *order = [NSMutableArray array];
        for (NSDictionary *s in sessions) { // one app can hold several sessions (one playing, one idle): merge
            NSString *d = s[@"displayID"];
            if (!d) continue;
            NSString *rawD = [s[@"rawID"] isKindOfClass:NSString.class] ? s[@"rawID"] : d;
            if ([d hasPrefix:@"com.apple.WebKit.WebContent"]) {
                // iOS 14 has no WebKit GPU process: web audio plays in the page's WebContent process. Its
                // playing or media session joins the Web row; idle ambient sessions (every page has one) don't.
                if (![s[@"playing"] boolValue] && ![s[@"category"] isEqualToString:@"MediaPlayback"]) continue;
                d = @"com.apple.WebKit.GPU";
            }
            int spid = [s[@"pid"] intValue];
            if (spid > 0 && kill(spid, 0) != 0) continue; // zombie session: its process is gone
            NSMutableDictionary *m = byID[d];
            if (!m) { m = [NSMutableDictionary dictionary]; byID[d] = m; [order addObject:d]; }
            if ([s[@"playing"] boolValue]) m[@"playing"] = @1;
            if ([s[@"pid"] intValue] > 0 && (!m[@"pid"] || [s[@"playing"] boolValue])) m[@"pid"] = s[@"pid"];
            if ([d isEqualToString:@"com.apple.WebKit.GPU"]) {
                // the MediaRemote client enumeration knows which browser owns each WebKit GPU pid; trust it
                // over audiomxd's attribution (often missing on playing sessions) and over stale idle sessions
                NSString *shost = webkitParentByPID[@(spid)] ?: s[@"host"] ?: msWebHostByRBS(spid);
                if (shost.length && ([s[@"playing"] boolValue] || !m[@"host"])) m[@"host"] = shost;
            }
            // browser audio is set per browser (the key Always Show uses), falling back to the shared WebKit key
            NSString *vkey = m[@"host"];
            if ([vkey isEqualToString:@"com.apple.SafariViewService"]) vkey = nil;
            if (vkey.length) m[@"volKey"] = vkey;
            m[@"volume"] = (vkey.length ? vols[vkey] : nil) ?: vols[d] ?: vols[rawD] ?: s[@"volume"] ?: @1.0;
            // set above 100% but the audio part can't boost (no output limited): show what plays
            if ([s[@"capped"] boolValue] && [m[@"volume"] floatValue] > 1.0f) m[@"volume"] = @1.0;
            // the Web row stands for every browser merged into it, and MixerAudio may not know a
            // session's browser (then it reads the shared WebKit key): the slider writes all of these keys.
            if ([d isEqualToString:@"com.apple.WebKit.GPU"]) {
                NSMutableArray *keys = [m[@"volKeys"] mutableCopy] ?: [NSMutableArray arrayWithObject:d];
                NSString *sh = webkitParentByPID[@(spid)] ?: s[@"host"];
                if (sh.length && ![sh isEqualToString:@"com.apple.SafariViewService"] && ![keys containsObject:sh]) [keys addObject:sh];
                if (![keys containsObject:rawD]) [keys addObject:rawD]; // iOS 14's MixerAudio reads the WebContent key
                m[@"volKeys"] = keys;
            } else if (![rawD isEqualToString:d]) {
                // an app playing through Apple's MediaPlayer service: MixerAudio reads the app's key, or the
                // service's when it can't tell which app the session is for
                m[@"volKeys"] = @[d, rawD];
            }
        }
        for (NSString *d in order) {
            NSMutableDictionary *m = byID[d];
            BOOL native = NO;
            for (NSDictionary *item in appList) if ([item[@"bundleID"] isEqualToString:d]) { native = YES; break; }
            BOOL web = [d isEqualToString:@"com.apple.WebKit.GPU"];
            if ([d isEqualToString:@"com.apple.MediaRemoteUI"] || [d hasPrefix:@"com.apple.accessibility.HearingCore"] || [d hasPrefix:@"com.apple.WebKit.WebContent"]) continue;
            if (stoppedStreams[d]) {
                NSMutableDictionary *ss = [stoppedStreams[d] isKindOfClass:NSDictionary.class] ? stoppedStreams[d] : nil;
                if (!ss) { ss = [@{@"at": stoppedStreams[d]} mutableCopy]; stoppedStreams[d] = ss; }
                BOOL nowPlaying = [m[@"playing"] boolValue] || appState(d) == 1;
                if (!nowPlaying) ss[@"sawPaused"] = @1;
                BOOL grace = NSDate.date.timeIntervalSince1970 - [ss[@"at"] doubleValue] < 6;
                if (!grace && nowPlaying && ss[@"sawPaused"]) [stoppedStreams removeObjectForKey:d];
                else continue;
            }
            int rowpid = [m[@"pid"] intValue];
            if (rowpid > 0 && kill(rowpid, 0) != 0) continue; // dead process: the session is a zombie
            uint64_t rst = appState(d);
            // idle non-media apps are noise, but one that played lately keeps its row (Stopped Apps): apps that play video
            // in a feed (Hinge) pause it when Control Center opens, which took the row away before it could be set
            if (!native && !web) {
                BOOL recent = msAppStoppedRecently(d);
                if (![m[@"playing"] boolValue] && rst != 2 && !recent) continue;
            }
            if (web) {
                // WebKit keeps a page's audio session long after it stops (the tab moved on, the browser went to
                // the background), which left a row behind. A web row that isn't playing stays a minute after it
                // last played, or while web audio is Now Playing (a paused video can be resumed from it). One that
                // was never seen playing gets no row: apps with a web view (Amazon, a browser in the background)
                // open a web audio session that stays idle, and it showed up in the mixer.
                static NSMutableDictionary *webPlayedAt;
                if (!webPlayedAt) webPlayedAt = [NSMutableDictionary dictionary];
                NSString *wkey = m[@"host"] ?: d;
                NSTimeInterval wnow = NSDate.date.timeIntervalSince1970;
                if ([m[@"playing"] boolValue]) webPlayedAt[wkey] = @(wnow);
                else {
                    BOOL nowPlayingWeb = rowpid > 0 && rowpid == npOwnerPID;
                    if (!nowPlayingWeb && (!webPlayedAt[wkey] || wnow - [webPlayedAt[wkey] doubleValue] > 60)) continue;
                }
            }
            m[@"displayID"] = d;
            m[@"playing"] = m[@"playing"] ?: @0;
            m[@"native"] = @((native || [self isRealApp:d]) && !web);
            // a button only where a press can land. Native: the app reports a playing state (helper
            // published 1/2), or it's an Apple player MediaRemote tracks itself (Music). Discord reports
            // nothing and its button did nothing. Web: only while web audio owns Now Playing, where a bare
            // command reaches it exactly as Control Center's own module does.
            BOOL canPlay = NO;
            if (web) {
                // always, now that overriding Now Playing to com.apple.WebKit.GPU is proven (14:08:50):
                // a press switches Now Playing to web audio first when another app owns it
                canPlay = rowpid > 0;
            } else if ([m[@"native"] boolValue]) {
                canPlay = rst == 1 || rst == 2 || [d hasPrefix:@"com.apple."];
            }
            m[@"canPlay"] = @(canPlay);
            [rows addObject:m];
        }
        // "Always Show" apps (Settings > Volume Mixer) keep a row while running, even with no audio
        // session yet, so their volume can be set before they play. volumes.plist is keyed by bundle ID and
        // MixerAudio applies it when the app's session appears.
        id always = msPref(@"MixerAlwaysApps");
        if ([always isKindOfClass:NSArray.class]) {
            for (NSString *b in (NSArray *)always) {
                if (![b isKindOfClass:NSString.class] || !b.length) continue;
                BOOL present = NO;
                for (NSDictionary *r in rows) if ([r[@"displayID"] isEqualToString:b] || [r[@"host"] isEqualToString:b]) { present = YES; break; }
                if (present) continue;
                int pid = msRunningPID(b);
                if (!pid) continue;
                BOOL nat = [self isRealApp:b];
                uint64_t st = appState(b);
                NSMutableDictionary *m = [@{@"displayID": b, @"pid": @(pid), @"playing": @(st == 1 ? 1 : 0),
                                            @"volume": vols[b] ?: @1.0, @"native": @(nat), @"always": @1} mutableCopy];
                m[@"canPlay"] = @(nat && (st == 1 || st == 2 || [b hasPrefix:@"com.apple."]));
                [rows addObject:m];
            }
        }
        // An app that says it's playing (MediaRemote, or its own published state) but has no audio session yet
        // gets a row too, like Always Show: ATC's live feed opens its session only when a transmission
        // arrives, and the mixer showed nothing for it until then. Its volume applies once the session appears.
        for (NSDictionary *item in appList) {
            NSString *b = item[@"bundleID"];
            if (![b isKindOfClass:NSString.class] || !b.length || [b hasPrefix:@"__"] || msHidden(b)) continue;
            if ([b isEqualToString:@"com.apple.WebKit.GPU"] || [b isEqualToString:kPlayerService]) continue;
            BOOL present = NO;
            for (NSDictionary *r in rows) if ([r[@"displayID"] isEqualToString:b] || [r[@"host"] isEqualToString:b]) { present = YES; break; }
            if (present) continue;
            uint64_t st = appState(b);
            if (!(st == 1 || (st != 2 && [(id)NSClassFromString(@"MSMediaBridge") isPlaying:b]))) continue;
            int pid = [item[@"pid"] intValue] ?: msRunningPID(b);
            if (pid <= 0 || kill(pid, 0) != 0) continue;
            BOOL nat = [self isRealApp:b];
            NSMutableDictionary *m = [@{@"displayID": b, @"pid": @(pid), @"playing": @1,
                                        @"volume": vols[b] ?: @1.0, @"native": @(nat), @"nosession": @1} mutableCopy];
            m[@"canPlay"] = @(nat);
            [rows addObject:m];
        }
        // The app's own published playback state (Mixer app helper, MPNowPlayingPlaybackState:
        // 1 playing, 2 paused) is authoritative; audiomxd's session-active flag is only a fallback,
        // because a paused app often still holds an active session and vice versa.
        static NSMutableDictionary *nudged;
        if (!nudged) nudged = [NSMutableDictionary dictionary];
        NSTimeInterval nown = NSDate.date.timeIntervalSince1970;
        for (NSMutableDictionary *row in rows) {
            if (![row isKindOfClass:NSMutableDictionary.class]) continue;
            if (![row[@"native"] boolValue]) continue;
            NSString *rid = row[@"displayID"];
            // The helper only publishes when the app happens to update its now-playing info, so the
            // state can sit at 0 (unknown) indefinitely. Ask the app to republish; it answers in ms.
            if (nown - [nudged[rid] doubleValue] > 5) {
                nudged[rid] = @(nown);
                notify_post((const char *)[[@"com.goldenappleguy.mixer.republish." stringByAppendingString:rid] UTF8String]);
            }
        }
        for (NSMutableDictionary *row in rows) {
            if (![row isKindOfClass:NSMutableDictionary.class]) continue;
            if (![row[@"native"] boolValue]) continue;
            uint64_t st = appState(row[@"displayID"]);
            if (st == 1) row[@"playing"] = @1;
            else if (st == 2) row[@"playing"] = @0;
        }
        if (pendingVols.count) {
            NSTimeInterval nv = NSDate.date.timeIntervalSince1970;
            for (NSString *d in [pendingVols.allKeys copy]) {
                NSDictionary *p = pendingVols[d];
                float pv = [p[@"v"] floatValue];
                if (nv - [p[@"at"] doubleValue] > 3) { [pendingVols removeObjectForKey:d]; continue; }
                for (NSMutableDictionary *row in rows) {
                    if (![row isKindOfClass:NSMutableDictionary.class] || ![row[@"displayID"] isEqualToString:d]) continue;
                    float rv = [row[@"volume"] floatValue];
                    // The scan trails a drag by up to a scan cycle; trust the finger until it reports back.
                    if (fabsf(rv - pv) < 0.03f) [pendingVols removeObjectForKey:d];
                    else row[@"volume"] = @(pv);
                }
            }
        }
        if (!pendingPlay) pendingPlay = [NSMutableDictionary dictionary];
        NSTimeInterval now = NSDate.date.timeIntervalSince1970;
        for (NSString *d in [pendingPlay.allKeys copy]) {
            NSDictionary *p = pendingPlay[d];
            if (now - [p[@"at"] doubleValue] > 4) { [pendingPlay removeObjectForKey:d]; continue; }
            for (NSMutableDictionary *row in rows) {
                if ([row isKindOfClass:NSMutableDictionary.class] && [row[@"displayID"] isEqualToString:d] && row[@"playing"] != p[@"playing"]) {
                    // audiomxd scans lag a press by up to 2 s; trust the press until they converge
                    row[@"playing"] = p[@"playing"];
                }
            }
        }
        static NSString *lastStates;
        NSMutableString *st = [NSMutableString string];
        for (NSDictionary *row in rows) [st appendFormat:@"%@:%@ ", row[@"displayID"], row[@"playing"]];
        if (![st isEqualToString:lastStates]) {
            mslog(@"MIXER states %@", st);
            lastStates = [st copy];
        }
        for (NSMutableDictionary *row in rows) {
            NSString *metaID = row[@"displayID"];
            NSString *host = row[@"host"];
            if ([metaID isEqualToString:@"com.apple.WebKit.GPU"] && host.length && ![host isEqualToString:@"com.apple.SafariViewService"] && [self isRealApp:host]) metaID = host;
            NSDictionary *mt = metaFor(metaID);
            if (mt) row[@"trackLine"] = mt;
        }
        for (NSInteger hi = (NSInteger)rows.count - 1; hi >= 0; hi--)
            if (msHidden(rows[hi][@"displayID"]) || msHidden(rows[hi][@"host"])) [rows removeObjectAtIndex:hi];
        static NSString *lastWebHost;
        for (NSMutableDictionary *row in rows) {
            if ([row[@"displayID"] isEqualToString:@"com.apple.WebKit.GPU"] && ![row[@"host"] isEqualToString:lastWebHost]) {
                lastWebHost = [row[@"host"] copy];
                mslog(@"MIXER web host=%@", lastWebHost ?: @"");
            }
        }
        NSArray *oldIDs = [self.rowsData valueForKey:@"displayID"];
        NSArray *newIDs = [rows valueForKey:@"displayID"];
        NSArray *oldMeta = [self.rowsData valueForKey:@"trackLine"];
        NSArray *newMeta = [rows valueForKey:@"trackLine"];
        NSArray *oldCan = [self.rowsData valueForKey:@"canPlay"];
        NSArray *newCan = [rows valueForKey:@"canPlay"];
        if (oldMeta.count != newMeta.count || ![oldMeta isEqualToArray:newMeta] || ![oldCan isEqualToArray:newCan]) {
            self.rowsData = rows;
            self.vols = vols;
            [self rebuild];
            return;
        }
        self.vols = vols;
        if (![oldIDs isEqualToArray:newIDs]) {
            self.rowsData = rows;
            [self rebuild];
        } else {
            self.rowsData = rows;
            [self updateRowState];
        }
    } @catch (NSException *e) { mslog(@"mixer refresh exception %@ %@ %@", e.name, e.reason, [NSThread callStackSymbols][3]); }
}

- (UIButton *)confirmButtonFor:(UIView *)rv {
    for (UIView *c in rv.subviews) if ([c.accessibilityIdentifier hasPrefix:@"kill-"] && [c isKindOfClass:UIButton.class]) return (UIButton *)c;
    return nil;
}

- (UIView *)contentFor:(UIView *)rv {
    for (UIView *c in rv.subviews) if (c.tag >= 8801 && c.tag < 8900) return c;
    return nil;
}

- (void)rowPanned:(UIPanGestureRecognizer *)gr {
    UIView *rv = gr.view;
    UIView *content = [self contentFor:rv];
    if (!content) return;
    CGFloat x = content.frame.origin.x;
    if (gr.state == UIGestureRecognizerStateBegan) {
        gr.cancelsTouchesInView = YES;
    } else if (gr.state == UIGestureRecognizerStateChanged) {
        CGFloat nx = x + [gr translationInView:rv].x;
        [gr setTranslation:CGPointZero inView:rv];
        if (nx > 0) nx = nx * 0.25;            // rubber-band past the closed position
        if (nx < -122) nx = -122 + (nx + 122) * 0.25;
        CGRect f = content.frame; f.origin.x = nx; content.frame = f;
    } else if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
        CGFloat vx = [gr velocityInView:rv].x;
        BOOL open = (x < -40) || vx < -350;
        if (vx > 350) open = NO;
        [UIView animateWithDuration:0.24 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            CGRect f = content.frame; f.origin.x = open ? -122 : 0; content.frame = f;
        } completion:nil];
    }
}

- (void)stopStream:(UIButton *)btn {
    NSString *d = [btn.accessibilityIdentifier substringFromIndex:5];
    if (!d.length) return;
    mslog(@"stop stream %@ (confirmed)", d);
    if (!stoppedStreams) stoppedStreams = [NSMutableDictionary dictionary];
    stoppedStreams[d] = [@{@"at": @(NSDate.date.timeIntervalSince1970)} mutableCopy];
    NSUInteger ri = [self.rowsData indexOfObjectPassingTest:^BOOL(NSDictionary *r, NSUInteger i, BOOL *s) { return [r[@"displayID"] isEqualToString:d]; }];
    if (ri != NSNotFound && [self.rowsData[ri][@"playing"] boolValue]) {
        UIButton *proxy = [[UIButton alloc] init];
        proxy.tag = ri + 1;
        [self togglePlay:proxy];
    }
    // one file per request; MixerAudio renames each away before reading, so none can be lost
    NSString *kdir = @"/var/mobile/Library/Caches/com.apple.audiomxd/";
    // requests MixerAudio never took (mixer not running) are dropped after 30 s, so they can't pile up
    for (NSString *n in [NSFileManager.defaultManager contentsOfDirectoryAtPath:kdir error:nil]) {
        if (![n hasPrefix:@"kill-"] || ![n hasSuffix:@".plist"]) continue;
        NSString *full = [kdir stringByAppendingString:n];
        NSDate *mod = [NSFileManager.defaultManager attributesOfItemAtPath:full error:nil].fileModificationDate;
        if (mod && -mod.timeIntervalSinceNow > 30) unlink(full.UTF8String);
    }
    NSString *path = [kdir stringByAppendingFormat:@"kill-%@.plist", NSUUID.UUID.UUIDString];
    [@[d] writeToFile:path atomically:YES];
    notify_post(AVOLNOTE); // MixerAudio runs a cycle now instead of at its next timer
    UIView *ct = [self contentFor:btn.superview];
    if (ct) [UIView animateWithDuration:0.2 animations:^{ CGRect f = ct.frame; f.origin.x = 0; ct.frame = f; }];
    NSMutableArray *rows = [self.rowsData mutableCopy];
    NSUInteger si = [rows indexOfObjectPassingTest:^BOOL(NSDictionary *r, NSUInteger i, BOOL *s) { return [r[@"displayID"] isEqualToString:d]; }];
    if (si != NSNotFound) {
        [rows removeObjectAtIndex:si];
        self.rowsData = [rows copy];
        [self rebuild];
    }
}

- (void)killConfirm:(UIButton *)btn {
    NSString *d = [btn.accessibilityIdentifier substringFromIndex:5];
    if (!d.length) return;
    UIView *ct = [self contentFor:btn.superview];
    if (ct) { CGRect f = ct.frame; f.origin.x = 0; ct.frame = f; }
    int pid = 0;
    for (NSDictionary *row in self.rowsData) {
        if ([row[@"displayID"] isEqualToString:d]) pid = [row[@"pid"] intValue];
    }
    if (pid <= 0) {
        @try {
            Class ac = objc_getClass("SBApplicationController");
            id ctl = ac ? ((id (*)(id, SEL))objc_msgSend)(ac, @selector(sharedInstance)) : nil;
            id app = ctl ? ((id (*)(id, SEL, id))objc_msgSend)(ctl, @selector(applicationWithBundleIdentifier:), d) : nil;
            if (app && [app respondsToSelector:@selector(pid)]) pid = ((int (*)(id, SEL))objc_msgSend)(app, @selector(pid));
        } @catch (NSException *e) { mslog(@"kill pid lookup exception %@", e.name); }
    }
    if ([d isEqualToString:@"com.apple.WebKit.GPU"]) {
        // web audio plays in WebKit's GPU process, which serves every page: closing it isn't closing an app.
        // Close the browser app it plays for; without one known, stop the sound instead.
        NSString *host = nil;
        for (NSDictionary *row in self.rowsData) if ([row[@"displayID"] isEqualToString:d]) host = row[@"host"];
        int hostPID = (host.length && ![host isEqualToString:@"com.apple.SafariViewService"] && [self isRealApp:host]) ? msRunningPID(host) : 0;
        mslog(@"kill web audio: host %@ pid %d", host ?: @"unknown", hostPID);
        if (hostPID <= 0) {
            UIButton *stop = [UIButton new];
            stop.accessibilityIdentifier = [@"stop-" stringByAppendingString:d];
            [self stopStream:stop];
            return;
        }
        pid = hostPID;
    }
    if (pid <= 0) { mslog(@"kill %@: no pid", d); return; }
    extern int proc_pidpath(int, void *, uint32_t);
    char pbuf[4096] = {0};
    proc_pidpath(pid, pbuf, sizeof pbuf);
    NSString *p = pbuf[0] ? [NSString stringWithUTF8String:pbuf] : @"";
    mslog(@"kill %@ pid %d path %@ (confirmed)", d, pid, p);
    if (![p containsString:@".app/"]) { mslog(@"kill %@ aborted: path mismatch", d); return; }
    kill(pid, SIGKILL);
    // remove the row locally right away: the scan data trails the kill and the app can't re-publish
    NSMutableArray *rows = [self.rowsData mutableCopy];
    NSUInteger ri = [rows indexOfObjectPassingTest:^BOOL(NSDictionary *r, NSUInteger i, BOOL *s) { return [r[@"displayID"] isEqualToString:d]; }];
    if (ri != NSNotFound) {
        [rows removeObjectAtIndex:ri];
        self.rowsData = [rows copy];
        [self rebuild];
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gr shouldReceiveTouch:(UITouch *)touch {
    if (![gr isKindOfClass:UIPanGestureRecognizer.class]) return YES;
    for (UIView *v = touch.view; v && v != gr.view; v = v.superview) {
        if ([v isKindOfClass:UISlider.class]) return NO;
    }
    return YES;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gr {
    if (![gr isKindOfClass:UIPanGestureRecognizer.class]) return YES;
    CGPoint v = [(UIPanGestureRecognizer *)gr velocityInView:gr.view];
    return fabs(v.x) > fabs(v.y) * 1.5; // horizontal intent only; leave vertical scrolling alone
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat pr = 0;
    UIView *v = self.superview;
    for (int i = 0; i < 4 && v; i++, v = v.superview) {
        if (v.layer.cornerRadius > 1) { pr = v.layer.cornerRadius; break; }
    }
    BOOL radiusChanged = NO;
    if (pr > 1 && fabs(pr - self.layer.cornerRadius) > 0.5) { self.layer.cornerRadius = pr; radiusChanged = YES; }
    else if (pr > 1) self.layer.cornerRadius = pr;
    if (radiusChanged || fabs(self.bounds.size.width - self.builtWidth) > 8) [self rebuild];
}


// The top row (iOS 17+, not on the sideways pages of the Medium size): Master Boost while Volume Boost is on, and
// the EQ button while the equalizer is enabled in Settings. With only the equalizer it is a short Equalizer row.
- (CGFloat)addMasterRowAtY:(CGFloat)y width:(CGFloat)w {
    BOOL boost = msMasterSupported() && msVolumeTop() > 1.0, eq = msEQEnabled();
    if (!boost) {
        CGFloat h = 44;
        UIView *rv = [[UIView alloc] initWithFrame:CGRectMake(10, y, w - 20, h)];
        rv.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
        rv.layer.cornerCurve = kCACornerCurveContinuous;
        rv.layer.cornerRadius = MAX(12.0, self.layer.cornerRadius - 4.0);
        rv.clipsToBounds = YES;
        rv.accessibilityIdentifier = @"eq-row";
        UIImageSymbolConfiguration *icfg = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold];
        UIImageView *icon = [[UIImageView alloc] initWithFrame:CGRectMake(14, 8, 28, 28)];
        icon.image = [[UIImage systemImageNamed:@"slider.vertical.3" withConfiguration:icfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        icon.tintColor = UIColor.whiteColor;
        icon.contentMode = UIViewContentModeCenter;
        [rv addSubview:icon];
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(58, 0, rv.bounds.size.width - 58 - 70, h)];
        label.text = msEQOn() ? [NSString stringWithFormat:@"Equalizer: %@", msEQName(msEQSlot(msEQRouteClass()))] : @"Equalizer: Off";
        label.textColor = UIColor.whiteColor;
        label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        label.adjustsFontSizeToFitWidth = YES;
        [rv addSubview:label];
        [rv addSubview:[self eqButtonAtX:rv.bounds.size.width - 12 - 44 y:(h - 26) / 2]];
        [rv addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(openEQ)]];
        [self.rowsContent addSubview:rv];
        return y + h + 6;
    }
    CGFloat h = 60;
    UIView *rv = [[UIView alloc] initWithFrame:CGRectMake(10, y, w - 20, h)];
    CGFloat volW = rv.bounds.size.width - 58 - 12 - 46; // like an app row's volume slider, percentage to its right
    rv.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
    rv.layer.cornerCurve = kCACornerCurveContinuous;
    rv.layer.cornerRadius = MAX(12.0, self.layer.cornerRadius - 4.0);
    rv.clipsToBounds = YES;
    rv.accessibilityIdentifier = @"master-row";
    UIImageSymbolConfiguration *icfg = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold];
    UIImageView *icon = [[UIImageView alloc] initWithFrame:CGRectMake(14, 11, 28, 28)];
    icon.image = [[UIImage systemImageNamed:@"speaker.wave.3.fill" withConfiguration:icfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    icon.tintColor = UIColor.whiteColor;
    icon.contentMode = UIViewContentModeCenter;
    [rv addSubview:icon];
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(58, 7, rv.bounds.size.width - 58 - 60, 18)];
    label.text = @"Master Boost";
    label.textColor = UIColor.whiteColor;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [rv addSubview:label];
    UILabel *pct = [[UILabel alloc] initWithFrame:CGRectMake(58 + volW + 6, 24 + 8, 40, 16)];
    pct.text = [NSString stringWithFormat:@"%d%%", (int)lroundf(msReadMasterBoost() * 100)];
    pct.textColor = [UIColor colorWithWhite:1 alpha:0.7];
    pct.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    pct.textAlignment = NSTextAlignmentRight;
    pct.tag = 5990;
    [rv addSubview:pct];
    UISlider *sl = [[UISlider alloc] initWithFrame:CGRectMake(58, 24, volW, 32)];
    [sl setMinimumTrackImage:msPillImage(13, 0.9, YES) forState:UIControlStateNormal];
    [sl setMaximumTrackImage:msPillImage(13, 0.25, YES) forState:UIControlStateNormal];
    [sl setThumbImage:msPillImage(20, 1.0, YES) forState:UIControlStateNormal];
    sl.minimumValue = 1;
    sl.maximumValue = msVolumeTop();
    sl.value = msReadMasterBoost();
    sl.tag = 5991;
    sl.accessibilityIdentifier = @"vol-master";
    [sl addTarget:self action:@selector(masterChanged:) forControlEvents:UIControlEventValueChanged];
    [sl addTarget:self action:@selector(masterTouchDown:) forControlEvents:UIControlEventTouchDown];
    [sl addTarget:self action:@selector(masterTouchUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [rv addSubview:sl];
    if (eq) [rv addSubview:[self eqButtonAtX:rv.bounds.size.width - 12 - 44 y:5]];
    [self.rowsContent addSubview:rv];
    return y + h + 6;
}
// the EQ button: filled while the equalizer is on
- (UIButton *)eqButtonAtX:(CGFloat)x y:(CGFloat)y {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = CGRectMake(x, y, 44, 26);
    BOOL on = msEQOn();
    [b setTitle:@"EQ" forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    [b setTitleColor:on ? UIColor.blackColor : UIColor.whiteColor forState:UIControlStateNormal];
    b.backgroundColor = on ? UIColor.whiteColor : [UIColor colorWithWhite:1 alpha:0.18];
    b.layer.cornerRadius = 13;
    b.layer.cornerCurve = kCACornerCurveContinuous;
    b.accessibilityLabel = @"Equalizer";
    b.accessibilityIdentifier = @"eq-button";
    [b addTarget:self action:@selector(openEQ) forControlEvents:UIControlEventTouchUpInside];
    return b;
}
- (void)openEQ {
    if ([self viewWithTag:999997]) return;
    MSEQPanel *p = [[MSEQPanel alloc] initWithFrame:self.bounds];
    p.layer.cornerRadius = self.layer.cornerRadius;
    p.layer.cornerCurve = kCACornerCurveContinuous;
    p.clipsToBounds = YES;
    __weak typeof(self) weakSelf = self;
    p.onClose = ^{ [weakSelf rebuild]; }; // the top row shows the new state
    p.alpha = 0;
    [self addSubview:p];
    [UIView animateWithDuration:0.2 animations:^{ p.alpha = 1; }];
}
- (void)masterTouchDown:(UISlider *)sl { msSnapZone = NO; }
- (void)masterChanged:(UISlider *)sl {
    msSnapToUnity(sl);
    UILabel *pct = (UILabel *)[sl.superview viewWithTag:5990];
    pct.text = [NSString stringWithFormat:@"%d%%", (int)lroundf(sl.value * 100)];
    static NSTimeInterval lastCommit;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - lastCommit >= 0.1) {
        lastCommit = now;
        msWriteMasterBoost(sl.value);
    }
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(commitMaster:) object:sl];
    [self performSelector:@selector(commitMaster:) withObject:sl afterDelay:0.12];
}
- (void)commitMaster:(UISlider *)sl { msWriteMasterBoost(sl.value); }
- (void)masterTouchUp:(UISlider *)sl {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(commitMaster:) object:sl];
    msWriteMasterBoost(sl.value);
}

- (void)rebuild {
    // paged: stay on the app shown before the rebuild
    NSString *pageID = nil;
    if (self.paged && self.rowsView.bounds.size.width > 1) {
        NSInteger pi = lround(self.rowsView.contentOffset.x / self.rowsView.bounds.size.width);
        for (UIView *rv in self.rowsContent.subviews) if (rv.tag == 8700 + pi) { pageID = rv.accessibilityIdentifier; break; }
    }
    self.builtWidth = self.bounds.size.width;
    if (!self.rowsView) {
        UIScrollView *sv = [[UIScrollView alloc] initWithFrame:self.bounds];
        sv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        sv.backgroundColor = UIColor.clearColor;
        sv.alwaysBounceVertical = NO;
        sv.showsHorizontalScrollIndicator = NO;
        sv.delaysContentTouches = NO; // sliders and buttons answer at once; a drag elsewhere scrolls
        sv.tag = 999998;
        sv.delegate = self;
        self.rowsView = sv;
    }
    self.rowsView.pagingEnabled = self.paged;
    self.rowsView.alwaysBounceHorizontal = self.paged;
    self.rowsView.showsVerticalScrollIndicator = !self.paged;
    self.pageDots = nil;
    for (UIView *v in [self.subviews copy]) if (v.tag != 999999 && v.tag != 999997 && v != self.rowsView) [v removeFromSuperview];
    [self.rowsContent removeFromSuperview];
    self.rowsContent = [[UIView alloc] initWithFrame:self.bounds];
    [self.rowsView addSubview:self.rowsContent];
    if (self.rowsView.superview != self) [self addSubview:self.rowsView];
    self.rowsView.frame = self.bounds;
    for (UIView *v in self.subviews) if (v.tag == 999999) [self sendSubviewToBack:v];
    for (UIView *v in self.subviews) if (v.tag == 999997) [self bringSubviewToFront:v]; // the EQ panel stays on top
    CGFloat w = self.bounds.size.width;
    if (w < 100) return;
    CGFloat y = 10;
    if (msAudioMissing) { // the audio daemon runs without Mixer: volumes and mixing don't apply. A tap restarts it.
        UIButton *note = [UIButton buttonWithType:UIButtonTypeSystem];
        note.frame = CGRectMake(12, y, w - 24, 22);
        [note setTitle:@"Mixer audio is not running. Tap to restart." forState:UIControlStateNormal];
        [note setTitleColor:[UIColor colorWithWhite:1 alpha:0.8] forState:UIControlStateNormal];
        note.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        note.titleLabel.adjustsFontSizeToFitWidth = YES;
        [note addAction:[UIAction actionWithHandler:^(UIAction *a) { msUserRestartAudio(); }] forControlEvents:UIControlEventTouchUpInside];
        [self.rowsContent addSubview:note];
        y += 28;
    }
    if (!self.paged && ((msMasterSupported() && msVolumeTop() > 1.0) || msEQEnabled())) y = [self addMasterRowAtY:y width:w];
    if (!self.rowsData.count) {
        UILabel *empty = [[UILabel alloc] initWithFrame:CGRectMake(0, y + 20, w, 40)];
        empty.text = @"No active audio sessions";
        empty.textColor = UIColor.whiteColor;
        empty.textAlignment = NSTextAlignmentCenter;
        empty.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        empty.adjustsFontSizeToFitWidth = YES;
        [self.rowsContent addSubview:empty];
        self.rowsView.contentSize = self.bounds.size;
        return;
    }
    NSUInteger rowIndex = 0;
    CGFloat topY = y; // paged: every page starts here (below the audio note, if shown)
    for (NSDictionary *row in self.rowsData) {
        rowIndex++;
        NSString *d = row[@"displayID"];
        BOOL webRow = [d isEqualToString:@"com.apple.WebKit.GPU"];
        NSString *host = row[@"host"];
        BOOL useHost = webRow && host.length && ![host isEqualToString:@"com.apple.SafariViewService"] && [self isRealApp:host];
        NSString *presentationID = useHost ? host : d;
        // a progress bar under the volume slider when MediaRemote knows this app's position
        NSString *progID = webRow ? nil : d;
        BOOL hasProg = progID && pSetElapsedTime && msProgressFor(progID, [row[@"playing"] boolValue]) != nil;
        CGFloat rowH = hasProg ? 110 : 76; // room for the output button above the play button
        // paged: each row is a page, centered above the page dots
        CGFloat pageH = self.bounds.size.height - (self.rowsData.count > 1 ? 14 : 0);
        CGRect rowFrame = self.paged ? CGRectMake((rowIndex - 1) * w + 10, MAX(topY, (pageH - rowH) / 2), w - 20, rowH)
                                     : CGRectMake(10, y, w - 20, rowH);
        UIView *rv = [[UIView alloc] initWithFrame:rowFrame];
        rv.tag = 8700 + (NSInteger)(rowIndex - 1);
        rv.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
        rv.layer.cornerCurve = kCACornerCurveContinuous;
        rv.layer.cornerRadius = MAX(12.0, self.layer.cornerRadius - 4.0);
        rv.clipsToBounds = YES;

        rv.accessibilityIdentifier = d;

        // stream-stop button: pauses/tears down the audio without killing the app
        UIButton *sc = [UIButton buttonWithType:UIButtonTypeCustom];
        sc.frame = CGRectMake(rv.bounds.size.width - 118, (rowH - 52) / 2, 52, 52);
        sc.backgroundColor = [UIColor colorWithWhite:0.35 alpha:1.0];
        sc.layer.cornerRadius = 14;
        sc.layer.cornerCurve = kCACornerCurveContinuous;
        sc.clipsToBounds = YES;
        UIImageSymbolConfiguration *scfg = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightSemibold];
        [sc setImage:[UIImage systemImageNamed:@"stop.fill" withConfiguration:scfg] forState:UIControlStateNormal];
        sc.tintColor = UIColor.whiteColor;
        sc.accessibilityIdentifier = [@"stop-" stringByAppendingString:d];
        [sc addTarget:self action:@selector(stopStream:) forControlEvents:UIControlEventTouchUpInside];
        [rv addSubview:sc];

        // trash confirm button underneath, flush against the right edge, revealed as content slides left
        UIButton *kc = [UIButton buttonWithType:UIButtonTypeCustom];
        kc.frame = CGRectMake(rv.bounds.size.width - 60, (rowH - 52) / 2, 52, 52);
        kc.backgroundColor = [UIColor colorWithRed:0.9 green:0.25 blue:0.22 alpha:1.0];
        kc.layer.cornerRadius = 14;
        kc.layer.cornerCurve = kCACornerCurveContinuous;
        kc.clipsToBounds = YES;
        UIImageSymbolConfiguration *kcfg = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightSemibold];
        [kc setImage:[UIImage systemImageNamed:@"trash.fill" withConfiguration:kcfg] forState:UIControlStateNormal];
        kc.tintColor = UIColor.whiteColor;
        kc.tag = 7700 + rowIndex;
        kc.accessibilityIdentifier = [@"kill-" stringByAppendingString:d];
        [kc addTarget:self action:@selector(killConfirm:) forControlEvents:UIControlEventTouchUpInside];
        [rv addSubview:kc];

        // all normal row content lives in this container, which pans left to reveal the button
        UIView *content = [[UIView alloc] initWithFrame:rv.bounds];
        content.tag = 8800 + rowIndex;
        content.backgroundColor = [UIColor colorWithWhite:0.19 alpha:1.0];
        content.layer.cornerCurve = kCACornerCurveContinuous;
        content.layer.cornerRadius = rv.layer.cornerRadius;
        content.clipsToBounds = YES;
        [rv addSubview:content];
        rv.backgroundColor = UIColor.clearColor;

        // swipe left for Stop and Close; paged, a sideways swipe turns the page instead (the full mixer has them)
        if (!self.paged) {
            UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(rowPanned:)];
            pan.delegate = self;
            [rv addGestureRecognizer:pan];
        }

        UIImageView *icon = [[UIImageView alloc] initWithFrame:CGRectMake(12, (rowH - 36) / 2, 36, 36)];
        if (useHost) icon.image = [self iconFor:host];
        else if (webRow) {
            icon.image = [[UIImage systemImageNamed:@"globe"] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
            icon.tintColor = UIColor.whiteColor;
        } else icon.image = [self iconFor:d];
        icon.layer.cornerRadius = 8;
        icon.layer.cornerCurve = kCACornerCurveContinuous;
        icon.clipsToBounds = YES;
        // tap the icon to open the app (a web row opens its browser)
        NSString *openID = useHost ? host : (webRow ? nil : d);
        if (openID && [self isRealApp:openID]) {
            icon.userInteractionEnabled = YES;
            icon.accessibilityIdentifier = [@"open-" stringByAppendingString:openID];
            [icon addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(iconTapped:)]];
        }
        [content addSubview:icon];


        BOOL canPlayEarly = [row[@"canPlay"] boolValue];
        CGFloat rightReserve = 52; // the output button column is always there
        (void)canPlayEarly;
        UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(58, 7, rv.bounds.size.width - 58 - rightReserve - 84, 20)];
        label.text = [self labelFor:presentationID];
        label.textColor = UIColor.whiteColor;
        label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        [content addSubview:label];

        CGSize fit = [label sizeThatFits:CGSizeMake(label.frame.size.width, 20)];
        MSEqView *wave = [[MSEqView alloc] initWithFrame:CGRectMake(58 + fit.width + 8, 10, 12, 14)];
        wave.tag = 6000 + rowIndex;
        [content addSubview:wave];


        NSDictionary *meta = metaFor(presentationID);

        if (meta) {
            NSMutableString *sub = [NSMutableString string];
            if ([meta[@"title"] length]) [sub appendString:meta[@"title"]];
            if ([meta[@"artist"] length]) {
                if (sub.length) [sub appendString:@" \u2014 "];
                [sub appendString:meta[@"artist"]];
            }
            if (sub.length) {
                CGFloat tw = rv.bounds.size.width - 58 - rightReserve - 10;
                UIView *clip = [[UIView alloc] initWithFrame:CGRectMake(58, 24, tw, 14)];
                clip.clipsToBounds = YES;
                clip.userInteractionEnabled = NO;
                [content addSubview:clip];
                UILabel *track = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, tw, 14)];
                track.text = sub;
                track.textColor = [UIColor colorWithWhite:1 alpha:0.6];
                track.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
                CGSize need = [track sizeThatFits:CGSizeMake(CGFLOAT_MAX, 14)];
                if (need.width > tw) {
                    CGRect wf = track.frame; wf.size.width = need.width; track.frame = wf;
                    CGFloat over = need.width - tw + 12;
                    CABasicAnimation *mq = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
                    mq.fromValue = @(0);
                    mq.toValue = @(-over);
                    mq.duration = over / 18.0 + 1.6;
                    mq.autoreverses = YES;
                    mq.repeatCount = HUGE_VALF;
                    mq.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
                    [track.layer addAnimation:mq forKey:@"marquee"];
                }
                [clip addSubview:track];
            }
        }

        BOOL canPlay = [row[@"canPlay"] boolValue];
        CGFloat sliderRight = canPlay ? 52 : 16;
        // rows with a progress bar have room beside the volume slider (under the play button): the
        // percentage goes there and the slider runs to it; the progress bar keeps the old width
        CGFloat baseW = rv.bounds.size.width - 58 - sliderRight - 4;
        CGFloat volW = hasProg ? rv.bounds.size.width - 58 - 12 - 46 : baseW;
        UILabel *pct = [[UILabel alloc] initWithFrame:hasProg ? CGRectMake(58 + volW + 6, 82, 40, 16)
                                                              : CGRectMake(rv.bounds.size.width - rightReserve - 44, 7, 40, 20)];
        pct.text = [NSString stringWithFormat:@"%d%%", (int)lroundf([row[@"volume"] floatValue] * 100)];
        pct.textColor = [UIColor colorWithWhite:1 alpha:0.7];
        pct.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        pct.textAlignment = NSTextAlignmentRight;
        pct.tag = 5000 + rowIndex;
        [content addSubview:pct];
        UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(58, hasProg ? 74 : 34, volW, 32)];
        [slider setMinimumTrackImage:msPillImage(13, 0.9, YES) forState:UIControlStateNormal];
        [slider setMaximumTrackImage:msPillImage(13, 0.25, YES) forState:UIControlStateNormal];
        [slider setThumbImage:msPillImage(20, 1.0, YES) forState:UIControlStateNormal];
        slider.minimumValue = 0;
        slider.maximumValue = msVolumeTop();
        slider.value = [row[@"volume"] floatValue];
        slider.tag = rowIndex;
        [slider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
        [slider addTarget:self action:@selector(sliderTouchDown:) forControlEvents:UIControlEventTouchDown];
        [slider addTarget:self action:@selector(sliderTouchUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [content addSubview:slider];
        if (msVolumeTop() > 1.0) msAddUnityNotch(slider);

        if (canPlay) {
            UIButton *btn = [[UIButton alloc] initWithFrame:CGRectMake(rv.bounds.size.width - 48, hasProg ? (rowH - 36) / 2 : 36, 36, 36)];
            btn.tag = slider.tag;
            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightSemibold];
            BOOL rowStop = [row[@"playing"] boolValue] && msPauseCommandFor(row[@"displayID"]) == 3; // live streams stop
            UIImage *img = [UIImage systemImageNamed:rowStop ? @"stop.fill" : [row[@"playing"] boolValue] ? @"pause.fill" : @"play.fill" withConfiguration:cfg];
            [btn setImage:img forState:UIControlStateNormal];
            btn.tintColor = UIColor.whiteColor;
            [btn addTarget:self action:@selector(togglePlay:) forControlEvents:UIControlEventTouchUpInside];
            btn.accessibilityLabel = rowStop ? @"Stop" : [row[@"playing"] boolValue] ? @"Pause" : @"Play";
            btn.accessibilityIdentifier = [@"mixer-" stringByAppendingString:d];
            [content addSubview:btn];
        }
        slider.accessibilityIdentifier = [@"vol-" stringByAppendingString:d];
        if (hasProg) {
            // progress above the volume slider, the full width of it, times underneath (elapsed left,
            // length or time left right). A slider (Control Center lets sliders track; it swallowed a long press):
            // tapping the track does nothing, only dragging the knob seeks, and only on release.
            CGFloat sx = slider.frame.origin.x, sw = baseW;
            UISlider *ps = [[UISlider alloc] initWithFrame:CGRectMake(sx, 38, sw, 20)];
            UIFont *tf = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
            UILabel *el = [[UILabel alloc] initWithFrame:CGRectMake(sx + 2, 57, 70, 15)];
            el.font = tf;
            el.textColor = [UIColor colorWithWhite:1 alpha:0.75];
            el.accessibilityIdentifier = [@"progel-" stringByAppendingString:progID];
            [content addSubview:el];
            UILabel *rl = [[UILabel alloc] initWithFrame:CGRectMake(sx + sw - 72, 57, 70, 15)];
            rl.font = tf;
            rl.textColor = [UIColor colorWithWhite:1 alpha:0.75];
            rl.textAlignment = NSTextAlignmentRight;
            rl.accessibilityIdentifier = [@"progrem-" stringByAppendingString:progID];
            [content addSubview:rl];
            [ps setMinimumTrackImage:msPillImage(5, 0.85, YES) forState:UIControlStateNormal];
            [ps setMaximumTrackImage:msPillImage(5, 0.22, YES) forState:UIControlStateNormal];
            [ps setThumbImage:msPillImage(12, 1.0, YES) forState:UIControlStateNormal];
            [ps setThumbImage:msPillImage(18, 1.0, YES) forState:UIControlStateHighlighted];
            ps.minimumValue = 0;
            ps.maximumValue = 1;
            ps.accessibilityIdentifier = [@"prog-" stringByAppendingString:progID];
            [ps addTarget:self action:@selector(progTouchDown:) forControlEvents:UIControlEventTouchDown];
            [ps addTarget:self action:@selector(progChanged:) forControlEvents:UIControlEventValueChanged];
            [ps addTarget:self action:@selector(progCommit:) forControlEvents:UIControlEventTouchUpInside];
            [ps addTarget:self action:@selector(progCancel:) forControlEvents:UIControlEventTouchUpOutside | UIControlEventTouchCancel];
            // an app that takes no position changes (Overcast: the command is on, nothing handles it) gets a bar
            // without a knob, like Apple's player: a drag there only snapped back
            id canSeek = progID ? metaFor(progID)[@"canSeek"] : nil;
            NSDictionary *pmeta = progID ? metaFor(progID) : nil;
            if ([canSeek isKindOfClass:NSNumber.class] && ![canSeek boolValue] && !pmeta[@"skipForward"] && !pmeta[@"skipBack"]) {
                ps.userInteractionEnabled = NO;
                [ps setThumbImage:[UIImage new] forState:UIControlStateNormal];
                [ps setThumbImage:[UIImage new] forState:UIControlStateHighlighted];
            }
            [content addSubview:ps];
        }
        // output button in each row's top right, over the play button column (iOS routes the whole phone)
        MSOutputButton *route = [MSOutputButton buttonWithSize:32 plain:YES]; // same look as Mixer Player's
        route.frame = CGRectMake(rv.bounds.size.width - 46, 4, 32, 32);
        route.accessibilityIdentifier = [@"route-" stringByAppendingString:d];
        route.app = [row[@"volKey"] isKindOfClass:NSString.class] ? row[@"volKey"] : d; // a browser's row: the browser
        [content addSubview:route];
        [self.rowsContent addSubview:rv];
        [wave setRunning:[row[@"playing"] boolValue]];
        y += rowH + 8;
    }
    if (self.paged) {
        NSUInteger n = self.rowsData.count;
        CGFloat h = self.bounds.size.height;
        self.rowsContent.frame = CGRectMake(0, 0, w * n, h);
        self.rowsView.contentSize = self.rowsContent.frame.size;
        NSInteger page = 0;
        for (NSUInteger i = 0; i < n; i++) if (pageID && [self.rowsData[i][@"displayID"] isEqualToString:pageID]) page = i;
        self.rowsView.contentOffset = CGPointMake(page * w, 0);
        if (n > 1) {
            UIPageControl *dots = [[UIPageControl alloc] initWithFrame:CGRectMake(0, h - 18, w, 14)];
            dots.numberOfPages = n;
            dots.currentPage = page;
            dots.userInteractionEnabled = NO;
            dots.transform = CGAffineTransformMakeScale(0.7, 0.7);
            dots.pageIndicatorTintColor = [UIColor colorWithWhite:1 alpha:0.3];
            dots.currentPageIndicatorTintColor = UIColor.whiteColor;
            [self addSubview:dots];
            self.pageDots = dots;
        }
    } else {
        self.rowsContent.frame = CGRectMake(0, 0, w, y + 2);
        self.rowsView.contentSize = self.rowsContent.frame.size;
    }
    [self updateProgress];
}

static NSString *msTimeText(double t) {
    long s = lround(MAX(0, t));
    return s >= 3600 ? [NSString stringWithFormat:@"%ld:%02ld:%02ld", s / 3600, (s / 60) % 60, s % 60]
                     : [NSString stringWithFormat:@"%ld:%02ld", s / 60, s % 60];
}

- (BOOL)rowPlaying:(NSString *)d {
    for (NSDictionary *row in self.rowsData) if ([row[@"displayID"] isEqualToString:d]) return [row[@"playing"] boolValue];
    return NO;
}

- (void)updateProgress {
    NSMutableArray *stack = [self.subviews mutableCopy];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        [stack addObjectsFromArray:v.subviews];
        if (![v isKindOfClass:UISlider.class] || ![v.accessibilityIdentifier hasPrefix:@"prog-"]) continue;
        NSString *d = [v.accessibilityIdentifier substringFromIndex:5];
        if ([d isEqualToString:self.seekingID]) continue;
        NSDictionary *pr = msProgressFor(d, [self rowPlaying:d]);
        double dur = [pr[@"duration"] doubleValue], el = [pr[@"elapsed"] doubleValue];
        ((UISlider *)v).value = dur > 0 ? MAX(0, MIN(1, el / dur)) : 0;
        [self setTimesFor:d in:v.superview elapsed:el duration:dur];
    }
}

- (UIView *)findIn:(UIView *)root ident:(NSString *)ident {
    if ([root.accessibilityIdentifier isEqualToString:ident]) return root;
    for (UIView *c in root.subviews) { UIView *f = [self findIn:c ident:ident]; if (f) return f; }
    return nil;
}

- (void)setTimesFor:(NSString *)d in:(UIView *)content elapsed:(double)el duration:(double)dur {
    UILabel *l = (UILabel *)[self findIn:content ident:[@"progel-" stringByAppendingString:d]];
    UILabel *r = (UILabel *)[self findIn:content ident:[@"progrem-" stringByAppendingString:d]];
    l.text = msTimeText(el);
    // the song's length, or (setting MixerTimeRemaining) the time left
    BOOL remaining = [msPref(@"MixerTimeRemaining") respondsToSelector:@selector(boolValue)] && [msPref(@"MixerTimeRemaining") boolValue];
    r.text = remaining ? [@"-" stringByAppendingString:msTimeText(MAX(0, dur - el))] : msTimeText(dur);
}

- (double)durationFor:(NSString *)d {
    return [msProgressFor(d, [self rowPlaying:d])[@"duration"] doubleValue];
}

- (void)progTouchDown:(UISlider *)ps {
    self.seekingID = [ps.accessibilityIdentifier substringFromIndex:5];
}
- (void)progChanged:(UISlider *)ps {
    NSString *d = [ps.accessibilityIdentifier substringFromIndex:5];
    self.seekingID = d;
    double dur = [self durationFor:d];
    [self setTimesFor:d in:ps.superview elapsed:ps.value * dur duration:dur];
}
- (void)progCommit:(UISlider *)ps {
    NSString *d = [ps.accessibilityIdentifier substringFromIndex:5];
    double dur = [self durationFor:d];
    if ([self.seekingID isEqualToString:d] && dur > 0) [self seekApp:d to:ps.value * dur];
    self.seekingID = nil;
    [self updateProgress];
}
- (void)progCancel:(UISlider *)ps {
    self.seekingID = nil;
    [self updateProgress];
}

// Seek goes to the Now Playing app, so another app is made Now Playing first (kept while the mixer is
// open, the same as the play buttons), then sent once MediaRemote reports it.
- (void)seekApp:(NSString *)d to:(double)t {
    if (!pSetElapsedTime && !pSendCommandToPlayerWithResult) return;
    BOOL playing = [self rowPlaying:d];
    // Apps that take no position changes but do skip by seconds (Overcast) get one skip of the dragged distance:
    // the skip command carries its interval, and such apps skip by the interval they're sent.
    NSDictionary *meta = metaFor(d);
    BOOL noSeek = [meta[@"canSeek"] isKindOfClass:NSNumber.class] && ![meta[@"canSeek"] boolValue];
    BOOL bySkip = noSeek && (meta[@"skipForward"] || meta[@"skipBack"]);
    double from = [msProgressFor(d, playing)[@"elapsed"] doubleValue];
    void (^go)(void) = ^{
        if (bySkip) {
            double delta = t - from;
            if (fabs(delta) < 1) return;
            unsigned int cmd = delta > 0 ? 17 : 18;
            CFStringRef *key = (CFStringRef *)dlsym(RTLD_DEFAULT, "kMRMediaRemoteOptionSkipInterval");
            id path = realPathFor(d);
            NSDictionary *opts = key && *key ? @{(__bridge NSString *)*key: @(fabs(delta))} : nil;
            if (!opts) { mslog(@"MIXER seek %@ by skip: no interval key", d); return; }
            // iOS 14 ignores addressed sends; the app is Now Playing by now, so the plain command reaches it
            if (pSendCommandToPlayer && pSendCommand) pSendCommand(cmd, opts);
            else if (path && pSendCommandToPlayerWithResult) pSendCommandToPlayerWithResult(cmd, opts, path, 0, mrq, ^(id r) {});
            else { mslog(@"MIXER seek %@ by skip: no path", d); return; }
            mslog(@"MIXER seek %@ to %.1f by skipping %.1f s", d, t, delta);
        } else {
            if (!pSetElapsedTime) return;
            pSetElapsedTime(t);
            mslog(@"MIXER seek %@ to %.1f", d, t);
        }
        msProgressSeeked(d, t, playing);
        [self updateProgress];
    };
    if ([overriddenBundle isEqualToString:d] || (!overriddenBundle && [baseNowPlaying isEqualToString:d])) { go(); return; }
    int targetPid = 0;
    for (NSDictionary *item in appList) if ([item[@"bundleID"] isEqualToString:d]) { targetPid = [item[@"pid"] intValue]; break; }
    if (!mixerOverride) mixerOverridePrev = [overriddenBundle copy];
    mixerOverride = [d copy];
    applyOverride(d);
    dispatch_async(mrq, ^{
        BOOL ready = NO;
        for (int i = 0; i < 15 && !ready && targetPid && pGetNowPlayingApplicationPID; i++) {
            if (i) usleep(100000);
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block int np = 0;
            pGetNowPlayingApplicationPID(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(int pid) { np = pid; dispatch_semaphore_signal(sem); });
            if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC))) break;
            ready = (np == targetPid);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (ready) go();
            else mslog(@"MIXER seek %@ not sent: Now Playing never reached it", d);
        });
    });
}

- (void)iconTapped:(UITapGestureRecognizer *)gr {
    NSString *b = [gr.view.accessibilityIdentifier substringFromIndex:5];
    if (!b.length) return;
    mslog(@"MIXER open %@", b);
    msOpenAppByUser(b, gr.view);
}

- (void)updateRowState {
    for (UIView *rv in self.rowsContent.subviews) {
        // the master row follows another writer (mixerctl boost) unless it is being dragged
        if ([rv.accessibilityIdentifier isEqualToString:@"eq-row"]) continue;
        if ([rv.accessibilityIdentifier isEqualToString:@"master-row"]) {
            UISlider *sl = (UISlider *)[rv viewWithTag:5991];
            if ([sl isKindOfClass:UISlider.class] && !sl.tracking && fabsf(sl.value - msReadMasterBoost()) > 0.005f) {
                sl.value = msReadMasterBoost();
                ((UILabel *)[rv viewWithTag:5990]).text = [NSString stringWithFormat:@"%d%%", (int)lroundf(sl.value * 100)];
            }
            continue;
        }
        NSMutableArray *controls = [NSMutableArray array];
        for (UIView *c in rv.subviews) {
            if (c.tag >= 8801 && c.tag < 8900) [controls addObjectsFromArray:c.subviews];
            else [controls addObject:c];
        }
        for (UIView *c in controls) {
            if ([c isKindOfClass:UISlider.class] && c.tag >= 1 && c.tag <= self.rowsData.count && !self.tracking) {
                NSDictionary *row = self.rowsData[c.tag - 1];
                float target = [row[@"volume"] floatValue];
                if (fabsf(((UISlider *)c).value - target) > 0.03f) ((UISlider *)c).value = target;
                UILabel *pct = [c.superview viewWithTag:5000 + c.tag];
                if ([pct isKindOfClass:UILabel.class]) pct.text = [NSString stringWithFormat:@"%d%%", (int)lroundf(target * 100)];
            } else if (c.tag >= 6001 && c.tag < 6001 + self.rowsData.count) {
                [(MSEqView *)c setRunning:[self.rowsData[c.tag - 6001][@"playing"] boolValue]];
            } else if ([c isKindOfClass:UIButton.class] && c.tag >= 1 && c.tag <= self.rowsData.count && ![c.accessibilityIdentifier hasPrefix:@"kill-"]) {
                NSDictionary *row = self.rowsData[c.tag - 1];
                UIButton *btn = (UIButton *)c;
                BOOL wantPause = [row[@"playing"] boolValue];
                NSString *want = !wantPause ? @"Play" : msPauseCommandFor(row[@"displayID"]) == 3 ? @"Stop" : @"Pause";
                if (![btn.accessibilityLabel isEqualToString:want]) {
                    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightSemibold];
                    NSString *sym = [want isEqualToString:@"Stop"] ? @"stop.fill" : wantPause ? @"pause.fill" : @"play.fill";
                    [btn setImage:[UIImage systemImageNamed:sym withConfiguration:cfg] forState:UIControlStateNormal];
                    btn.accessibilityLabel = want;
                }
            }
        }
    }
}

- (void)sliderTouchDown:(UISlider *)s {
    mslog(@"MIXER sliderTouchDown tag=%ld", (long)s.tag); self.tracking = YES; msSnapZone = NO; }
- (void)sliderTouchUp:(UISlider *)s {
    self.tracking = NO;
    NSUInteger idx = s.tag - 1;
    if (idx < self.rowsData.count) mixerWriteVolumeRow(self.rowsData[idx], s.value);
}
- (void)sliderChanged:(UISlider *)s {
    msSnapToUnity(s);
    UILabel *pct = [self viewWithTag:5000 + s.tag] ?: [s.superview viewWithTag:5000 + s.tag];
    if (!pct) for (UIView *v in s.superview.subviews) if (v.tag == 5000 + s.tag) { pct = (UILabel *)v; break; }
    pct.text = [NSString stringWithFormat:@"%d%%", (int)lroundf(s.value * 100)];
    static NSTimeInterval lastCommit;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - lastCommit >= 0.1) {
        lastCommit = now;
        [self commitSlider:s];
    }
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(commitSlider:) object:s];
    [self performSelector:@selector(commitSlider:) withObject:s afterDelay:0.12];
}
static NSMutableDictionary *pendingVols; // displayID -> {@"v", @"at"}: our own writes, until scans converge

- (void)commitSlider:(UISlider *)s {
    NSUInteger idx = s.tag - 1;
    if (idx >= self.rowsData.count) return;
    NSString *d = self.rowsData[idx][@"displayID"];
    if (!pendingVols) pendingVols = [NSMutableDictionary dictionary];
    pendingVols[d] = @{@"v": @(s.value), @"at": @(NSDate.date.timeIntervalSince1970)};
    mixerWriteVolumeRow(self.rowsData[idx], s.value);
}
- (void)sendUnaddressed:(NSString *)d {
    msMarkPress();
    // No player path needed: with the override in force the target IS Now Playing, so a
    // bare command lands on it. Covers the zero-clients state after a respring.
    for (NSMutableDictionary *row in self.rowsData) {
        if ([row[@"displayID"] isEqualToString:d] && [row isKindOfClass:NSMutableDictionary.class]) {
            row[@"playing"] = [row[@"playing"] boolValue] ? @0 : @1;
            break;
        }
    }
    if (!pendingPlay) pendingPlay = [NSMutableDictionary dictionary];
    for (NSMutableDictionary *row in self.rowsData) {
        if ([row[@"displayID"] isEqualToString:d]) { pendingPlay[d] = @{@"playing": row[@"playing"], @"at": @(NSDate.date.timeIntervalSince1970)}; break; }
    }
    [self updateRowState];
    BOOL nowOn = NO; int rpid = 0;
    for (NSDictionary *row in self.rowsData) if ([row[@"displayID"] isEqualToString:d]) { nowOn = [row[@"playing"] boolValue]; rpid = [row[@"pid"] intValue]; break; }
    if ([d isEqualToString:@"com.apple.WebKit.GPU"] && msWebAddressedSend(nowOn ? 0 : 1, rpid)) {
        // iOS 14 web audio: explicit play or pause, addressed to the page's player
    } else {
        mslog(@"MIXER toggle %@ sent unaddressed", d);
        if (pSendCommand) pSendCommand(2, nil);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self refresh]; });
}

- (void)sendToggle:(NSString *)d path:(id)path {
    msMarkPress();
    // mixer-initiated playback must not retrigger the solo prompt: the user is deliberately multitracking
    if (!soloSuppressUntil) soloSuppressUntil = [NSMutableDictionary dictionary];
    soloSuppressUntil[d] = @(NSDate.date.timeIntervalSince1970 + 10);
    // Optimistic: flip the row now rather than waiting for audiomxd's next 2 s scan to
    // republish the real state. A wrong guess corrects itself on the next refresh.
    NSNumber *flipped;
    for (NSMutableDictionary *row in self.rowsData) {
        if ([row[@"displayID"] isEqualToString:d] && [row isKindOfClass:NSMutableDictionary.class]) {
            flipped = [row[@"playing"] boolValue] ? @0 : @1;
            row[@"playing"] = flipped;
            break;
        }
    }
    if (!pendingPlay) pendingPlay = [NSMutableDictionary dictionary];
    if (flipped) pendingPlay[d] = @{@"playing": flipped, @"at": @(NSDate.date.timeIntervalSince1970)};
    [self updateRowState];
    // an explicit play, pause or stop: some apps handle no toggle (ATC: toggle listed, nothing answers it)
    unsigned int cmd = flipped ? ([flipped boolValue] ? 0 : msPauseCommandFor(d)) : 2;
    if (pSendCommandToPlayer && pSendCommand) {
        // iOS 14 ignores the addressed send; this app is Now Playing (direct or just overridden)
        Boolean pok = pSendCommand(cmd, nil);
        mslog(@"MIXER toggle %@ plain send ok %d", d, pok);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self refresh]; });
        return;
    }
    NSTimeInterval t0 = NSDate.date.timeIntervalSince1970;
    Boolean ok = pSendCommandToPlayerWithResult(cmd, nil, path, 0, mrq, ^(id r) {
        @try {
            id err = [r respondsToSelector:@selector(sendError)] ? [r sendError] : nil;
            id st = [r respondsToSelector:@selector(handlerReturnStatuses)] ? [r handlerReturnStatuses] : nil;
            id rp = [r respondsToSelector:@selector(playerPath)] ? [r playerPath] : nil;
            mslog(@"MIXER toggle %@ result after %.2fs: error %@ statuses %@ to %@", d, NSDate.date.timeIntervalSince1970 - t0, err, st, rp);
        } @catch (NSException *e) {}
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self refresh]; });
    });
    mslog(@"MIXER toggle %@ cmd %u accepted %d path %@", d, cmd, ok, path);
}

- (void)togglePlay:(UIButton *)btn {
    mslog(@"MIXER togglePlay entry tag=%ld rows=%lu", (long)btn.tag, (unsigned long)self.rowsData.count);
    NSUInteger idx = btn.tag - 1;
    if (idx >= self.rowsData.count) return;
    NSString *d = self.rowsData[idx][@"displayID"];
    msGroupBreak(d); // a tap on one row breaks any universal group (see msPlaybackAll)
    static BOOL inFlight;
    if ([d isEqualToString:@"com.apple.WebKit.GPU"]) {
        if (inFlight) { mslog(@"MIXER web toggle dropped: busy"); return; }
        int webPid = [self.rowsData[idx][@"pid"] intValue];
        if (!soloSuppressUntil) soloSuppressUntil = [NSMutableDictionary dictionary];
        soloSuppressUntil[d] = @(NSDate.date.timeIntervalSince1970 + 10);
        NSString *host = self.rowsData[idx][@"host"];
        inFlight = YES;
        msFreshNPPID(^(int np) {
            inFlight = NO;
            NSString *npb = bundleForNPPID(np);
            BOOL webOwns = np > 0 && (np == webPid || [npb isEqualToString:d] || (host.length && [npb isEqualToString:host]));
            if (webOwns) {
                mslog(@"MIXER web toggle (Now Playing pid %d)", np);
                [self sendUnaddressed:d];
            } else if (pSendCommandToPlayerWithResult && !pSendCommandToPlayer && webPid > 0 && !webClientByPID[@(webPid)]) {
                // iOS 15+: a page MediaRemote doesn't know (it hasn't played since its app opened) can't be made
                // Now Playing or sent a command, and pages need a tap to start anyway: open its app instead
                [self openWebHost:host pid:webPid];
            } else [self webToggleOverride:d pid:webPid host:host];
        });
        return;
    }
    [self togglePlayNative:d];
}
- (void)openWebHost:(NSString *)host pid:(int)webPid {
    NSString *app = host.length ? host : msWebHostByRBS(webPid);
    if (!app.length || [app isEqualToString:@"com.apple.WebKit.GPU"]) { mslog(@"MIXER web play: app unknown, nothing to open"); return; }
    if ([app isEqualToString:@"com.apple.SafariViewService"]) { mslog(@"MIXER web play: in-app browser, nothing to open"); return; }
    mslog(@"MIXER web play: page can't take commands, opening %@", app);
    if (pendingPlay) [pendingPlay removeObjectForKey:@"com.apple.WebKit.GPU"];
    msOpenAppByUser(app, self);
}
- (void)webToggleOverride:(NSString *)d pid:(int)webPid host:(NSString *)host {
    msMarkPress();
    static BOOL inFlight;
    if (inFlight) { mslog(@"MIXER web toggle dropped: busy"); return; }
    {
        // another app owns Now Playing: switch it to web audio (kept while the mixer is open, like native rows),
        // wait until MediaRemote reports the web pid, then send a bare toggle
        inFlight = YES;
        if (!mixerOverride) mixerOverridePrev = [overriddenBundle copy];
        mixerOverride = [d copy];
        mslog(@"MIXER web toggle (override, prev %@, web pid %d)", mixerOverridePrev ?: @"none", webPid);
        applyOverride(d);
        dispatch_async(mrq, ^{
            BOOL ready = NO;
            for (int i = 0; i < 15 && !ready && webPid > 0 && pGetNowPlayingApplicationPID; i++) {
                if (i) usleep(100000);
                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                __block int np = 0;
                pGetNowPlayingApplicationPID(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(int pid) { np = pid; dispatch_semaphore_signal(sem); });
                if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC))) break;
                ready = (np == webPid);
            }
            mslog(@"MIXER web override %@ after poll", ready ? @"effective" : @"UNCONFIRMED");
            dispatch_async(dispatch_get_main_queue(), ^{
                inFlight = NO;
                if (ready) [self sendUnaddressed:d];
                else if (msSendToBrowser(0, host)) {
                    // iOS 14: paused web audio left Now Playing and the override can't bring it back
                    if (!pendingPlay) pendingPlay = [NSMutableDictionary dictionary];
                    pendingPlay[d] = @{@"playing": @1, @"at": @(NSDate.date.timeIntervalSince1970)};
                    [self refresh];
                } else {
                    mslog(@"MIXER web toggle not sent: Now Playing never reached web audio");
                    [self openWebHost:host pid:webPid];
                }
            });
        });
    }
}
- (void)togglePlayNative:(NSString *)d {
    msMarkPress();
    static BOOL inFlight;
    if (inFlight) { mslog(@"MIXER toggle %@ dropped: busy", d); return; }
    @try {
        id path = realPathFor(d);
        if (!pSendCommandToPlayerWithResult) return;
        // mediaremoted reroutes commands for apps that aren't Now Playing to the app that is.
        // Fast path: the target already owns (or is overridden to) Now Playing — send at once.
        if (path && ([overriddenBundle isEqualToString:d] || (!overriddenBundle && [baseNowPlaying isEqualToString:d]))) {
            mslog(@"MIXER toggle %@ (direct)", d);
            [self sendToggle:d path:path];
            return;
        }
        // Otherwise override and KEEP it while the mixer is open: the first press pays the
        // round-trip, later presses on this row are instant. Restored when the expansion collapses.
        inFlight = YES;
        if (!mixerOverride) mixerOverridePrev = [overriddenBundle copy];
        mixerOverride = [d copy];
        mslog(@"MIXER toggle %@ (override, prev %@)", d, mixerOverridePrev ?: @"none");
        applyOverride(d);
        // The override reaches mediaremoted asynchronously; a fixed wait either wastes time or
        // fires too early and the command is misrouted or dropped. Poll for it instead.
        int targetPid = 0;
        for (NSDictionary *item in appList) if ([item[@"bundleID"] isEqualToString:d]) { targetPid = [item[@"pid"] intValue]; break; }
        dispatch_async(mrq, ^{
            BOOL ready = NO;
            for (int i = 0; i < 15 && !ready; i++) {
                if (i) usleep(100000);
                if (!targetPid || !pGetNowPlayingApplicationPID) break;
                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                __block int np = 0;
                pGetNowPlayingApplicationPID(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(int pid) { np = pid; dispatch_semaphore_signal(sem); });
                if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC))) break;
                ready = (np == targetPid);
            }
            mslog(@"MIXER override %@ after poll", ready ? @"effective" : @"UNCONFIRMED");
            dispatch_async(dispatch_get_main_queue(), ^{
                inFlight = NO;
                if (path) [self sendToggle:d path:path];
                else [self sendUnaddressed:d];
            });
        });
    } @catch (NSException *e) { inFlight = NO; mslog(@"MIXER toggle exception %@", e.name); }
}
@end

// ---- 2.0 prototype: data and commands for Mixer's own Control Center module (MixerPlayerModule.bundle) ----
// The module asks NSClassFromString(@"MSMediaBridge") so it never links against this dylib.
#define LASTPLAYEDP STATEDIR "/lastplayed.plist"
static NSDictionary *lastPlayedCache;

static BOOL msAppInstalled(NSString *bundle) {
    if (!bundle.length) return NO;
    @try {
        Class ac = objc_getClass("SBApplicationController");
        id ctl = ac ? ((id (*)(id, SEL))objc_msgSend)(ac, @selector(sharedInstance)) : nil;
        if (!ctl) return YES; // can't tell: keep it
        return ((id (*)(id, SEL, id))objc_msgSend)(ctl, @selector(applicationWithBundleIdentifier:), bundle) != nil;
    } @catch (NSException *e) { return YES; }
}

static NSString *msAppName(NSString *bundle) {
    @try {
        Class ac = objc_getClass("SBApplicationController");
        id ctl = ac ? ((id (*)(id, SEL))objc_msgSend)(ac, @selector(sharedInstance)) : nil;
        id app = ctl ? ((id (*)(id, SEL, id))objc_msgSend)(ctl, @selector(applicationWithBundleIdentifier:), bundle) : nil;
        NSString *name = [app respondsToSelector:@selector(displayName)] ? ((id (*)(id, SEL))objc_msgSend)(app, @selector(displayName)) : nil;
        if (name.length) return name;
    } @catch (NSException *e) {}
    return @"Now Playing";
}

@interface MSMediaBridge : NSObject
@end
@implementation MSMediaBridge
+ (UIView *)outputButton:(CGFloat)size { return [MSOutputButton buttonWithSize:size plain:YES]; }
+ (UIView *)outputButton:(CGFloat)size forApp:(NSString *)app {
    MSOutputButton *b = [MSOutputButton buttonWithSize:size plain:YES];
    b.app = app;
    return b;
}
+ (UIButton *)mixerButton:(CGFloat)size { return [MSOutputButton buttonWithSize:size plain:YES symbol:@"slider.horizontal.3"]; }
// 1 = Control Center is showing, 0 = not, -1 = can't tell (the module then goes by its window)
+ (int)controlCenterShowing {
    @try {
        id ctl = msCCController();
        BOOL known = NO, on = NO;
        for (NSString *n in @[@"isPresented", @"isVisible"]) {
            SEL sel = NSSelectorFromString(n);
            if (![ctl respondsToSelector:sel]) continue;
            known = YES;
            if (((BOOL (*)(id, SEL))objc_msgSend)(ctl, sel)) on = YES;
        }
        return known ? (on ? 1 : 0) : -1;
    } @catch (NSException *e) { return -1; }
}
+ (void)openApp:(NSString *)bundleID { [self openApp:bundleID from:nil]; }
+ (void)openApp:(NSString *)bundleID from:(UIView *)view {
    // a web page's "app" is Safari's GPU process: open Safari instead
    NSString *b = [bundleID isEqualToString:@"__stock"] ? stockOwnerBundle : bundleID;
    if ([b isEqualToString:@"com.apple.WebKit.GPU"]) b = @"com.apple.mobilesafari"; // after __stock: its owner can be the WebKit process
    mslog(@"PLAYER open %@", b);
    msOpenAppByUser(b, view);
}
// One dictionary per app page: bundleID, name, title, artist, playing (@YES/@NO), artwork (NSData, may be missing).
+ (NSArray<NSDictionary *> *)pages {
    NSMutableArray *out = [NSMutableArray array];
    if (!NSThread.isMainThread) return out;
    refreshNPInfo();
    for (NSDictionary *item in appList) {
        NSString *b = item[@"bundleID"];
        if (![b isKindOfClass:NSString.class]) continue;
        // the "__stock" entry is Now Playing that isn't an app Mixer lists, mostly web audio
        // (iOS 15 reports the WebKit process; its host app is stockOwnerBundle). It gets a page with the host
        // app's name and Now Playing info; its commands go to whatever is Now Playing.
        NSString *infoID = b;
        msRefreshWebInfo(item);
        if ([b isEqualToString:@"__stock"]) {
            if (!stockOwnerBundle.length || msHidden(stockOwnerBundle) || msIsWebPage(stockOwnerBundle)) continue;
            infoID = stockOwnerBundle;
        } else if ([b hasPrefix:@"__"] || msHidden(b)) continue;
        NSMutableDictionary *p = [NSMutableDictionary dictionary];
        p[@"bundleID"] = b;
        p[@"name"] = infoID == b ? (item[@"displayName"] ?: b)
                   : [infoID isEqualToString:@"com.apple.WebKit.GPU"] ? @"Web" : msAppName(infoID);
        NSDictionary *m = metaFor(infoID);
        if (m[@"title"]) p[@"title"] = m[@"title"];
        if (m[@"artist"]) p[@"artist"] = m[@"artist"];
        if (m[@"skipBack"]) p[@"skipBack"] = m[@"skipBack"];
        if (m[@"skipForward"]) p[@"skipForward"] = m[@"skipForward"];
        if (m[@"canPause"]) p[@"canPause"] = m[@"canPause"];
        if (npArtByBundle[infoID]) p[@"artwork"] = npArtByBundle[infoID];
        BOOL playing = [self isPlaying:b];
        p[@"playing"] = @(playing);
        // a page with nothing to show is dropped: not playing, no title, no artwork. Safari stays Now
        // Playing with empty info after a web stream ends, which left a blank player page.
        if (!playing && ![p[@"title"] length] && !p[@"artwork"]) continue;
        // Progress: MediaRemote's last snapshot for this app, advanced only while the app plays (a paused app's
        // snapshot rate is stale, so time is counted here, per call, instead of from the snapshot's rate).
        NSDictionary *pr = msProgressFor(infoID, playing); // MediaRemote's snapshot is filed under the app, not "__stock"
        if (pr) { p[@"elapsed"] = pr[@"elapsed"]; p[@"duration"] = pr[@"duration"]; }
        [out addObject:p];
    }
    // remember the last app that played something, and show it (paused) when nothing else would
    for (NSDictionary *p in out) {
        if (![p[@"playing"] boolValue] || ![p[@"title"] length]) continue;
        // the Now Playing page is remembered as its app (never the "__stock" placeholder, which can't be
        // played or opened later); web audio isn't an app to come back to
        NSString *app = [p[@"bundleID"] isEqualToString:@"__stock"] ? stockOwnerBundle : p[@"bundleID"];
        if (!app.length || [app isEqualToString:@"com.apple.WebKit.GPU"]) continue;
        NSMutableDictionary *keep = [p mutableCopy];
        keep[@"bundleID"] = app;
        [self rememberLastPlayed:keep];
        break;
    }
    if (!out.count) {
        NSDictionary *last = [self lastPlayed];
        if (last && !msAppInstalled(last[@"bundleID"])) {
            // the app was deleted: forget it
            mslog(@"last-played %@ is no longer installed", last[@"bundleID"]);
            lastPlayedCache = @{};
            dispatch_async(fileq, ^{ unlink(LASTPLAYEDP); });
            last = nil;
        }
        if (last && !msHidden(last[@"bundleID"])) {
            NSMutableDictionary *p = [last mutableCopy];
            p[@"playing"] = @NO;
            p[@"last"] = @YES;
            [out addObject:p];
        }
    }
    return out;
}

+ (NSDictionary *)lastPlayed {
    if (!lastPlayedCache) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:@LASTPLAYEDP];
        lastPlayedCache = [d[@"bundleID"] isKindOfClass:NSString.class] ? d : @{};
    }
    return lastPlayedCache.count ? lastPlayedCache : nil;
}
+ (void)rememberLastPlayed:(NSDictionary *)p {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (NSString *k in @[@"bundleID", @"name", @"title", @"artist", @"artwork"]) if (p[k]) d[k] = p[k];
    NSDictionary *old = [self lastPlayed];
    if ([old[@"bundleID"] isEqual:d[@"bundleID"]] && [old[@"title"] isEqual:d[@"title"]] && [old[@"artist"] isEqual:d[@"artist"]]
        && (old[@"artwork"] != nil) == (d[@"artwork"] != nil)) return;
    lastPlayedCache = [d copy];
    NSDictionary *save = lastPlayedCache;
    dispatch_async(fileq, ^{ [save writeToFile:@LASTPLAYEDP atomically:YES]; });
}
+ (BOOL)isPlaying:(NSString *)b {
    NSArray *ps = pressedState[b];
    if (ps && NSDate.date.timeIntervalSince1970 - [ps[1] doubleValue] < 3) return [ps[0] intValue] == 1;
    if ([b isEqualToString:@"__stock"]) {
        NSString *o = stockOwnerBundle;
        if (!o.length) return NO;
        // after the app quits, iOS keeps it as Now Playing with its last snapshot (rate 1): a closed
        // app isn't playing
        if (![o isEqualToString:@"com.apple.WebKit.GPU"] && msRunningPID(o) <= 0) return NO;
        NSNumber *sp = sessionPlaying[o] ?: sessionPlaying[@"com.apple.WebKit.GPU"];
        return [npProgByBundle[o][@"rate"] doubleValue] > 0 || sp.boolValue;
    }
    uint64_t own = appState(b);
    if (own == 1 || own == 2) return own == 1;
    NSNumber *sp = sessionPlaying[b];
    if (sp) return sp.boolValue;
    // no App Helper state and no session list (iOS 14 has no audio add-on): the Now Playing app's
    // MediaRemote playback rate is current, so use it for that app.
    BOOL np = [overriddenBundle isEqualToString:b] || (!overriddenBundle && [baseNowPlaying isEqualToString:b]);
    if (np) return [npProgByBundle[b][@"rate"] doubleValue] > 0;
    return NO;
}
// Plays a closed (or idle) app that isn't Apple's: launch it in the background, then send the command to it by
// bundle ID without iOS's launch option, which would start Apple Music in its place. Once the app lists with a
// player, the normal path takes over. If it never answers, the app opens so play can be pressed there.
// A command for a page's web audio (mixerctl, the add-on): make web audio Now Playing, then send it bare,
// the way the mixer's web row does. NO when MediaRemote doesn't know the page (it hasn't played since its app opened).
+ (BOOL)sendWeb:(unsigned int)c pid:(int)webPid {
    msMarkPress();
    if (!pSendCommand) return NO;
    if (webPid > 0 && !webClientByPID[@(webPid)] && !pSendCommandToPlayer) { mslog(@"web cmd %u: pid %d unknown to MediaRemote", c, webPid); return NO; }
    if (!soloSuppressUntil) soloSuppressUntil = [NSMutableDictionary dictionary];
    soloSuppressUntil[@"com.apple.WebKit.GPU"] = @(NSDate.date.timeIntervalSince1970 + 10);
    msFreshNPPID(^(int np) {
        if (np > 0 && (np == webPid || (webPid <= 0 && webClientByPID[@(np)]))) {
            Boolean ok = pSendCommand(c, nil);
            mslog(@"web cmd %u (Now Playing pid %d) ok %d", c, np, ok);
            return;
        }
        applyOverride(@"com.apple.WebKit.GPU");
        dispatch_async(mrq, ^{
            BOOL ready = NO;
            for (int i = 0; i < 15 && !ready && pGetNowPlayingApplicationPID; i++) {
                if (i) usleep(100000);
                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                __block int now = 0;
                pGetNowPlayingApplicationPID(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(int pid) { now = pid; dispatch_semaphore_signal(sem); });
                if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC))) break;
                ready = webPid > 0 ? now == webPid : webClientByPID[@(now)] != nil;
            }
            Boolean ok = ready ? pSendCommand(c, nil) : 0;
            mslog(@"web cmd %u after override: %@ ok %d", c, ready ? @"Now Playing" : @"never Now Playing, not sent", ok);
        });
    });
    return YES;
}

+ (void)playClosedApp:(NSString *)b command:(unsigned int)c {
    msMarkPress();
    static NSUInteger gen;
    NSUInteger mine = ++gen;
    BOOL running = msRunningPID(b) > 0;
    if (!running) {
        UIApplication *app = UIApplication.sharedApplication;
        SEL launch = NSSelectorFromString(@"launchApplicationWithIdentifier:suspended:");
        BOOL ok = [app respondsToSelector:launch] && ((BOOL (*)(id, SEL, NSString *, BOOL))objc_msgSend)(app, launch, b, YES);
        mslog(@"MODULE last-played %@ closed: background launch %@", b, ok ? @"started" : @"FAILED");
    }
    NSTimeInterval t0 = NSDate.date.timeIntervalSince1970;
    __block int sent = 0;
    __block void (^step)(void);
    __block __weak void (^weakStep)(void);
    weakStep = step = ^{
        if (mine != gen) return; // a newer press took over
        NSTimeInterval age = NSDate.date.timeIntervalSince1970 - t0;
        BOOL listed = NO;
        for (NSDictionary *item in appList) if ([item[@"bundleID"] isEqualToString:b]) { listed = YES; break; }
        if ((listed && [self isPlaying:b]) || [msPlayingBundles() containsObject:b]) { mslog(@"MODULE last-played %@ playing after %.1fs", b, age); return; }
        if (listed && sent < 3) {
            mslog(@"MODULE last-played %@ listed after %.1fs, sending cmd %u", b, age, c);
            sent = 3;
            [self send:c toApp:b];
        } else if (msRunningPID(b) > 0 && ![mrClientBundles containsObject:b]) {
            // not yet a MediaRemote client: a command by bundle ID now goes to iOS's default player
            // (Apple Music started in its place, 01:51:44). Look at the client list again instead.
            static NSTimeInterval lastRefresh;
            if (NSDate.date.timeIntervalSince1970 - lastRefresh > 0.9) { lastRefresh = NSDate.date.timeIntervalSince1970; refreshAppList(); }
        } else if (msRunningPID(b) > 0 && ((sent == 0 && age >= 0.8) || (sent == 1 && age >= 2.5) || (sent == 2 && age >= 4.5))) {
            sent++;
            Boolean ok = pSendCommandToApp(c, NULL, NULL, (__bridge CFStringRef)b, 0, mrq, ^(id unused) {});
            mslog(@"MODULE last-played cmd %u to %@ (running, try %d) sent %d", c, b, sent, ok);
        }
        if (age >= 7) {
            if (![self isPlaying:b]) { mslog(@"MODULE last-played %@ never started: opening it", b); msOpenApp(b); }
            return;
        }
        void (^next)(void) = weakStep;
        if (next) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), next);
    };
    // keep the block alive until the last step
    static NSMutableDictionary *live;
    if (!live) live = [NSMutableDictionary dictionary];
    live[b] = step;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (mine == gen && live[b] == step) [live removeObjectForKey:b]; });
    step();
}
// cmd: 0 play, 1 pause, 2 toggle, 4 next track, 5 previous track
// skip forward/back carry their interval (the page's, from the app's own command); others carry none
static NSDictionary *msSkipOptions(unsigned int cmd, NSString *b) {
    if (cmd != 17 && cmd != 18) return nil;
    static CFStringRef *key;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ key = (CFStringRef *)dlsym(RTLD_DEFAULT, "kMRMediaRemoteOptionSkipInterval"); });
    if (!key || !*key) return nil;
    NSNumber *n = metaFor(b)[cmd == 17 ? @"skipForward" : @"skipBack"];
    if (![n isKindOfClass:NSNumber.class]) n = nil;
    return @{(__bridge NSString *)*key: n ?: @(cmd == 17 ? 30 : 15)};
}

+ (void)send:(unsigned int)cmd toApp:(NSString *)b {
    msMarkPress();
    if (!b.length) return;
    if (cmd <= 2) msGroupBreak(b); // a single-app press (screen page or named command) breaks the universal group
    // the last-played page (nothing is playing): play goes to the app by bundle ID, launching it if closed
    BOOL listed = NO;
    for (NSDictionary *item in appList) if ([item[@"bundleID"] isEqualToString:b]) { listed = YES; break; }
    // A pause must never start an app: the last-played branches below turn a play/pause/toggle press into
    // play, which suits that page's only button but not a pause that arrives once the app's page is gone.
    // Other unlisted bundles still fall through: a hidden app's session has no page but is pausable.
    if (cmd == 1 && !listed && [[self lastPlayed][@"bundleID"] isEqualToString:b]) {
        mslog(@"MODULE pause %@ ignored: no player page", b);
        return;
    }
    if (!listed && [[self lastPlayed][@"bundleID"] isEqualToString:b] && pSendCommandToApp && ![b hasPrefix:@"com.apple."]) {
        // Another maker's app: iOS's launch-for-playback can't start most of them and plays Apple Music
        // instead (seen with Plexamp). Start the app in the background here and send play once it is up.
        [self playClosedApp:b command:(cmd <= 2 ? 0 : cmd)];
        return;
    }
    if (!listed && [[self lastPlayed][@"bundleID"] isEqualToString:b] && pSendCommandToApp) {
        unsigned int c = cmd <= 2 ? 0 : cmd; // play/pause/toggle on a paused page means play
        NSTimeInterval t0 = NSDate.date.timeIntervalSince1970;
        // the completion's argument type isn't known on every iOS version, so it is never touched
        Boolean ok = pSendCommandToApp(c, NULL, NULL, (__bridge CFStringRef)b, 1, mrq, ^(id unused) {
            mslog(@"MODULE last-played cmd %u to %@: answered after %.2fs", c, b, NSDate.date.timeIntervalSince1970 - t0);
        });
        mslog(@"MODULE last-played cmd %u to %@ (launch if closed) sent %d", c, b, ok);
        return;
    }
    if ([b isEqualToString:@"__stock"]) {
        // the Now Playing page that isn't a listed app (web audio): the plain command goes to it
        if (cmd <= 2) {
            if (!pressedState) pressedState = [NSMutableDictionary dictionary];
            pressedState[b] = @[@(cmd == 0 ? 1 : cmd == 1 ? 2 : ([self isPlaying:b] ? 2 : 1)), @(NSDate.date.timeIntervalSince1970)];
        }
        // only while something is Now Playing: a bare command with nothing Now Playing launches iOS's
        // default player (Spotify). Paused web audio that left Now Playing gets it through its browser instead.
        NSString *owner = [stockOwnerBundle copy];
        msFreshNPPID(^(int np) {
            // play/pause/toggle become an explicit play or pause: pressedState (set above) holds the wanted state
            unsigned int c = cmd <= 2 ? ([self isPlaying:@"__stock"] ? 0 : 1) : cmd;
            if (np > 0 && webClientByPID[@(np)] && msWebAddressedSend(c, np)) {
                // iOS 14 web audio: addressed to the page's player, never a bare command
            } else if (np != 0) {
                Boolean ok = pSendCommand ? pSendCommand(cmd, msSkipOptions(cmd, b)) : 0;
                mslog(@"MODULE cmd %u to Now Playing (%@, pid %d) ok %d", cmd, owner, np, ok);
            } else if (!msSendToBrowser(cmd <= 2 ? 0 : cmd, owner)) {
                mslog(@"MODULE cmd %u not sent: nothing is Now Playing", cmd);
            }
        });
        return;
    }
    if (!pSendCommandToPlayerWithResult) return;
    if (cmd <= 2) {
        BOOL now = [self isPlaying:b];
        long want = cmd == 0 ? 1 : cmd == 1 ? 2 : (now ? 2 : 1);
        cmd = want == 1 ? 0 : 1; // explicit play or pause: the app's real state may differ from MediaRemote's
        if (cmd == 1 && msPauseCommandFor(b) == 3) { cmd = 3; mslog(@"MODULE %@ can't pause: stop instead", b); }
        if (!pressedState) pressedState = [NSMutableDictionary dictionary];
        pressedState[b] = @[@(want), @(NSDate.date.timeIntervalSince1970)];
        if (!soloSuppressUntil) soloSuppressUntil = [NSMutableDictionary dictionary];
        soloSuppressUntil[b] = @(NSDate.date.timeIntervalSince1970 + 10);
        // web audio is seen by solo and the Now Playing pin as the WebKit session, not as the browser
        if (msIsWebPage(b)) soloSuppressUntil[@"com.apple.WebKit.GPU"] = soloSuppressUntil[b];
    }
    id path = realPathFor(b);
    if (msIsWebPage(b)) {
        int webPid = 0;
        for (NSDictionary *item in appList) if ([item[@"bundleID"] isEqualToString:b]) { webPid = [item[@"pid"] intValue]; break; }
        if (pSendCommandToPlayer && msWebAddressedSend(cmd, webPid)) return; // iOS 14
        if (path) {
            NSTimeInterval t0 = NSDate.date.timeIntervalSince1970;
            pSendCommandToPlayerWithResult(cmd, msSkipOptions(cmd, b), path, 0, mrq, ^(id r) {
                id err = [r respondsToSelector:@selector(sendError)] ? [r sendError] : nil;
                mslog(@"MODULE cmd %u to %@ (web player): answer after %.2fs error %@", cmd, b, NSDate.date.timeIntervalSince1970 - t0, err);
            });
            return;
        }
        mslog(@"MODULE cmd %u to %@ (web): no player path", cmd, b);
        return;
    }
    BOOL isNP = [overriddenBundle isEqualToString:b] || (!overriddenBundle && [baseNowPlaying isEqualToString:b]);
    void (^fire)(void) = ^{
        NSTimeInterval t0 = NSDate.date.timeIntervalSince1970;
        if (pSendCommandToPlayer && pSendCommand) {
            // iOS 14 ignores the addressed send; the override has just made this app Now Playing
            Boolean ok = pSendCommand(cmd, msSkipOptions(cmd, b));
            mslog(@"MODULE cmd %u to %@: plain send ok %d", cmd, b, ok);
        } else if (path) {
            pSendCommandToPlayerWithResult(cmd, msSkipOptions(cmd, b), path, 0, mrq, ^(id r) {
                id err = [r respondsToSelector:@selector(sendError)] ? [r sendError] : nil;
                mslog(@"MODULE cmd %u to %@: answer after %.2fs error %@", cmd, b, NSDate.date.timeIntervalSince1970 - t0, err);
            });
        } else if (pSendCommand) {
            pSendCommand(cmd, msSkipOptions(cmd, b));
            mslog(@"MODULE cmd %u to %@ unaddressed", cmd, b);
        }
    };
    if (isNP && pSendCommandToPlayer && pSendCommand) {
        // iOS 14's addressed send answers without error but the app ignores it; the plain command
        // goes to the Now Playing app, which this is.
        Boolean ok = pSendCommand(cmd, msSkipOptions(cmd, b));
        mslog(@"MODULE cmd %u to %@ (Now Playing, plain send ok %d)", cmd, b, ok);
        return;
    }
    if (isNP) { mslog(@"MODULE cmd %u to %@ (Now Playing)", cmd, b); fire(); return; }
    // Not Now Playing: make it so first (mediaremoted reroutes commands for other apps), wait until it is, then send.
    applyOverride(b);
    int targetPid = 0;
    for (NSDictionary *item in appList) if ([item[@"bundleID"] isEqualToString:b]) { targetPid = [item[@"pid"] intValue]; break; }
    mslog(@"MODULE cmd %u to %@ (override first, pid %d)", cmd, b, targetPid);
    dispatch_async(mrq, ^{
        BOOL ready = NO;
        for (int i = 0; i < 15 && !ready && targetPid > 0 && pGetNowPlayingApplicationPID; i++) {
            if (i) usleep(60000);
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block int np = 0;
            pGetNowPlayingApplicationPID(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(int pid) { np = pid; dispatch_semaphore_signal(sem); });
            if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC))) break;
            ready = (np == targetPid);
        }
        mslog(@"MODULE override %@", ready ? @"effective" : @"UNCONFIRMED");
        dispatch_async(dispatch_get_main_queue(), fire);
    });
}
// The module says when Control Center opens and closes: pages keep their order while it is open and a stream
// that becomes the only one playing doesn't take Now Playing from under the user's fingers.
+ (void)controlCenterWillPresent {
    mslog(@"MEM cc open %.1f MB", msFootprintMB());
    ccVisible = YES;
    msAudioHealthOnControlCenter();
    refreshAppList();
}
+ (void)controlCenterDidDismiss {
    mslog(@"MEM cc closed %.1f MB", msFootprintMB());
    ccVisible = NO;
    ccHead = nil;
    userDrivenSelection = NO;
}
+ (UIImage *)iconFor:(NSString *)b {
    // the "__stock" page shows its owner app's icon; web audio with no known browser shows Safari's
    if ([b isEqualToString:@"__stock"]) b = stockOwnerBundle;
    if (!b.length || [b isEqualToString:@"com.apple.WebKit.GPU"]) b = @"com.apple.mobilesafari";
    SEL sel = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
    if (![UIImage respondsToSelector:sel]) return nil;
    return ((UIImage *(*)(id, SEL, NSString *, int, CGFloat))objc_msgSend)(UIImage.class, sel, b, 2, UIScreen.mainScreen.scale);
}
@end

// mixerctl (the RemoteCompanion add-on's tool) leaves requests in STATEDIR/cmd as <id>.plist ({args}) and
// posts com.goldenappleguy.mixer/cmd. Each request gets <id>.reply.plist ({code, out}) and is removed.
#define CMDDIR STATEDIR "/cmd"
static void msPublishMixing(void) {
    static int token;
    if (!token) notify_register_check("com.goldenappleguy.mixer.mixing", &token);
    id m = msPref(@"Mixing");
    uint64_t on = ![m respondsToSelector:@selector(boolValue)] || [m boolValue];
    uint64_t old = 2; notify_get_state(token, &old);
    if (old == on) return;
    notify_set_state(token, on);
    notify_post("com.goldenappleguy.mixer.mixing");
}
static void msSetPref(NSString *key, id value) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, CFSTR("com.goldenappleguy.mixer"));
    CFPreferencesAppSynchronize(CFSTR("com.goldenappleguy.mixer"));
    msReloadPrefs();
    msWriteMixFilter();
    msPublishMixing();
    notify_post("com.goldenappleguy.mixer/changed");
}
static NSDictionary *msVolumes(void) {
    return [NSDictionary dictionaryWithContentsOfFile:msVolumesPath()] ?: @{};
}
// The apps a name can mean, most likely first: listed pages, audio sessions, apps with a volume set, the
// last-played app, hidden apps, then every installed app.
static NSString *msResolveApp(NSString *q) {
    q = [q stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (!q.length) return nil;
    NSMutableOrderedSet *known = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *item in appList) if ([item[@"bundleID"] length] && ![item[@"bundleID"] isEqualToString:@"__stock"]) [known addObject:item[@"bundleID"]];
    for (NSDictionary *sx in msLoadSessions()) if ([sx[@"displayID"] isKindOfClass:NSString.class]) [known addObject:sx[@"displayID"]];
    for (NSString *k in msVolumes()) [known addObject:k];
    NSString *last = [MSMediaBridge lastPlayed][@"bundleID"];
    if (last.length) [known addObject:last];
    id hidden = msPref(@"HiddenApps");
    if ([hidden isKindOfClass:NSArray.class]) [known addObjectsFromArray:hidden];
    for (NSString *b in known) if ([b caseInsensitiveCompare:q] == NSOrderedSame) return b;
    if ([q caseInsensitiveCompare:@"web"] == NSOrderedSame || [q caseInsensitiveCompare:@"web audio"] == NSOrderedSame) return @"com.apple.WebKit.GPU";
    for (NSString *b in known) if ([msAppName(b) caseInsensitiveCompare:q] == NSOrderedSame) return b;
    @try {
        Class ac = objc_getClass("SBApplicationController");
        id ctl = ac ? ((id (*)(id, SEL))objc_msgSend)(ac, @selector(sharedInstance)) : nil;
        NSArray *all = [ctl respondsToSelector:@selector(allApplications)] ? ((id (*)(id, SEL))objc_msgSend)(ctl, @selector(allApplications)) : nil;
        NSString *prefix = nil;
        for (id app in all) {
            NSString *b = [app respondsToSelector:@selector(bundleIdentifier)] ? ((id (*)(id, SEL))objc_msgSend)(app, @selector(bundleIdentifier)) : nil;
            NSString *n = [app respondsToSelector:@selector(displayName)] ? ((id (*)(id, SEL))objc_msgSend)(app, @selector(displayName)) : nil;
            if (!b.length) continue;
            if ([b caseInsensitiveCompare:q] == NSOrderedSame || [n caseInsensitiveCompare:q] == NSOrderedSame) return b;
            if (!prefix && [n.lowercaseString hasPrefix:q.lowercaseString]) prefix = b;
        }
        if (prefix) return prefix;
    } @catch (NSException *e) {}
    return nil;
}
// the WebKit GPU pid playing (or last playing) for an app, 0 if its sound isn't web audio
static int msWebPIDForHost(NSString *host) {
    if (!host.length || [host isEqualToString:@"com.apple.WebKit.GPU"]) return 0;
    int found = 0;
    for (NSDictionary *sx in msLoadSessions()) {
        if (![sx[@"displayID"] isEqualToString:@"com.apple.WebKit.GPU"]) continue;
        int pid = [sx[@"pid"] intValue];
        NSString *h = webkitParentByPID[@(pid)] ?: sx[@"host"] ?: msWebHostByRBS(pid);
        if (pid > 0 && [h isEqualToString:host] && (!found || [sx[@"playing"] boolValue])) found = pid;
    }
    return found;
}
static NSString *msNameOf(NSString *b) {
    if (![b isEqualToString:@"com.apple.WebKit.GPU"]) return msAppName(b);
    // web audio goes by its app (the browser or the app showing the page) when there is just one
    NSMutableSet *hosts = [NSMutableSet set];
    for (NSDictionary *s in msLoadSessions()) {
        if (![s[@"displayID"] isEqualToString:b]) continue;
        NSString *h = webkitParentByPID[@([s[@"pid"] intValue])] ?: s[@"host"] ?: msWebHostByRBS([s[@"pid"] intValue]);
        if ([h isKindOfClass:NSString.class] && h.length) [hosts addObject:h];
    }
    return hosts.count == 1 ? msAppName(hosts.anyObject) : @"Web";
}
static NSString *msPercent(double v) { return [NSString stringWithFormat:@"%ld%%", lround(v * 100)]; }

// mixerctl with no app acts on every player, not only Now Playing: the page list plus any playing audio
// session without a page (a hidden app). Sessions are joined to pages by pid, because an app's player can
// report a different bundle than its audio session (Podcast This: PodcastThis.<hash>.unsigned for the
// player, com.saihgupr.podcastthis for the session); the page's bundle is the one commands can address.
// Pause targets what is playing, play targets what is paused; an app paused from the iPhone counts as
// paused, so a pause leaves it alone.
static NSArray<NSString *> *msCommandTargets(BOOL wantPlaying) {
    NSMutableDictionary<NSNumber *, NSNumber *> *sessionPlayingByPID = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, NSString *> *sessionIDByPID = [NSMutableDictionary dictionary];
    for (NSDictionary *s in [NSArray arrayWithContentsOfFile:msSessionsPath()]) {
        NSString *d = s[@"displayID"];
        if (![d isKindOfClass:NSString.class] || !d.length) continue;
        if ([s[@"category"] isEqualToString:@"AmbientSound"] || [s[@"mixes"] boolValue]) continue;
        int pid = [s[@"pid"] intValue];
        if (pid <= 0 || kill(pid, 0) != 0) continue;
        sessionPlayingByPID[@(pid)] = @([s[@"playing"] boolValue]);
        sessionIDByPID[@(pid)] = d;
    }
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSMutableSet<NSNumber *> *seenPIDs = [NSMutableSet set];
    for (NSDictionary *item in appList) {
        NSString *b = item[@"bundleID"];
        if (![b isKindOfClass:NSString.class] || !b.length) continue;
        int pid = [item[@"pid"] intValue];
        if (pid > 0) [seenPIDs addObject:@(pid)];
        BOOL playing = [MSMediaBridge isPlaying:b] || [sessionPlayingByPID[@(pid)] boolValue];
        if (playing == wantPlaying) [out addObject:b];
    }
    // a playing session with no page is a hidden app; its session ID is the app's bundle, which a command
    // can address. The shared WebKit process has no bundle of its own (its web audio page is "__stock").
    if (wantPlaying) {
        for (NSNumber *pid in sessionPlayingByPID) {
            if (![sessionPlayingByPID[pid] boolValue] || [seenPIDs containsObject:pid]) continue;
            NSString *d = sessionIDByPID[pid];
            if (!d || [d isEqualToString:@"com.apple.WebKit.GPU"]) continue;
            [out addObject:d];
        }
    }
    return out;
}

// Universal play/pause (no app named): pause targets what is playing, play resumes what is paused, and
// toggle pauses when anything is playing. A pause remembers the exact set it paused; the next play/toggle
// resumes that set. A single-app tap in between (msGroupBreak) replaces the set with that one app, which
// universal play/pause then acts on alone. Returns NO when there is nothing to act on, so the caller can
// fall back to its single-app/original send. Runs on the main queue, like msRunCommand.
static BOOL msPlaybackAll(unsigned int verbCmd, NSString **outMsg) {
    unsigned int c = verbCmd;
    NSArray<NSString *> *targets = nil;
    if (c == 2) { // toggle: pause when anything is playing, otherwise resume below
        targets = msCommandTargets(YES);
        if (targets.count) c = 1;
        else { c = 0; targets = nil; }
    } else if (c == 1) { // pause: what is playing (msCommandTargets' YES = currently playing)
        targets = msCommandTargets(YES);
    }
    if (c == 1) {
        if (!targets.count) return NO;
        msGroupPaused = [targets mutableCopy];
        msSingleAnchor = targets.count == 1 ? [targets.firstObject copy] : nil;
    } else { // play, or toggle with nothing playing: resume
        c = 0;
        if (msGroupPaused.count) {
            NSMutableSet<NSString *> *listed = [NSMutableSet set];
            for (NSDictionary *item in appList) if ([item[@"bundleID"] length]) [listed addObject:item[@"bundleID"]];
            NSSet<NSString *> *pausedNow = [NSSet setWithArray:msCommandTargets(NO)];
            NSMutableArray<NSString *> *keep = [NSMutableArray array];
            for (NSString *b in msGroupPaused)
                if (![MSMediaBridge isPlaying:b] && ([listed containsObject:b] || [pausedNow containsObject:b])) [keep addObject:b];
            targets = keep;
            msGroupPaused = nil; // consumed, even if nothing on the list can resume any more
        } else if (msSingleAnchor.length) {
            targets = @[msSingleAnchor];
        } else {
            targets = msCommandTargets(NO);
        }
        if (!targets.count) return NO;
    }
    // A send to an app that isn't Now Playing makes it Now Playing first (60-130 ms on iOS 17), so the sends go
    // 0.3 s apart. The Now Playing app goes first: it needs no switch and answers at once.
    NSString *npApp = overriddenBundle ?: baseNowPlaying;
    if (npApp.length && [targets containsObject:npApp] && ![targets.firstObject isEqualToString:npApp]) {
        NSMutableArray *ordered = [targets mutableCopy];
        [ordered removeObject:npApp];
        [ordered insertObject:npApp atIndex:0];
        targets = ordered;
    }
    for (NSUInteger i = 0; i < targets.count; i++) {
        NSString *t = targets[i];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            msInFanOut = YES;
            [MSMediaBridge send:c toApp:t];
            msInFanOut = NO;
        });
    }
    if (outMsg) {
        NSMutableArray *names = [NSMutableArray array];
        for (NSUInteger i = 0; i < targets.count; i++) {
            if (i == 3) {
                [names addObject:[NSString stringWithFormat:@"+%lu", (unsigned long)(targets.count - 3)]];
                break;
            }
            [names addObject:msNameOf(targets[i])];
        }
        *outMsg = [NSString stringWithFormat:@"%@ %@", c == 0 ? @"Playing" : @"Paused", [names componentsJoinedByString:@", "]];
    }
    mslog(@"UNIVERSAL %@ -> %@", c == 0 ? @"play" : @"pause", [targets componentsJoinedByString:@","]);
    return YES;
}

static NSDictionary *msRunCommand(NSArray<NSString *> *args) {
    NSString *verb = args.firstObject.lowercaseString ?: @"";
    NSArray *rest = args.count > 1 ? [args subarrayWithRange:NSMakeRange(1, args.count - 1)] : @[];
    NSString *restText = [rest componentsJoinedByString:@" "];
    NSString *usage = @"usage: mixerctl volume <app> <0-200|up|down|mute|unmute> | volume reset | boost [100-200|off|status] | eq [on|off|status|preset <name>|band <n> <dB>|reset] | play|pause|toggle|next|previous [app] | "
                       "hide|unhide <app> | mixing [on|off|toggle] | mix [all|chosen] | web [app|chosen|never] | enabled [on|off|toggle] | speaker [0-100] | pills | status | playing | last";
    #define FAIL(msg) return @{@"code": @1, @"out": (msg)}
    #define OK(msg) return @{@"code": @0, @"out": (msg)}
    if ([verb isEqualToString:@"status"]) {
        NSMutableArray *lines = [NSMutableArray array];
        NSSet *playing = msPlayingBundles();
        NSDictionary *vols = msVolumes();
        NSMutableOrderedSet *apps = [NSMutableOrderedSet orderedSet];
        for (NSDictionary *item in appList) if ([item[@"bundleID"] length] && ![item[@"bundleID"] isEqualToString:@"__stock"]) [apps addObject:item[@"bundleID"]];
        [apps addObjectsFromArray:playing.allObjects];
        for (NSString *b in apps) {
            BOOL p = [playing containsObject:b] || [MSMediaBridge isPlaying:b];
            NSString *line = [NSString stringWithFormat:@"%@: %@, %@", msNameOf(b), p ? @"Playing" : @"Paused", msPercent([vols[b] ?: @1 doubleValue])];
            [lines addObject:line];
        }
        if (!lines.count) [lines addObject:@"Nothing Playing"];
        id m = msPref(@"Mixing");
        [lines addObject:[NSString stringWithFormat:@"Audio Mixing: %@", (![m respondsToSelector:@selector(boolValue)] || [m boolValue]) ? @"On" : @"Off"]];
        OK([lines componentsJoinedByString:@"\n"]);
    }
    if ([verb isEqualToString:@"playing"]) OK(([NSString stringWithFormat:@"%lu", (unsigned long)msPlayingBundles().count]));
    if ([verb isEqualToString:@"last"]) OK(msLastStarted ?: @"None");
    // Use iPhone Microphone: with Bluetooth headphones, apps record from the iPhone (audio part, iOS 17+)
    if ([verb isEqualToString:@"mic"]) {
        if (!MIXER_MIC) FAIL(@"The microphone choice is not in this version");
        if (!msMultiOutput()) FAIL(@"The microphone choice needs iOS 17");
        id cur = msPref(@"PhoneMic");
        BOOL on = [cur respondsToSelector:@selector(boolValue)] && [cur boolValue];
        NSString *w = restText.lowercaseString;
        if ([w isEqualToString:@"on"]) on = YES;
        else if ([w isEqualToString:@"off"]) on = NO;
        else if ([w isEqualToString:@"toggle"]) on = !on;
        else if (w.length) FAIL(usage);
        if (w.length) msSetPref(@"PhoneMic", @(on));
        OK(on ? @"On" : @"Off");
    }
    // the iPhone Speaker volume (apps on the speaker while the phone plays elsewhere): Mixer's and iOS's, which match
    // the volume pills (each output's and each playing app's) without changing anything, while two outputs are in use
    if ([verb isEqualToString:@"pills"]) {
        if (!msTwoOutputs()) FAIL(@"The volume pills show while headphones or another output is in use");
        dispatch_async(dispatch_get_main_queue(), ^{
            msPressRouteTarget = msRouteVolume();
            [[MSVolumeHUD shared] showRoute:msPressRouteTarget speaker:msSpeakerVolume()];
        });
        OK(@"Shown");
    }
    if ([verb isEqualToString:@"speaker"]) {
        if (!msMultiOutput()) FAIL(@"The speaker volume needs iOS 17");
        NSString *w = restText;
        if (w.length) {
            NSScanner *sc = [NSScanner scannerWithString:w];
            int pct;
            if (![sc scanInt:&pct] || !sc.isAtEnd || pct < 0 || pct > 100) FAIL(usage);
            msSetSpeakerVolume(pct / 100.0f);
        }
        float ios = -1;
        BOOL haveIOS = msIOSSpeakerVolume(&ios);
        OK(([NSString stringWithFormat:@"Speaker %.0f%%%@", msSpeakerVolume() * 100, haveIOS ? [NSString stringWithFormat:@" (iOS %.0f%%)", ios * 100] : @""]));
    }
    if ([verb isEqualToString:@"mixing"] || [verb isEqualToString:@"enabled"]) {
        NSString *key = [verb isEqualToString:@"mixing"] ? @"Mixing" : @"Enabled";
        id cur = msPref(key);
        BOOL on = ![cur respondsToSelector:@selector(boolValue)] || [cur boolValue];
        NSString *w = restText.lowercaseString;
        if ([w isEqualToString:@"on"]) on = YES;
        else if ([w isEqualToString:@"off"]) on = NO;
        else if ([w isEqualToString:@"toggle"]) on = !on;
        else if (w.length) FAIL(usage);
        if (w.length) msSetPref(key, @(on));
        OK(on ? @"On" : @"Off");
    }
    if ([verb isEqualToString:@"mix"]) {
        NSString *w = restText.lowercaseString;
        if ([w isEqualToString:@"all"]) msSetPref(@"MixMode", @NO);
        else if ([w isEqualToString:@"chosen"]) msSetPref(@"MixMode", @YES);
        else if (w.length) FAIL(usage);
        OK(([msPref(@"MixMode") boolValue] ? @"Chosen Apps" : @"All Apps"));
    }
    if ([verb isEqualToString:@"web"]) {
        NSArray *names = @[@"Same as App", @"Chosen", @"Never Mix"];
        NSString *w = restText.lowercaseString;
        if (w.length) {
            // the words from before the rename still work
            NSDictionary *words = @{@"app": @0, @"same": @0, @"same as app": @0, @"normal": @0,
                                    @"chosen": @1, @"whitelisted": @1, @"never": @2, @"never mix": @2, @"blacklisted": @2};
            NSNumber *n = words[w];
            if (!n) FAIL(usage);
            NSUInteger i = n.unsignedIntegerValue;
            msSetPref(@"MixWebAudio", @(i));
        }
        NSInteger v = (NSInteger)msPrefNumber(@"MixWebAudio", 0, 0, 2);
        OK(names[v]);
    }
    if ([verb isEqualToString:@"hide"] || [verb isEqualToString:@"unhide"]) {
        NSString *b = msResolveApp(restText);
        if (!b) FAIL(([NSString stringWithFormat:@"No app named %@", restText.length ? restText : @"(none)"]));
        id list = msPref(@"HiddenApps");
        NSMutableArray *m = [list isKindOfClass:NSArray.class] ? [list mutableCopy] : [NSMutableArray array];
        [m removeObject:b];
        if ([verb isEqualToString:@"hide"]) [m addObject:b];
        msSetPref(@"HiddenApps", m);
        refreshAppList();
        OK(([NSString stringWithFormat:@"%@: %@", msNameOf(b), [verb isEqualToString:@"hide"] ? @"Hidden" : @"Shown"]));
    }
    NSDictionary *cmds = @{@"play": @0, @"pause": @1, @"toggle": @2, @"next": @4, @"previous": @5};
    if (cmds[verb]) {
        unsigned int verbCmd = [cmds[verb] unsignedIntValue];
        // No app named: universal play/pause over every player (msPlaybackAll); empty there means the
        // single-app fallbacks below (Now Playing / last played).
        if (!restText.length && verbCmd <= 2 && msPlayAllOn) {
            NSString *msg = nil;
            if (msPlaybackAll(verbCmd, &msg)) OK(msg);
        }
        NSString *b = nil;
        if (restText.length) {
            b = msResolveApp(restText);
            if (!b) FAIL(([NSString stringWithFormat:@"No app named %@", restText]));
        } else {
            b = overriddenBundle ?: baseNowPlaying ?: [MSMediaBridge lastPlayed][@"bundleID"];
            if (!b.length) FAIL(@"Nothing Playing");
        }
        unsigned int c = [cmds[verb] unsignedIntValue];
        // a browser (or app) whose sound is web audio: the command goes to its page, not the app
        int webPid = msWebPIDForHost(b);
        if (webPid > 0 || [b isEqualToString:@"com.apple.WebKit.GPU"]) {
            BOOL webPlaying = NO;
            for (NSDictionary *sx in msLoadSessions()) {
                if (![sx[@"displayID"] isEqualToString:@"com.apple.WebKit.GPU"] || ![sx[@"playing"] boolValue]) continue;
                if (webPid <= 0 || [sx[@"pid"] intValue] == webPid) webPlaying = YES;
            }
            if (c == 2) c = webPlaying ? 1 : 0;
            if (c <= 1 && (c == 1) != webPlaying) OK(([NSString stringWithFormat:@"%@: %@", msNameOf(b), webPlaying ? @"Playing" : @"Paused"]));
            msGroupBreak(b); // a named command is a single-app press: it breaks any universal group
            if (![MSMediaBridge sendWeb:c pid:webPid]) FAIL(([NSString stringWithFormat:@"%@ can't be controlled until it plays", msNameOf(b)]));
            NSArray *words = @[@"Playing", @"Paused", @"", @"", @"Next Track", @"Previous Track"];
            OK(([NSString stringWithFormat:@"%@: %@", msNameOf(b), c < words.count ? words[c] : @"Sent"]));
        }
        if (c == 2) c = [MSMediaBridge isPlaying:b] ? 1 : 0;
        BOOL listed = NO;
        for (NSDictionary *item in appList) if ([item[@"bundleID"] isEqualToString:b]) { listed = YES; break; }
        if (!listed && c == 0 && ![b isEqualToString:[MSMediaBridge lastPlayed][@"bundleID"]]) {
            msGroupBreak(b); // a named command is a single-app press: it breaks any universal group
            // an app with no player page yet (closed, or open with nothing played): start it the way the
            // last-played page does. Apple's players launch for playback; other apps start in the background.
            if ([b hasPrefix:@"com.apple."] && pSendCommandToApp) pSendCommandToApp(0, NULL, NULL, (__bridge CFStringRef)b, 1, mrq, ^(id unused) {});
            else [MSMediaBridge playClosedApp:b command:0];
        } else if (!listed && c != 0 && ![b isEqualToString:[MSMediaBridge lastPlayed][@"bundleID"]]) {
            FAIL(([NSString stringWithFormat:@"%@ isn't playing", msNameOf(b)]));
        } else {
            [MSMediaBridge send:c toApp:b];
        }
        NSArray *words = @[@"Playing", @"Paused", @"", @"", @"Next Track", @"Previous Track"];
        OK(([NSString stringWithFormat:@"%@: %@", msNameOf(b), words[c]]));
    }
    // Equalizer (iOS 17+): acts on the curve of the output in use (or the shared curve with Same Curve for All Outputs)
    //   mixerctl eq [status|on|off|toggle] | eq preset <name> | eq band <1-10|Hz> <dB> | eq reset
    if ([verb isEqualToString:@"eq"]) {
        if (!msEQSupported()) FAIL(@"The equalizer is not available on this iOS");
        NSString *eqUsage = @"usage: mixerctl eq [status|on|off|toggle] | eq preset <name> | eq band <1-10|Hz> <dB> | eq reset";
        NSString *sub = rest.count ? [rest.firstObject lowercaseString] : @"status";
        NSString *slot = msEQSlot(msEQRouteClass());
        if ([sub isEqualToString:@"on"] || [sub isEqualToString:@"off"] || [sub isEqualToString:@"toggle"]) {
            BOOL on = [sub isEqualToString:@"on"] || ([sub isEqualToString:@"toggle"] && !msEQOn());
            if (on && !msEQEnabled()) msSetPref(@"EQEnabled", @YES);
            msSetPref(@"EQOff", @(!on));
            msWriteEQPlist();
            OK(on ? @"On" : @"Off");
        }
        if ([sub isEqualToString:@"status"]) {
            NSArray *g = msEQGains(slot);
            NSArray *labels = @[@"31", @"62", @"125", @"250", @"500", @"1k", @"2k", @"4k", @"8k", @"16k"];
            NSMutableArray *bands = [NSMutableArray array];
            for (NSUInteger b = 0; b < g.count; b++) [bands addObject:[NSString stringWithFormat:@"%@ %+.1f", labels[b], [g[b] floatValue]]];
            OK(([NSString stringWithFormat:@"EQ %@, output %@%@, preset %@, preamp %.1f dB\n%@", msEQOn() ? @"on" : msEQEnabled() ? @"off" : @"off (not enabled in Settings)",
                 msEQClassName(msEQRouteClass()), msEQSameAll() ? @" (same curve for all)" : @"", msEQName(slot), msEQPreamp(g),
                 [bands componentsJoinedByString:@", "]]));
        }
        if ([sub isEqualToString:@"preset"]) {
            NSString *want = [[rest subarrayWithRange:NSMakeRange(1, rest.count - 1)] componentsJoinedByString:@" "];
            NSMutableArray *all = [msEQPresetNames() mutableCopy];
            NSDictionary *user = [msPref(@"EQUserPresets") isKindOfClass:NSDictionary.class] ? msPref(@"EQUserPresets") : @{};
            [all addObjectsFromArray:[user.allKeys sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)]];
            for (NSString *name in all)
                if ([name caseInsensitiveCompare:want] == NSOrderedSame && msEQApplyPreset(slot, name))
                    OK(([NSString stringWithFormat:@"%@: %@", msEQClassName(msEQRouteClass()), name]));
            FAIL(([NSString stringWithFormat:@"No preset named \"%@\". Presets: %@", want, [all componentsJoinedByString:@", "]]));
        }
        if ([sub isEqualToString:@"band"] && rest.count == 3) {
            NSString *which = [rest[1] lowercaseString];
            double n = [[which stringByReplacingOccurrencesOfString:@"k" withString:@""] doubleValue] * ([which hasSuffix:@"k"] ? 1000 : 1);
            NSInteger band = -1;
            if (n >= 1 && n <= 10 && ![which hasSuffix:@"k"] && floor(n) == n) band = (NSInteger)n - 1;
            else if (n >= 20) { // nearest centre frequency
                double best = 1e9;
                const double freqs[10] = {31.25, 62.5, 125, 250, 500, 1000, 2000, 4000, 8000, 16000};
                for (int b = 0; b < 10; b++) if (fabs(log2(n / freqs[b])) < best) { best = fabs(log2(n / freqs[b])); band = b; }
            }
            if (band < 0) FAIL(eqUsage);
            msEQSetBand(slot, (NSUInteger)band, [rest[2] floatValue]);
            OK(([NSString stringWithFormat:@"band %ld: %+.1f dB", (long)band + 1, [msEQGains(slot)[band] floatValue]]));
        }
        if ([sub isEqualToString:@"reset"]) {
            for (NSString *sl in MSEQClasses) msEQApplyPreset(sl, @"Flat");
            OK(@"All curves flat");
        }
        FAIL(eqUsage);
    }
    // Master Boost (iOS 17+): mixerctl boost [100-200|off|status]
    if ([verb isEqualToString:@"boost"]) {
        if (!msMasterSupported()) FAIL(@"Master Boost needs iOS 17");
        NSString *arg = rest.count ? [rest.firstObject lowercaseString] : @"status";
        if ([arg isEqualToString:@"status"])
            OK(([NSString stringWithFormat:@"master boost %ld%%, volume boost %@, max %ld%%, limiter %@", lround(msReadMasterBoost() * 100),
                 msVolumeBoost() ? @"on" : @"off", lround(msVolumeTop() * 100), msLimiterOn() ? @"on" : @"off"]));
        if ([arg isEqualToString:@"off"]) { msWriteMasterBoost(1.0f); OK(@"master boost 100%"); }
        if (!msVolumeBoost()) FAIL(@"Volume Boost is off: turn it on in Mixer's settings first");
        NSScanner *sc = [NSScanner scannerWithString:[arg stringByReplacingOccurrencesOfString:@"%" withString:@""]];
        double n;
        if (rest.count != 1 || ![sc scanDouble:&n] || !sc.isAtEnd) FAIL(usage);
        double want = n / 100.0;
        double v = msWriteMasterBoost((float)(round(want * 100) / 100));
        NSString *note = want > msVolumeTop() + 0.001 ? [NSString stringWithFormat:@" (limited to max %ld%%)", lround(msVolumeTop() * 100)] : @"";
        OK(([NSString stringWithFormat:@"master boost %ld%%%@", lround(v * 100), note]));
    }
    if ([verb isEqualToString:@"volume"]) {
        if (rest.count == 1 && [[rest.firstObject lowercaseString] isEqualToString:@"reset"]) {
            int r = msResetAllVolumes();
            if (r < 0) FAIL(@"Couldn't reset app volumes");
            if (activeMixerView && ![(UIView *)activeMixerView isHidden]) [(id)activeMixerView performSelector:@selector(refresh)];
            OK(r ? @"All apps reset to 100%" : @"All apps already at 100%");
        }
        if (rest.count < 2) FAIL(usage);
        NSString *level = [rest.lastObject lowercaseString];
        NSString *name = [[rest subarrayWithRange:NSMakeRange(0, rest.count - 1)] componentsJoinedByString:@" "];
        NSString *b = msResolveApp(name);
        if (!b) FAIL(([NSString stringWithFormat:@"No app named %@", name]));
        NSDictionary *vols = msVolumes();
        double cur = [vols[b] ?: @1 doubleValue];
        // the level before a mute, so unmute can go back to it
        NSString *mutedPath = @STATEDIR "/muted.plist";
        NSMutableDictionary *muted = [[NSDictionary dictionaryWithContentsOfFile:mutedPath] mutableCopy] ?: [NSMutableDictionary dictionary];
        double v;
        if ([level isEqualToString:@"up"]) v = cur + 0.1;
        else if ([level isEqualToString:@"down"]) v = cur - 0.1;
        else if ([level isEqualToString:@"mute"]) { if (cur > 0.001) muted[b] = @(cur); v = 0; }
        else if ([level isEqualToString:@"unmute"]) { v = cur > 0.001 ? cur : [muted[b] ?: @1 doubleValue]; [muted removeObjectForKey:b]; }
        else {
            NSScanner *sc = [NSScanner scannerWithString:[level stringByReplacingOccurrencesOfString:@"%" withString:@""]];
            double n;
            if (![sc scanDouble:&n] || !sc.isAtEnd) FAIL(usage);
            v = n / 100.0;
        }
        double top = msVolumeTop();
        double want = v;
        v = MAX(0, MIN(top, round(v * 100) / 100));
        [muted writeToFile:mutedPath atomically:YES];
        mixerWriteVolumeKeys(@[b], (float)v);
        if (activeMixerView && ![(UIView *)activeMixerView isHidden]) [(id)activeMixerView performSelector:@selector(refresh)];
        NSString *note = want > top + 0.001 ? (msVolumeBoost() ? [NSString stringWithFormat:@" (limited to max %ld%%)", lround(top * 100)] : @" (volume boost is off: limited to 100%)") : @"";
        OK(([NSString stringWithFormat:@"%@: %@%@", msNameOf(b), v < 0.001 ? @"Muted" : msPercent(v), note]));
    }
    // Settings > App Audio (prefs): each app's saved output and volume, set before it plays. Bundle IDs only.
    //   appaudio                                  "top <max volume> outputs <0|1> mic <0|1>", then
    //                                             "<app> <volume> <phone|speaker> <default|phone|headset>" per app set
    //   appaudio <app> volume <0-2> | output <phone|speaker> | mic <default|phone|headset>
    if ([verb isEqualToString:@"appaudio"]) {
        NSString *aaUsage = @"usage: appaudio [open [app] | <app> volume <0-2> | <app> output <phone|speaker>]";
        // Settings at App Audio, on the page of the app named or the app in front
        if (rest.count && [rest[0] isEqualToString:@"open"]) {
            __block NSString *app = rest.count > 1 ? rest[1] : nil;
            __block NSString *err = nil;
            void (^work)(void) = ^{
                if (!app.length) {
                    id sb = UIApplication.sharedApplication;
                    id front = [sb respondsToSelector:@selector(_accessibilityFrontMostApplication)] ? ((id (*)(id, SEL))objc_msgSend)(sb, @selector(_accessibilityFrontMostApplication)) : nil;
                    NSString *fb = [front respondsToSelector:@selector(bundleIdentifier)] ? ((id (*)(id, SEL))objc_msgSend)(front, @selector(bundleIdentifier)) : nil;
                    if ([fb isKindOfClass:NSString.class] && fb.length && ![fb isEqualToString:@"com.apple.Preferences"]) app = fb;
                }
                if (!app.length) { err = @"No app is open"; return; }
                [@{@"app": app, @"at": @(CFAbsoluteTimeGetCurrent())} writeToFile:@STATEDIR "/openappaudio.plist" atomically:YES];
                // off the main thread: LSApplicationWorkspace's open waits on SpringBoard, which runs this thread
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    Class ws = objc_getClass("LSApplicationWorkspace");
                    id w = ws ? ((id (*)(id, SEL))objc_msgSend)(ws, NSSelectorFromString(@"defaultWorkspace")) : nil;
                    SEL open = NSSelectorFromString(@"openSensitiveURL:withOptions:");
                    BOOL ok = [w respondsToSelector:open] &&
                        ((BOOL (*)(id, SEL, NSURL *, id))objc_msgSend)(w, open, [NSURL URLWithString:@"prefs:root=Mixer"], nil);
                    if (!ok) mslog(@"APPAUDIO Settings didn't open");
                });
            };
            if (NSThread.isMainThread) work(); else dispatch_sync(dispatch_get_main_queue(), work);
            if (err) FAIL(err);
            mslog(@"APPAUDIO open %@", app);
            OK(app);
        }
        if (!rest.count) {
            NSDictionary *vols = msVolumes(), *outs = [NSDictionary dictionaryWithContentsOfFile:@MSOUTFILE] ?: @{};
            NSDictionary *mics = [NSDictionary dictionaryWithContentsOfFile:@MSMICFILE] ?: @{};
            NSMutableSet *apps = [NSMutableSet setWithArray:vols.allKeys];
            [apps addObjectsFromArray:outs.allKeys];
            [apps addObjectsFromArray:mics.allKeys];
            NSMutableArray *lines = [NSMutableArray arrayWithObject:[NSString stringWithFormat:@"top %.2f outputs %d mic %d", msVolumeTop(), msMultiOutput(), MIXER_MIC && msMultiOutput()]];
            for (NSString *app in apps) {
                if (![app isKindOfClass:NSString.class] || ![app containsString:@"."] || [app containsString:@" "]) continue;
                id v = vols[app];
                BOOL spk = [outs[app] isEqual:@"speaker"];
                id mic = mics[app];
                [lines addObject:[NSString stringWithFormat:@"%@ %.2f %@ %@", app, [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 1.0,
                                  spk ? @"speaker" : @"phone", [mic isEqual:@"phone"] || [mic isEqual:@"headset"] ? mic : @"default"]];
            }
            OK([lines componentsJoinedByString:@"\n"]);
        }
        if (rest.count != 3) FAIL(aaUsage);
        NSString *app = rest[0], *what = [rest[1] lowercaseString], *val = [rest[2] lowercaseString];
        if ([what isEqualToString:@"volume"]) {
            double v = MAX(0, MIN(msVolumeTop(), round(val.doubleValue * 100) / 100));
            mixerWriteVolumeKeys(@[app], (float)v);
            if (activeMixerView && ![(UIView *)activeMixerView isHidden]) [(id)activeMixerView performSelector:@selector(refresh)];
            OK(([NSString stringWithFormat:@"%@ %.2f", app, v]));
        }
        if ([what isEqualToString:@"output"]) {
            if (!msMultiOutput()) FAIL(@"Per-app output needs iOS 17");
            msSetAppOutput(app, [val isEqualToString:@"speaker"] ? @"speaker" : nil);
            OK(([NSString stringWithFormat:@"%@ %@", app, val]));
        }
        if ([what isEqualToString:@"mic"]) {
            if (!MIXER_MIC) FAIL(@"The microphone choice is not in this version");
            if (!msMultiOutput()) FAIL(@"The microphone choice needs iOS 17");
            if (![@[@"default", @"phone", @"headset"] containsObject:val]) FAIL(aaUsage);
            NSMutableDictionary *d = [[NSDictionary dictionaryWithContentsOfFile:@MSMICFILE] mutableCopy] ?: [NSMutableDictionary dictionary];
            if ([val isEqualToString:@"default"]) [d removeObjectForKey:app]; else d[app] = val;
            [d writeToFile:@MSMICFILE atomically:YES];
            mslog(@"MIC %@ -> %@", app, val);
            OK(([NSString stringWithFormat:@"%@ %@", app, val]));
        }
        FAIL(aaUsage);
    }
    FAIL(usage);
    #undef FAIL
    #undef OK
}
static void msHandleCommands(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *f in [fm contentsOfDirectoryAtPath:@CMDDIR error:nil]) {
        if (![f hasSuffix:@".plist"] || [f hasSuffix:@".reply.plist"]) continue;
        NSString *path = [@CMDDIR stringByAppendingPathComponent:f];
        NSDictionary *req = [NSDictionary dictionaryWithContentsOfFile:path];
        [fm removeItemAtPath:path error:nil];
        NSArray *args = req[@"args"];
        if (![args isKindOfClass:NSArray.class]) continue;
        NSDictionary *reply;
        @try { reply = msRunCommand(args); }
        @catch (NSException *e) { reply = @{@"code": @1, @"out": [NSString stringWithFormat:@"Error: %@", e.reason ?: e.name]}; }
        mslog(@"ADDON %@ -> %@ %@", [args componentsJoinedByString:@" "], reply[@"code"], [reply[@"out"] stringByReplacingOccurrencesOfString:@"\n" withString:@" | "]);
        [reply writeToFile:[[path stringByDeletingPathExtension] stringByAppendingString:@".reply.plist"] atomically:YES];
    }
}

// the hooks into Apple's media module (swiping its pages, its play/pause state and presses) were removed:
// Mixer Player (playermodule/) is the media module now.

// Universal pause/play from elsewhere: a bare MRMediaRemoteSendCommand only reaches the Now Playing app.
// RemoteCompanion's CLI commands (rc pause / play / playpause) send exactly that, from its RemoteCommand
// dylib in this same SpringBoard process, so take those calls over and fan them out to every player
// (msPlaybackAll). RC's handlers ask MRMediaRemoteGetNowPlayingApplicationIsPlaying first and send from
// its completion block (a tail call, so the send's own return address points into libdispatch, not RC):
// wrap that completion when RC calls it and flag the send made while it runs. Everything else (Mixer's
// own sends, other tweaks, RC's other features) passes through. RC sends its pause as a toggle (2) and
// its playpause as play/pause by the Now Playing app's state, which msPlaybackAll's toggle covers —
// except that state can say paused while apps are in fact playing, so a bare play that resumes nothing
// but finds apps playing is read as a toggle in msHookedSendCommand below.
static Boolean (*msOrigSendCommand)(unsigned int cmd, NSDictionary *opts);
static _Thread_local BOOL msRCInFlight; // set while an RC is-playing completion block runs, on its thread
static _Thread_local BOOL msRCAnswerNo; // the is-playing answer RC was just told on that thread
static NSString *msCallerImage(void *returnAddress) {
    // arm64e signs the return address (PAC): strip the top bits or dladdr finds nothing
    uintptr_t p = (uintptr_t)returnAddress & 0x0000FFFFFFFFFFFFULL;
    Dl_info info;
    if (!p || !dladdr((void *)p, &info) || !info.dli_fname) return nil;
    return @(info.dli_fname);
}
// SpringBoard asks is-playing several times a second while media plays: look each call site up once
// (dladdr walks the loaded images) and keep the answer. Call sites are few and fixed for the process's life.
static BOOL msCallerIsRC(void *returnAddress) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static NSMutableDictionary<NSNumber *, NSNumber *> *known;
    // arm64e signs return addresses with the stack pointer mixed in: strip the signature, or one call site
    // gives a new key every time
    NSNumber *key = @((uintptr_t)returnAddress & 0x0000FFFFFFFFFFFFULL);
    os_unfair_lock_lock(&lock);
    NSNumber *hit = known[key];
    os_unfair_lock_unlock(&lock);
    if (hit) return hit.boolValue;
    NSString *img = msCallerImage(returnAddress);
    BOOL rc = [img containsString:@"RemoteCommand"] || [img containsString:@"RemoteCompanion"];
    os_unfair_lock_lock(&lock);
    if (!known) known = [NSMutableDictionary dictionary];
    if (known.count < 256) known[key] = @(rc);
    os_unfair_lock_unlock(&lock);
    return rc;
}
typedef void (^MRIsPlayingBlock)(Boolean isPlaying);
static void (*msOrigGetIsPlaying)(dispatch_queue_t queue, MRIsPlayingBlock block);
static void msHookedGetIsPlaying(dispatch_queue_t queue, MRIsPlayingBlock block) {
    // off: straight through, before the caller lookup
    if (!msPlayAllOn) { if (msOrigGetIsPlaying) msOrigGetIsPlaying(queue, block); return; }
    BOOL fromRC = msCallerIsRC(__builtin_return_address(0));
    if (block && fromRC && msOrigGetIsPlaying) {
        MRIsPlayingBlock orig = [block copy];
        msOrigGetIsPlaying(queue, ^(Boolean isPlaying) {
            msRCInFlight = YES;
            msRCAnswerNo = !isPlaying;
            orig(isPlaying);
            msRCInFlight = NO;
        });
        return;
    }
    if (msOrigGetIsPlaying) msOrigGetIsPlaying(queue, block);
}
static Boolean msHookedSendCommand(unsigned int cmd, NSDictionary *opts) {
    BOOL fromRC = msRCInFlight;
    BOOL answerNo = msRCAnswerNo;
    if (cmd <= 2 && (!opts || !opts.count) && fromRC && msPlayAllOn && !msOff()) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!msPlaybackAll(cmd, NULL)) {
                // RC's playpause sends play when Now Playing's is-playing says paused. With apps in
                // fact playing (and nothing paused to resume), that answer was wrong: read the play
                // as the toggle it meant and pause every player.
                if (cmd == 0 && answerNo && msCommandTargets(YES).count && msPlaybackAll(2, NULL)) {
                    mslog(@"UNIVERSAL bare play with apps playing: read as toggle");
                } else {
                    mslog(@"UNIVERSAL no targets for cmd %u, original sent", cmd);
                    if (msOrigSendCommand) msOrigSendCommand(cmd, opts);
                }
            }
        });
        return 1;
    }
    return msOrigSendCommand ? msOrigSendCommand(cmd, opts) : 0;
}

// A play/pause press from headphones (AirPods, other Bluetooth headphones, a wired headset button): Mixer's
// mediaremoted part (headset/) reports it, and iOS sends the command to the Now Playing app as usual. With
// Play and Pause All on, the other apps follow. A pause or play goes out at once (the Now Playing app getting
// it twice changes nothing); a toggle waits for the Now Playing app to answer and follows where it went.
static void msHeadsetPress(uint64_t state) {
    unsigned int type = (unsigned int)(state & 0xff);
    NSString *from = (state & 0x100) ? @"Bluetooth" : (state & 0x400) ? @"headset button" : @"accessory";
    if (!msPlayAllOn || msOff() || type > 2) { mslog(@"HEADSET %u from %@: Play and Pause All off", type, from); return; }
    static NSTimeInterval last;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - last < 0.3) return; // one press, reported once
    last = now;
    mslog(@"HEADSET %u from %@", type, from);
    if (type <= 1) { msPlaybackAll(type, NULL); return; }
    NSString *np = [overriddenBundle ?: baseNowPlaying copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        BOOL npPlaying = np.length && [MSMediaBridge isPlaying:np];
        mslog(@"HEADSET toggle: %@ now %@", np ?: @"no Now Playing app", npPlaying ? @"playing" : @"paused");
        msPlaybackAll(npPlaying ? 0 : 1, NULL);
    });
}

// Hooked only once Play and Pause All is turned on, so nothing of it runs for everyone else. Turning it off
// again leaves the hooks in place until a respring, passing every call straight through.
static void msInstallPlayAllHooks(void) {
    static BOOL sendHooked;
    if (sendHooked || !pSendCommand) return;
    typedef void (*MSHookFunction_t)(void *symbol, void *replace, void **result);
    MSHookFunction_t hookFn = (MSHookFunction_t)dlsym(RTLD_DEFAULT, "MSHookFunction");
    if (!hookFn) { mslog(@"universal send hook: MSHookFunction missing, bare sends stay single-app"); return; }
    sendHooked = YES;
    hookFn((void *)pSendCommand, (void *)msHookedSendCommand, (void **)&msOrigSendCommand);
    void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
    void *getIsPlaying = h ? dlsym(h, "MRMediaRemoteGetNowPlayingApplicationIsPlaying") : NULL;
    if (getIsPlaying) hookFn(getIsPlaying, (void *)msHookedGetIsPlaying, (void **)&msOrigGetIsPlaying);
    mslog(@"universal send hook installed (bare RC sends fan out to every player)");
}

static void resolveMediaRemote(void) {
    void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
    if (!h) { mslog(@"MediaRemote dlopen failed"); return; }
    pGetNowPlayingClients = (typeof(pGetNowPlayingClients))dlsym(h, "MRMediaRemoteGetNowPlayingClients");
    pGetLocalOrigin = (typeof(pGetLocalOrigin))dlsym(h, "MRMediaRemoteGetLocalOrigin");
    pGetPlayersForClient = (typeof(pGetPlayersForClient))dlsym(h, "MRMediaRemoteGetPlayersForClient");
    pGetNowPlayingApplicationPID = (typeof(pGetNowPlayingApplicationPID))dlsym(h, "MRMediaRemoteGetNowPlayingApplicationPID");
    pRegisterForNowPlayingNotifications = (typeof(pRegisterForNowPlayingNotifications))dlsym(h, "MRMediaRemoteRegisterForNowPlayingNotifications");
    pClientGetBundleIdentifier = (typeof(pClientGetBundleIdentifier))dlsym(h, "MRNowPlayingClientGetBundleIdentifier");
    pClientGetParentAppBundleIdentifier = (typeof(pClientGetParentAppBundleIdentifier))dlsym(h, "MRNowPlayingClientGetParentAppBundleIdentifier");
    pClientGetDisplayName = (typeof(pClientGetDisplayName))dlsym(h, "MRNowPlayingClientGetDisplayName");
    pClientGetProcessIdentifier = (typeof(pClientGetProcessIdentifier))dlsym(h, "MRNowPlayingClientGetProcessIdentifier");
    pPlayerGetIdentifier = (typeof(pPlayerGetIdentifier))dlsym(h, "MRNowPlayingPlayerGetIdentifier");
    pGetPlaybackStateForPlayer = (typeof(pGetPlaybackStateForPlayer))dlsym(h, "MRMediaRemoteGetPlaybackStateForPlayer");
    // only where its arguments were checked (iOS 17 and later); before that web audio keeps the Now Playing page
    if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 17)
        pGetNowPlayingInfoForPlayer = (typeof(pGetNowPlayingInfoForPlayer))dlsym(h, "MRMediaRemoteGetNowPlayingInfoForPlayer");
    pGetNowPlayingInfo = (typeof(pGetNowPlayingInfo))dlsym(h, "MRMediaRemoteGetNowPlayingInfo");
    pSendCommandToPlayerWithResult = (typeof(pSendCommandToPlayerWithResult))dlsym(h, "MRMediaRemoteSendCommandToPlayerWithResult");
    // iOS 14 has no ...WithResult, only MRMediaRemoteSendCommandToPlayer (same arguments, the
    // completion gets an error code and statuses instead of a result object): wrap it.
    if (!pSendCommandToPlayerWithResult) {
        pSendCommandToPlayer = (typeof(pSendCommandToPlayer))dlsym(h, "MRMediaRemoteSendCommandToPlayer");
        if (pSendCommandToPlayer) pSendCommandToPlayerWithResult = msSendCommandToPlayerOld;
        mslog(@"send: %@", pSendCommandToPlayer ? @"MRMediaRemoteSendCommandToPlayer (no WithResult)" : @"NONE");
    }
    pSendCommand = (typeof(pSendCommand))dlsym(h, "MRMediaRemoteSendCommand");
    if (msPlayAllOn) msInstallPlayAllHooks(); // otherwise once the setting is turned on
    pSetElapsedTime = (typeof(pSetElapsedTime))dlsym(h, "MRMediaRemoteSetElapsedTime");
    pSendCommandToApp = (typeof(pSendCommandToApp))dlsym(h, "MRMediaRemoteSendCommandToApp");
    pSetOverriddenNowPlayingApplication = (typeof(pSetOverriddenNowPlayingApplication))dlsym(h, "MRMediaRemoteSetOverriddenNowPlayingApplication");
    NSString *__unsafe_unretained *name = (NSString *__unsafe_unretained *)dlsym(h, "kMRMediaRemoteActivePlayerPathsDidChange");
    NSString *__unsafe_unretained *npinfo = (NSString *__unsafe_unretained *)dlsym(h, "kMRMediaRemoteNowPlayingInfoDidChangeNotification");
    if (npinfo && *npinfo) nowPlayingInfoNotificationName = *npinfo;
    [[NSNotificationCenter defaultCenter] addObserverForName:nowPlayingInfoNotificationName object:nil queue:nil usingBlock:^(NSNotification *n) {
        npInfoAt = 0; // force past the throttle: this notification is the signal that the cache is stale
        refreshNPInfo();
    }];
    static int soloToken;
    notify_register_dispatch("com.goldenappleguy.mixer.audio.sessions", &soloToken, mrq, ^(int x) {
        dispatch_async(dispatch_get_main_queue(), ^{ soloEvaluate(); });
    });
    if (name && *name) activePlayerPathsNotificationName = *name;
    mslog(@"symbols clients=%d players=%d pid=%d note=%d", pGetNowPlayingClients != NULL, pGetPlayersForClient != NULL, pGetNowPlayingApplicationPID != NULL, activePlayerPathsNotificationName != nil);
}

%ctor {
    @autoreleasepool {
#if TARGET_OS_SIMULATOR
        // DYLD_INSERT_LIBRARIES reaches every simulator process; only SpringBoard gets the tweak
        if (strcmp(getprogname(), "SpringBoard") != 0) return;
#endif
        mkdir(STATEDIR, 0777);
        // the volume buttons from the start: in the 10 s startup step below, iOS's own display showed after a respring
        msInstallVolumeButtonHooks();
#if TARGET_OS_SIMULATOR
        // simulator-only test triggers (notifyutil -p ...): open/close Control Center, log state
        int simCCToken, simCloseToken, simDumpToken;
        notify_register_dispatch("com.goldenappleguy.mixer/sim.cc", &simCCToken, dispatch_get_main_queue(), ^(int t) {
            id cc = msCCController();
            mslog(@"SIM open CC (%@)", cc ? NSStringFromClass([cc class]) : @"no controller");
            if ([cc respondsToSelector:@selector(presentAnimated:completion:)]) ((void (*)(id, SEL, BOOL, id))objc_msgSend)(cc, @selector(presentAnimated:completion:), YES, nil);
            else if ([cc respondsToSelector:@selector(presentAnimated:)]) ((void (*)(id, SEL, BOOL))objc_msgSend)(cc, @selector(presentAnimated:), YES);
            else mslog(@"SIM no present method");
        });
        notify_register_dispatch("com.goldenappleguy.mixer/sim.close", &simCloseToken, dispatch_get_main_queue(), ^(int t) {
            id cc = msCCController();
            if ([cc respondsToSelector:@selector(dismissAnimated:completion:)]) ((void (*)(id, SEL, BOOL, id))objc_msgSend)(cc, @selector(dismissAnimated:completion:), YES, nil);
            else if ([cc respondsToSelector:@selector(dismissAnimated:)]) ((void (*)(id, SEL, BOOL))objc_msgSend)(cc, @selector(dismissAnimated:), YES);
            mslog(@"SIM close CC");
        });
        notify_register_dispatch("com.goldenappleguy.mixer/sim.dump", &simDumpToken, dispatch_get_main_queue(), ^(int t) {
            id cc = msCCController();
            BOOL pres = [cc respondsToSelector:@selector(isPresented)] && ((BOOL (*)(id, SEL))objc_msgSend)(cc, @selector(isPresented));
            BOOL vis = [cc respondsToSelector:@selector(isVisible)] && ((BOOL (*)(id, SEL))objc_msgSend)(cc, @selector(isVisible));
            mslog(@"SIM dump: ccVisible %d presented %d visible %d pages %@", ccVisible, pres, vis, [appList valueForKey:@"bundleID"]);
            if (pGetNowPlayingApplicationPID) pGetNowPlayingApplicationPID(dispatch_get_main_queue(), ^(int np) { mslog(@"SIM dump: Now Playing pid %d", np); });
            NSMutableOrderedSet *names = [NSMutableOrderedSet orderedSet];
            __block void (^walk)(UIView *);
            __block __weak void (^weakWalk)(UIView *);
            walk = ^(UIView *v) {
                NSString *cn = NSStringFromClass(v.class);
                UIResponder *r = v.nextResponder;
                NSString *vc = [r isKindOfClass:UIViewController.class] ? NSStringFromClass(r.class) : nil;
                for (NSString *n in @[cn, vc ?: @""]) {
                    if (n.length && ([n containsString:@"MRU"] || [n containsString:@"Media"] || [n containsString:@"NowPlaying"] || [n containsString:@"Module"] || [n hasSuffix:@"Window"])) [names addObject:n];
                }
                if ([cn isEqualToString:@"CCUIModuleCollectionView"]) mslog(@"SIM collection %@ subviews %lu: %@", NSStringFromCGRect(v.frame), (unsigned long)v.subviews.count, [[v.subviews valueForKey:@"class"] componentsJoinedByString:@","]);
                for (UIView *sv in v.subviews) weakWalk(sv);
            };
            weakWalk = walk;
            for (UIWindowScene *sc in UIApplication.sharedApplication.connectedScenes) {
                if (![sc isKindOfClass:UIWindowScene.class]) continue;
                for (UIWindow *w in sc.windows) if (!w.hidden) walk(w);
            }
            @try {
                Class mim = objc_getClass("CCUIModuleInstanceManager");
                id mgr = [mim respondsToSelector:@selector(sharedInstance)] ? ((id (*)(id, SEL))objc_msgSend)(mim, @selector(sharedInstance)) : nil;
                id inst = [mgr respondsToSelector:@selector(moduleInstances)] ? ((id (*)(id, SEL))objc_msgSend)(mgr, @selector(moduleInstances)) : nil;
                NSMutableArray *ids = [NSMutableArray array];
                for (id mi in inst) { id md = [mi respondsToSelector:@selector(metadata)] ? [mi valueForKey:@"metadata"] : nil; id mid = [md respondsToSelector:@selector(moduleIdentifier)] ? [md valueForKey:@"moduleIdentifier"] : NSStringFromClass([mi class]); if (mid) [ids addObject:mid]; }
                mslog(@"SIM modules (%@): %lu %@", mgr ? NSStringFromClass([mgr class]) : @"no manager", (unsigned long)[inst count], [ids componentsJoinedByString:@","]);
            } @catch (NSException *e) { mslog(@"SIM modules exception %@ %@", e.name, e.reason); }
            mslog(@"SIM tree (%lu scenes): %@", (unsigned long)UIApplication.sharedApplication.connectedScenes.count, [names.array componentsJoinedByString:@", "]);
        });
        // release check on iOS versions without a test phone (16, 18): the calls b8-b18 added
        int simBridgeToken;
        notify_register_dispatch("com.goldenappleguy.mixer/sim.bridge", &simBridgeToken, dispatch_get_main_queue(), ^(int t) {
            @try {
                mslog(@"SIMCHK MediaRemote: sendToApp %d setElapsed %d toPlayerWithResult %d toPlayer %d plain %d",
                      pSendCommandToApp != NULL, pSetElapsedTime != NULL, pSendCommandToPlayerWithResult != NULL, pSendCommandToPlayer != NULL, pSendCommand != NULL);
                id cc = msCCController();
                mslog(@"SIMCHK CC controller %@ isPresented %d isVisible %d present %d dismiss %d", cc ? NSStringFromClass([cc class]) : @"MISSING",
                      [cc respondsToSelector:@selector(isPresented)], [cc respondsToSelector:@selector(isVisible)],
                      [cc respondsToSelector:@selector(presentAnimated:)], [cc respondsToSelector:@selector(dismissAnimated:)]);
                Class br = objc_getClass("MSMediaBridge");
                int showing = ((int (*)(id, SEL))objc_msgSend)(br, NSSelectorFromString(@"controlCenterShowing"));
                NSArray *pages = ((NSArray *(*)(id, SEL))objc_msgSend)(br, NSSelectorFromString(@"pages"));
                mslog(@"SIMCHK bridge controlCenterShowing %d pages %lu %@ memory %.1f MB", showing, (unsigned long)pages.count, [pages valueForKey:@"bundleID"], msFootprintMB());
                mslog(@"SIMCHK launch API %d workspace %d app name %@", [UIApplication.sharedApplication respondsToSelector:NSSelectorFromString(@"launchApplicationWithIdentifier:suspended:")],
                      objc_getClass("LSApplicationWorkspace") != nil, msAppName(@"com.apple.Preferences"));
                UIView *ob = ((UIView *(*)(id, SEL, CGFloat))objc_msgSend)(br, NSSelectorFromString(@"outputButton:"), 28);
                mslog(@"SIMCHK output button %@ subviews %lu", ob ? NSStringFromClass(ob.class) : @"nil", (unsigned long)ob.subviews.count);
                // build a mixer with two fake rows (one with a play button) and lay it out
                MSMixerView *mv = [[MSMixerView alloc] initWithFrame:CGRectMake(0, 0, 360, 500)];
                mv.rowsData = @[@{@"displayID": @"com.apple.Preferences", @"playing": @YES, @"canPlay": @YES, @"volume": @0.8},
                                @{@"displayID": @"com.apple.mobilesafari", @"playing": @NO, @"canPlay": @NO, @"volume": @0.5}];
                ((void (*)(id, SEL))objc_msgSend)(mv, NSSelectorFromString(@"rebuild"));
                NSMutableArray *rowInfo = [NSMutableArray array];
                for (UIView *rv in mv.subviews) {
                    if (!rv.accessibilityIdentifier) continue;
                    NSMutableArray *ids = [NSMutableArray array];
                    __block void (^walk)(UIView *, CGPoint);
                    __block __weak void (^weakWalk)(UIView *, CGPoint);
                    walk = ^(UIView *v, CGPoint o) {
                        for (UIView *sv in v.subviews) {
                            CGPoint so = CGPointMake(o.x + sv.frame.origin.x, o.y + sv.frame.origin.y);
                            if (sv.accessibilityIdentifier.length || [sv isKindOfClass:UISlider.class] || [sv isKindOfClass:UIImageView.class])
                                [ids addObject:[NSString stringWithFormat:@"%@%@ (%.0f,%.0f %.0fx%.0f)", NSStringFromClass(sv.class),
                                    sv.accessibilityIdentifier.length ? [@" " stringByAppendingString:sv.accessibilityIdentifier] : @"", so.x, so.y, sv.frame.size.width, sv.frame.size.height]];
                            if (![sv isKindOfClass:UISlider.class] && ![sv isKindOfClass:objc_getClass("MSOutputButton")]) weakWalk(sv, so);
                        }
                    };
                    weakWalk = walk;
                    walk(rv, CGPointZero);
                    [rowInfo addObject:[NSString stringWithFormat:@"row %@ %.0fx%.0f: %@", rv.accessibilityIdentifier, rv.frame.size.width, rv.frame.size.height, [ids componentsJoinedByString:@"; "]]];
                }
                mslog(@"SIMCHK mixer %lu rows\n  %@", (unsigned long)rowInfo.count, [rowInfo componentsJoinedByString:@"\n  "]);
                for (NSString *cn in @[@"SBControlCenterController", @"SBControlCenterCoordinator"]) {
                    Class c = objc_getClass(cn.UTF8String);
                    NSMutableArray *cm = [NSMutableArray array], *im = [NSMutableArray array];
                    unsigned int n = 0;
                    Method *ms = c ? class_copyMethodList(object_getClass(c), &n) : NULL;
                    for (unsigned int i = 0; i < n; i++) [cm addObject:NSStringFromSelector(method_getName(ms[i]))];
                    free(ms);
                    ms = c ? class_copyMethodList(c, &n) : NULL;
                    for (unsigned int i = 0; i < n; i++) {
                        NSString *sn = NSStringFromSelector(method_getName(ms[i]));
                        if ([sn.lowercaseString containsString:@"present"] || [sn.lowercaseString containsString:@"dismiss"] || [sn.lowercaseString containsString:@"visible"]) [im addObject:sn];
                    }
                    free(ms);
                    mslog(@"SIMCHK %@ %@ class: %@ | instance: %@", cn, c ? @"" : @"MISSING", [cm componentsJoinedByString:@" "], [im componentsJoinedByString:@" "]);
                }
                mslog(@"SIMCHK done");
            } @catch (NSException *e) { mslog(@"SIMCHK exception %@ %@", e.name, e.reason); }
        });
#endif
        // master boost's app list follows the sessions (deferred: the app controller isn't ready at start)
        int boostAppsToken;
        notify_register_dispatch("com.goldenappleguy.mixer.audio.sessions", &boostAppsToken, dispatch_get_main_queue(), ^(int t) {
            if (msMasterSupported()) msUpdateBoostApps();
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (msMasterSupported()) msUpdateBoostApps();
            msWriteBoostPlist();
            msWriteEQPlist();
            // the equalizer's curve follows the output (speaker, Bluetooth, other)
            // the volume buttons while the phone plays on the speaker itself change iOS's speaker volume: take it at once
            for (NSString *name in @[@"AVSystemController_SystemVolumeDidChangeNotification", @"SystemVolumeDidChange"])
                [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
                    // only a real change (buttons, Control Center): a route change also sends one, with the speaker's held 100%
                    NSString *why = n.userInfo[@"AVSystemController_AudioVolumeChangeReasonNotificationParameter"];
                    if (CFAbsoluteTimeGetCurrent() - msLastRouteChange < 1.5) return;
                    if ([why isKindOfClass:NSString.class] && ![why isEqualToString:@"ExplicitVolumeChange"]) return;
                    if (msRouteIsBuiltIn()) msAdoptIOSSpeakerVolume();
                }];
            [NSNotificationCenter.defaultCenter addObserverForName:AVAudioSessionRouteChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
                msLastRouteChange = CFAbsoluteTimeGetCurrent();
                msWriteEQPlist();
                [[MSVolumeHUD shared] refreshAppOutputs];
                msSyncIOSSpeaker(); // another output: iOS's speaker volume to 100%; the speaker again: back to Mixer's level
                // the port can trail the notification: look again shortly
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ msWriteEQPlist(); msSyncIOSSpeaker(); });
            }];
            msRestoreSpeakerVolume();
            msPublishSpeakerApps();
            msStartBatteryWatch();
            msInstallVolumeButtonHooks(); // again, in case SpringBoard's volume class wasn't there at load (no-op once hooked)
            msStartAudioHealth();
            // YTHideProgress's setting changed: the mixer's YouTube row gains or loses its progress bar
            int ythpTok;
            notify_register_dispatch(MSYTHPSTATE, &ythpTok, dispatch_get_main_queue(), ^(int t) { refreshAppList(); });
        });
        int prefsToken;
        notify_register_dispatch("com.goldenappleguy.mixer/changed", &prefsToken, dispatch_get_main_queue(), ^(int t) {
            msReloadPrefs();
            if (msPlayAllOn) msInstallPlayAllHooks();
            msClampBoost();
            msWriteBoostPlist(); // the limiter settings reach the audio part at once
            msWriteEQPlist();
            if (activeMixerView && !activeMixerView.hidden) [activeMixerView rebuild];
            msWriteMixFilter();
            msPublishMixing();
        });
        // an app's output menu (app/Tweak.x, in place of iOS's picker): state = pid * 2, plus 1 for the iPhone Speaker
        int appOutputToken;
        notify_register_dispatch("com.goldenappleguy.mixer/appoutput", &appOutputToken, dispatch_get_main_queue(), ^(int t) {
            uint64_t st = 0;
            notify_get_state(t, &st);
            int pid = (int)(st >> 1);
            Class sac = NSClassFromString(@"SBApplicationController");
            id ctl = [sac respondsToSelector:@selector(sharedInstance)] ? [sac performSelector:@selector(sharedInstance)] : nil;
            id a = pid > 0 && [ctl respondsToSelector:@selector(applicationWithPid:)] ? ((id (*)(id, SEL, int))objc_msgSend)(ctl, @selector(applicationWithPid:), pid) : nil;
            NSString *b = [a respondsToSelector:@selector(bundleIdentifier)] ? [a performSelector:@selector(bundleIdentifier)] : nil;
            if (!b.length || !msMultiOutput()) { mslog(@"OUTPUT app menu: pid %d not found", pid); return; }
            msSetAppOutput(b, (st & 1) ? @"speaker" : nil);
        });
        int eqResetToken; // Settings > Reset Equalizer
        notify_register_dispatch("com.goldenappleguy.mixer/eqreset", &eqResetToken, dispatch_get_main_queue(), ^(int t) {
            for (NSString *sl in MSEQClasses) msEQApplyPreset(sl, @"Flat");
            mslog(@"EQ reset to flat");
        });
        int headsetToken;
        notify_register_dispatch("com.goldenappleguy.mixer/headset", &headsetToken, dispatch_get_main_queue(), ^(int t) {
            uint64_t st = 0;
            notify_get_state(t, &st);
            msHeadsetPress(st);
        });
        int cmdToken;
        notify_register_dispatch("com.goldenappleguy.mixer/cmd", &cmdToken, dispatch_get_main_queue(), ^(int t) { msHandleCommands(); });
        fileq = dispatch_queue_create("mixer.files", DISPATCH_QUEUE_SERIAL);
        mrq = dispatch_queue_create("mixer.mediaremote", DISPATCH_QUEUE_SERIAL);
        msReloadPrefs();
        msPublishMixing();
        // deferred: never resolve app paths while SpringBoard is still starting up
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ msWriteMixFilter(); });
        if (msOff()) { mslog(@"off switch present"); return; }
        int testSoloToken;
        notify_register_dispatch("com.goldenappleguy.mixer/test", &testSoloToken, dispatch_get_main_queue(), ^(int t) {
            soloCandidate = nil; soloCandidateApp = nil;
            soloLastPlayingSet = @{};
            mslog(@"solo test button shown");
            soloShow(nil, nil);
        });
        resolveMediaRemote();
        msStarted = YES;
        // memory watch, test builds only (make MEMTEST=1, and the simulator build): logs the footprint when it moves
        // 8 MB or more (checked every 10 s), and runs a Control Center open/close test when STATEDIR/memtest appears
        // (its text = number of rounds, default 20); one run at a time. Release builds keep no timer: the footprint is
        // still logged at startup and as Control Center opens and closes.
        static double lastMem;
        lastMem = msFootprintMB();
        mslog(@"MEM start %.1f MB", lastMem);
#if MS_MEMTEST || TARGET_OS_SIMULATOR
        static dispatch_source_t memTimer;
        memTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        const int64_t memEvery = 10;
        dispatch_source_set_timer(memTimer, dispatch_time(DISPATCH_TIME_NOW, memEvery * NSEC_PER_SEC), memEvery * NSEC_PER_SEC, (memEvery / 4) * NSEC_PER_SEC);
        dispatch_source_set_event_handler(memTimer, ^{
            double m = msFootprintMB();
            if (fabs(m - lastMem) >= 8) { mslog(@"MEM %.1f MB (%+.1f)", m, m - lastMem); lastMem = m; }
            static BOOL memTestRunning;
            NSString *tp = @STATEDIR "/memtest";
            if (memTestRunning || access(tp.UTF8String, F_OK) != 0) return;
            int rounds = [[NSString stringWithContentsOfFile:tp encoding:NSUTF8StringEncoding error:nil] intValue];
            unlink(tp.UTF8String);
            if (rounds <= 0) rounds = 20;
            if (rounds > 200) rounds = 200;
            id cc = msCCController();
            if (![cc respondsToSelector:@selector(presentAnimated:)] || ![cc respondsToSelector:@selector(dismissAnimated:)]) { mslog(@"MEMTEST no controller"); return; }
            double start = msFootprintMB();
            memTestRunning = YES;
            mslog(@"MEMTEST %d rounds, start %.1f MB", rounds, start);
            __block int left = rounds;
            __block void (^round)(void);
            __block __weak void (^weakRound)(void);
            round = ^{
                ((void (*)(id, SEL, BOOL))objc_msgSend)(cc, @selector(presentAnimated:), YES);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    double open = msFootprintMB();
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(cc, @selector(dismissAnimated:), YES);
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        left--;
                        mslog(@"MEMTEST round %d open %.1f closed %.1f MB", rounds - left, open, msFootprintMB());
                        if (left > 0 && weakRound) weakRound();
                        else { mslog(@"MEMTEST done: %.1f -> %.1f MB", start, msFootprintMB()); round = nil; memTestRunning = NO; }
                    });
                });
            };
            weakRound = round;
            round();
        });
        dispatch_resume(memTimer);
#endif
        mslog(@"loaded (no hooks into Apple's media module; Mixer Player is the module)");
        if (pRegisterForNowPlayingNotifications && activePlayerPathsNotificationName) {
            pRegisterForNowPlayingNotifications(dispatch_get_main_queue());
            [NSNotificationCenter.defaultCenter addObserverForName:activePlayerPathsNotificationName object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
                refreshAppList();
            }];
        }
    }
}
