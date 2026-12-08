// Mixer app helper (iOS 17.0). Loads into apps that use MediaPlayer. Objective-C hooks only.
// 1. Republish: MediaRemote lists apps that aren't Now Playing as paused and keeps that after
//    Mixer makes one Now Playing, until the app reports again. On a Darwin notification from
//    SpringBoard, re-send the app's own Now Playing info, with the elapsed time brought up to date.
// 2. PiP refresh: some apps (Plex) don't refresh their PiP buttons when a remote command changes
//    playback. When the reported rate changes, invalidate the playback state of the app's PiP controllers.
#import <UIKit/UIKit.h>
#import "../MXLog.h"
#import <MediaPlayer/MediaPlayer.h>
#import <AVKit/AVKit.h>
#import <notify.h>
#import <objc/message.h>

static NSHashTable *pips;
static NSNumber *lastRate;
static CFAbsoluteTime lastSetAt;
static BOOL republishing;
static BOOL stateSet; // a republish set playbackState; the app's next rate change hands it back
static NSString *logPath;
static int stateToken = -1;
static NSString *stateName;
static uint64_t publishedState;

// 3. Real state: MediaRemote won't take "playing" from an app that lost Now Playing, so publish the
//    app's own state (1 playing, 2 paused) on a Darwin channel Mixer in SpringBoard reads.
static void publishState(NSNumber *rate) {
    if (stateToken < 0 || !rate) return;
    uint64_t st = rate.doubleValue > 0 ? 1 : 2;
    if (st == publishedState) return;
    publishedState = st;
    notify_set_state(stateToken, st);
    notify_post(stateName.UTF8String);
}

static void hlog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap]; va_end(ap);
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("mixer.app", NULL); });
    NSDate *now = [NSDate date];
    dispatch_async(q, ^{
        static NSDateFormatter *df;
        if (!df) { df = [NSDateFormatter new]; df.dateFormat = @"HH:mm:ss.SSS"; }
        NSString *line = [NSString stringWithFormat:@"%@ %@", [df stringFromDate:now], s];
        mxLogAppend(logPath.UTF8String, line.UTF8String, 64 * 1024);
    });
}

// Debounced: the refresh runs once the rate has held for 0.6 s. Refreshing on every change fed a loop in
// YouTube (rate 1/0 every few ms while playing, a refresh between each flip).
static void refreshPiPs(void) {
    static volatile int gen;
    int mine = __sync_add_and_fetch(&gen, 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (mine != gen) return;
        NSArray *list;
        @synchronized(pips) { list = pips.allObjects; }
        for (id p in list) { // id: contentSource/invalidatePlaybackState are iOS 15+ (the helper also runs on 14)
            @try {
                if ([p respondsToSelector:@selector(contentSource)] && [p valueForKey:@"contentSource"] && [p respondsToSelector:@selector(invalidatePlaybackState)]) {
                    [p performSelector:@selector(invalidatePlaybackState)];
                    hlog(@"PiP state refreshed");
                }
            } @catch (...) {}
        }
    });
}

%hook AVPictureInPictureController
- (instancetype)initWithContentSource:(id)source {
    id r = %orig;
    @try { if (r) @synchronized(pips) { [pips addObject:r]; } } @catch (...) {}
    return r;
}
%end

// What the app's own remote commands allow, for Mixer's player: skip intervals (podcast apps show
// back 15 / forward 30 in place of previous / next) and whether it can be paused at all (live radio).
static BOOL commandLive(MPRemoteCommand *c) {
    if (!c.enabled) return NO;
    // a command nobody handles is enabled by default; count it only when the app added a target
    SEL has = NSSelectorFromString(@"hasTargets");
    if ([c respondsToSelector:has]) return ((BOOL (*)(id, SEL))objc_msgSend)(c, has);
    return YES;
}
static NSDictionary *commandInfo(void) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    @try {
        MPRemoteCommandCenter *cc = [MPRemoteCommandCenter sharedCommandCenter];
        {
            SEL has = NSSelectorFromString(@"hasTargets");
            NSMutableString *diag = [NSMutableString string];
            NSDictionary *all = @{@"play": cc.playCommand, @"pause": cc.pauseCommand, @"toggle": cc.togglePlayPauseCommand,
                                  @"stop": cc.stopCommand, @"next": cc.nextTrackCommand, @"prev": cc.previousTrackCommand,
                                  @"skipF": cc.skipForwardCommand, @"skipB": cc.skipBackwardCommand, @"seek": cc.changePlaybackPositionCommand};
            for (NSString *k in all) {
                MPRemoteCommand *c = all[k];
                [diag appendFormat:@"%@=%d/%d ", k, c.enabled, [c respondsToSelector:has] ? ((BOOL (*)(id, SEL))objc_msgSend)(c, has) : -1];
            }
            static NSString *lastDiag;
            if (![diag isEqualToString:lastDiag]) { lastDiag = [diag copy]; hlog(@"remote commands (enabled/targets): %@", diag); }
        }
        BOOL nextLive = NO; // the stock player shows skip buttons whenever the app offers them, even with next track on
        if (!nextLive && commandLive(cc.skipBackwardCommand)) d[@"skipBack"] = cc.skipBackwardCommand.preferredIntervals.firstObject ?: @15;
        if (!nextLive && commandLive(cc.skipForwardCommand)) d[@"skipForward"] = cc.skipForwardCommand.preferredIntervals.firstObject ?: @30;
        BOOL pause = commandLive(cc.pauseCommand) || commandLive(cc.togglePlayPauseCommand);
        BOOL stop = commandLive(cc.stopCommand);
        d[@"canPause"] = @(pause);
        d[@"canSeek"] = @(commandLive(cc.changePlaybackPositionCommand));
        if (!pause && stop) d[@"canStop"] = @YES;
    } @catch (...) {}
    return d;
}

%hook MPNowPlayingInfoCenter
- (void)setNowPlayingInfo:(NSDictionary *)info {
    %orig;
    @try {
        if (republishing || self != [MPNowPlayingInfoCenter defaultCenter]) return;
        // a jump in elapsed time (a seek or skip) is logged, for checking skip commands
        static double prevElapsed = -1; static CFAbsoluteTime prevAt;
        NSNumber *el = info[MPNowPlayingInfoPropertyElapsedPlaybackTime];
        if (el) {
            CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
            double predicted = prevElapsed + (lastRate.doubleValue > 0 ? (t - prevAt) * lastRate.doubleValue : 0);
            if (prevElapsed >= 0 && fabs(el.doubleValue - predicted) > 5) hlog(@"elapsed jumped %.0f -> %.0f", predicted, el.doubleValue);
            prevElapsed = el.doubleValue; prevAt = t;
        }
        lastSetAt = CFAbsoluteTimeGetCurrent();
        NSNumber *rate = info[MPNowPlayingInfoPropertyPlaybackRate];
        if (lastRate && rate && ![rate isEqualToNumber:lastRate]) refreshPiPs();
        publishState(rate);
        // clearing the info (ATC's stop) means nothing plays now: without this the last "playing" stayed
        if (!info.count) publishState(@0);
        NSString *title = info[MPMediaItemPropertyTitle];
        NSString *artist = info[MPMediaItemPropertyArtist];
        static NSString *lastMeta;
        NSDictionary *cmds = commandInfo();
        NSString *meta = [NSString stringWithFormat:@"%@|%@|%@", title, artist, cmds];
        // rewritten on a change, and every few minutes anyway: Mixer treats data older than 10 minutes as stale,
        // and one long episode kept the same title (Overcast lost its skip and seek info mid-episode)
        static CFAbsoluteTime lastWrite;
        BOOL changed = ![meta isEqualToString:lastMeta];
        if ((title.length || artist.length) && (changed || CFAbsoluteTimeGetCurrent() - lastWrite > 240)) {
            lastMeta = [meta copy];
            lastWrite = CFAbsoluteTimeGetCurrent();
            NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            NSMutableDictionary *m = [@{@"bundle": NSBundle.mainBundle.bundleIdentifier ?: @"",
                                @"title": title ?: @"", @"artist": artist ?: @"",
                                @"updated": @(NSDate.date.timeIntervalSince1970)} mutableCopy];
            [m addEntriesFromDictionary:cmds];
            if (changed) hlog(@"commands %@", cmds);
            NSString *path = [docs stringByAppendingPathComponent:@"mixer-meta.plist"];
            // off the caller's thread (often the app's main thread); serial, so the newest title lands last
            static dispatch_queue_t writeq;
            static dispatch_once_t once;
            dispatch_once(&once, ^{ writeq = dispatch_queue_create("com.goldenappleguy.mixer.app.meta", DISPATCH_QUEUE_SERIAL); });
            dispatch_async(writeq, ^{ @try { [m writeToFile:path atomically:YES]; } @catch (...) {} });
        }
        // After a republish set the state, the app's own next report hands it back once: unknown lets MediaRemote go by
        // the rate again. Setting the state to follow every rate change fed a loop in YouTube (it answers a state change
        // by changing its rate: play/pause every few ms after a press in the mixer).
        if (stateSet && rate && lastRate && ![rate isEqualToNumber:lastRate]) {
            stateSet = NO;
            self.playbackState = MPNowPlayingPlaybackStateUnknown;
            hlog(@"rate %@: state handed back", rate);
        }
        lastRate = rate;
    } @catch (...) {}
}
%end

static void republish(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            MPNowPlayingInfoCenter *c = [MPNowPlayingInfoCenter defaultCenter];
            NSDictionary *info = c.nowPlayingInfo;
            if (!info.count) { hlog(@"republish: no info"); return; }
            NSMutableDictionary *m = [info mutableCopy];
            double rate = [info[MPNowPlayingInfoPropertyPlaybackRate] doubleValue];
            NSNumber *elapsed = info[MPNowPlayingInfoPropertyElapsedPlaybackTime];
            if (elapsed && rate > 0 && lastSetAt > 0) {
                double now = elapsed.doubleValue + rate * (CFAbsoluteTimeGetCurrent() - lastSetAt);
                NSNumber *duration = info[MPMediaItemPropertyPlaybackDuration];
                if (duration.doubleValue > 0) now = MIN(now, duration.doubleValue);
                m[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(now);
            }
            republishing = YES;
            c.nowPlayingInfo = m;
            republishing = NO;
            // MediaRemote keeps "paused" for apps that weren't Now Playing; the explicit state reaches it.
            c.playbackState = rate > 0 ? MPNowPlayingPlaybackStatePlaying : MPNowPlayingPlaybackStatePaused;
            stateSet = YES;
            lastSetAt = CFAbsoluteTimeGetCurrent();
            hlog(@"republished rate=%@ state=%lu elapsed %@ -> %@", info[MPNowPlayingInfoPropertyPlaybackRate], (unsigned long)c.playbackState, elapsed, m[MPNowPlayingInfoPropertyElapsedPlaybackTime]);
        } @catch (...) { republishing = NO; }
    });
}

%ctor {
    @autoreleasepool {
        NSString *bundle = NSBundle.mainBundle.bundleIdentifier;
        if (!bundle || [bundle isEqualToString:@"com.apple.springboard"] || ![NSBundle.mainBundle.bundlePath hasSuffix:@".app"]) return;
        // the log goes in the app's Caches, which the Files app never shows; earlier builds used Documents
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        if (!caches) return;
        if (docs) [NSFileManager.defaultManager removeItemAtPath:[docs stringByAppendingPathComponent:@"mixer-app.log"] error:nil];
        logPath = [caches stringByAppendingPathComponent:@"mixer-app.log"];
        pips = [NSHashTable weakObjectsHashTable];
        %init;
        stateName = [@"com.goldenappleguy.mixer.state." stringByAppendingString:bundle];
        notify_register_check(stateName.UTF8String, &stateToken);
        notify_set_state(stateToken, 0); // unknown until the app reports
        notify_post(stateName.UTF8String);
        int token;
        NSString *name = [@"com.goldenappleguy.mixer.republish." stringByAppendingString:bundle];
        notify_register_dispatch(name.UTF8String, &token, dispatch_get_main_queue(), ^(int t) { republish(); });
        hlog(@"loaded in %@", bundle);
    }
}
