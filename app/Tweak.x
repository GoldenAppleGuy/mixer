// Mixer app helper (iOS 17.0). Loads into apps that use MediaPlayer. Objective-C hooks only.
// 1. Republish: MediaRemote lists apps that aren't Now Playing as paused and keeps that after
//    Mixer makes one Now Playing, until the app reports again. On a Darwin notification from
//    SpringBoard, re-send the app's own Now Playing info, with the elapsed time brought up to date.
// 2. PiP refresh: some apps (Plex) don't refresh their PiP buttons when a remote command changes
//    playback. When the reported rate changes, invalidate the playback state of the app's PiP controllers.
#import <UIKit/UIKit.h>
#import "../MXLog.h"
#import "../MXBattery.h"
#import <MediaPlayer/MediaPlayer.h>
#import <AVKit/AVKit.h>
#import <notify.h>
#import <dlfcn.h>
#import <objc/message.h>

@interface NSObject (MSRouting)
+ (id)_currentDeviceRoutingSymbolName;
+ (id)_currentDeviceRoutingSymbolImage;
@end

static NSHashTable *pips;
static _Thread_local int msRealRoutes; // >0: the route hooks below answer as iOS would (Mixer's menu reads the real name)
static int speakerToken = -1; // SpringBoard's state: 1 while Mixer plays this app on the iPhone Speaker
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

// 4. Headphones removed: iOS tells the app its old output is gone, and apps pause then (Apple's guideline). An app
//    Mixer plays on the iPhone Speaker never used the headphones, so that news is wrong for it: it isn't passed on.
//    iOS 17 also interrupts the app when its output disconnects (route-disconnected reason), which stops
//    its audio; an app on the Speaker asks not to be, through the session's own iOS 17 preference.
static BOOL msOnSpeaker(void) {
    uint64_t on = 0;
    if (speakerToken >= 0) notify_get_state(speakerToken, &on);
    return on == 1;
}
// Only an app on the Speaker is changed, and only once: its own setting is kept and put back when it leaves the
// Speaker. Other apps' sessions are never touched (not even created).
static void msApplyRoutePreference(NSString *why) {
    static BOOL changed;   // this part turned the interruption off
    static BOOL appValue;  // the app's own setting before that
    BOOL want = msOnSpeaker();
    if (want == changed) return;
    AVAudioSession *as = [AVAudioSession sharedInstance];
    SEL set = NSSelectorFromString(@"setPrefersInterruptionOnRouteDisconnect:error:");
    SEL get = NSSelectorFromString(@"prefersInterruptionOnRouteDisconnect");
    if (![as respondsToSelector:set] || ![as respondsToSelector:get]) return;
    if (want) appValue = ((BOOL (*)(id, SEL))objc_msgSend)(as, get);
    BOOL value = want ? NO : appValue;
    NSError *err = nil;
    BOOL ok = ((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(as, set, value, &err);
    if (ok) changed = want;
    hlog(@"interrupt on route disconnect %@ (%@)%@", value ? @"on" : @"off", why, ok ? @"" : [@": failed " stringByAppendingString:err.localizedDescription ?: @""]);
}
static void msFetchPhoneRoute(void); // section 7
static void msRefreshOutputMenu(void);
static BOOL msOutputsReady(void);
static BOOL msDropRouteChange(NSString *name, NSDictionary *info) {
    if (![name isEqualToString:AVAudioSessionRouteChangeNotification]) return NO;
    msApplyRoutePreference(@"route change");
    NSUInteger reason = [info[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
    // a new device or one gone (not a category or override change): an open output menu shows it
    BOOL outputsChanged = reason == AVAudioSessionRouteChangeReasonNewDeviceAvailable || reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable;
    dispatch_async(dispatch_get_main_queue(), ^{
        msFetchPhoneRoute();
        if (outputsChanged) msRefreshOutputMenu();
    });
    BOOL drop = reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable && msOnSpeaker();
    hlog(@"route change reason %lu%@", (unsigned long)reason, drop ? @": not passed on (the app plays on the iPhone Speaker)" : @"");
    return drop;
}
static NSDictionary *msSpeakerVolumeInfo(NSString *name, NSDictionary *info);
%hook NSNotificationCenter
- (void)postNotification:(NSNotification *)n {
    if (msDropRouteChange(n.name, n.userInfo)) return;
    NSDictionary *vi = msSpeakerVolumeInfo(n.name, n.userInfo);
    if (vi != n.userInfo) n = [NSNotification notificationWithName:n.name object:n.object userInfo:vi];
    %orig(n);
}
- (void)postNotificationName:(NSNotificationName)name object:(id)object userInfo:(NSDictionary *)info {
    if (msDropRouteChange(name, info)) return;
    info = msSpeakerVolumeInfo(name, info);
    %orig(name, object, info);
}
%end

// 5. Volume sliders in the app (MPVolumeView and others built on MPVolumeController) set the system volume, which
//    is the route's (AirPods). While Mixer plays the app on the iPhone Speaker they show and set the Speaker's own
//    volume instead: notify state SPKVOL, the one the Output Volume module and Mixer's audio part use (SpringBoard
//    saves it).
#define SPKVOL "com.goldenappleguy.mixer.speaker.volume" // state: volume 0-1000, plus 1 (0 = never set = full)
static int spkVolToken = -1;
static NSHashTable *volumeControllers; // main thread
static float msSpeakerVolume(void) {
    uint64_t v = 0;
    if (spkVolToken < 0) notify_register_check(SPKVOL, &spkVolToken);
    if (spkVolToken >= 0) notify_get_state(spkVolToken, &v);
    return v ? MIN((v - 1) / 1000.0f, 1.0f) : 1.0f;
}
static void msTellVolumeControllers(void) {
    float v = msOnSpeaker() ? msSpeakerVolume() : -1;
    // every kind of slider hears the level of the output the app now plays on, in both directions: the system's
    // volume notice, and a change of the session's outputVolume for apps that observe it (Plexamp's own slider)
    AVAudioSession *session = AVAudioSession.sharedInstance;
    float now = v >= 0 ? v : session.outputVolume; // the phone's output's level (the hook returns it off the speaker)
    [[NSNotificationCenter defaultCenter] postNotificationName:@"AVSystemController_SystemVolumeDidChangeNotification" object:nil
        userInfo:@{@"AVSystemController_AudioVolumeNotificationParameter": @(now), @"AVSystemController_AudioVolumeChangeReasonNotificationParameter": @"ExplicitVolumeChange"}];
    @try {
        [session willChangeValueForKey:@"outputVolume"];
        [session didChangeValueForKey:@"outputVolume"];
    } @catch (...) {}
    for (id c in volumeControllers.allObjects) {
        @try {
            float shown = v >= 0 ? v : [[c valueForKey:@"volumeValue"] floatValue];
            id d = [c valueForKey:@"delegate"];
            // iOS 17 and later: the slider has only the form with the HUD flag; iOS 15-16: only the short one
            SEL withHUD = @selector(volumeController:volumeValueDidChange:silenceVolumeHUD:);
            if ([d respondsToSelector:withHUD])
                ((void (*)(id, SEL, id, float, BOOL))objc_msgSend)(d, withHUD, c, shown, YES);
            else if ([d respondsToSelector:@selector(volumeController:volumeValueDidChange:)])
                ((void (*)(id, SEL, id, float))objc_msgSend)(d, @selector(volumeController:volumeValueDidChange:), c, shown);
        } @catch (...) {}
    }
}
static void msSetSpeakerVolume(float v) {
    v = MIN(MAX(v, 0), 1);
    if (spkVolToken < 0) notify_register_check(SPKVOL, &spkVolToken);
    if (spkVolToken < 0) return;
    notify_set_state(spkVolToken, (uint64_t)lroundf(v * 1000) + 1);
    notify_post(SPKVOL);
    hlog(@"volume slider: Speaker volume %.0f%%", v * 100);
}
static void msNoteVolumeController(id c) {
    if (NSThread.isMainThread) [volumeControllers addObject:c];
    else dispatch_async(dispatch_get_main_queue(), ^{ [volumeControllers addObject:c]; });
}
%hook MPVolumeController
- (float)volumeValue {
    msNoteVolumeController(self);
    return msOnSpeaker() ? msSpeakerVolume() : %orig;
}
- (void)setVolumeValue:(float)v {
    msNoteVolumeController(self);
    if (msOnSpeaker()) msSetSpeakerVolume(v);
    else %orig;
}
- (void)setVolume:(float)v withNotificationDelay:(float)delay {
    msNoteVolumeController(self);
    if (msOnSpeaker()) msSetSpeakerVolume(v);
    else %orig;
}
- (void)setVolume:(float)v withNoticationDelay:(float)delay {
    msNoteVolumeController(self);
    if (msOnSpeaker()) msSetSpeakerVolume(v);
    else %orig;
}
- (void)adjustVolumeValue:(float)delta {
    if (msOnSpeaker()) msSetSpeakerVolume(msSpeakerVolume() + delta);
    else %orig;
}
%end
// the system volume moving (AirPods, buttons) is news for the slider only when the app follows the phone's output
// (iOS 17.0, 18.6 and 26 have only this form of the delegate method on the slider)
%hook MPVolumeSlider
- (void)volumeController:(id)c volumeValueDidChange:(float)v silenceVolumeHUD:(BOOL)hud {
    float shown = msOnSpeaker() ? msSpeakerVolume() : v;
    %orig(c, shown, hud);
}
%end
// apps that show the volume from the session (outputVolume) and the system's volume notice
%hook AVAudioSession
- (float)outputVolume {
    float v = %orig;
    return msOnSpeaker() ? msSpeakerVolume() : v;
}
%end
// The system's volume notice: apps observe it by its literal name; the exported constant is checked too.
static BOOL msIsVolumeNotice(NSString *name) {
    static NSString *exported;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *const *p = (NSString *const *)dlsym(RTLD_DEFAULT, "AVSystemController_SystemVolumeDidChangeNotification");
        exported = p ? *p : nil;
    });
    return [name isEqualToString:@"AVSystemController_SystemVolumeDidChangeNotification"] || (exported && [name isEqualToString:exported]);
}
static NSDictionary *msSpeakerVolumeInfo(NSString *name, NSDictionary *info) {
    if (!msIsVolumeNotice(name) || !msOnSpeaker()) return info;
    NSMutableDictionary *m = [info mutableCopy] ?: [NSMutableDictionary dictionary];
    m[@"AVSystemController_AudioVolumeNotificationParameter"] = @(msSpeakerVolume());
    return m;
}

// 6. The app's own output button and label (MPRouteButton, MPRouteLabel: Music's Now Playing page and others) show
//    the phone's output, which is the headphones. While Mixer plays the app on the iPhone Speaker they show the
//    iPhone instead: the routes the app sees say they are the device's own, named for it, and the icon is the
//    device's. Mixer's card (section 7) reads the real route past these hooks (msRealRoutes); iOS's own picker
//    runs outside the app, so it lists the real outputs too.
%hook MPAVRoute
- (BOOL)isDeviceRoute {
    if (!msRealRoutes && msOnSpeaker()) return YES;
    return %orig;
}
- (id)routeName {
    if (!msRealRoutes && msOnSpeaker()) return UIDevice.currentDevice.model;
    return %orig;
}
- (id)routeNames {
    if (!msRealRoutes && msOnSpeaker()) return @[UIDevice.currentDevice.model];
    return %orig;
}
%end
%hook MPAVEndpointRoute
- (BOOL)isDeviceRoute {
    if (!msRealRoutes && msOnSpeaker()) return YES;
    return %orig;
}
- (id)routeName {
    if (!msRealRoutes && msOnSpeaker()) return UIDevice.currentDevice.model;
    return %orig;
}
- (id)routeNames {
    if (!msRealRoutes && msOnSpeaker()) return @[UIDevice.currentDevice.model];
    return %orig;
}
%end
%hook MPAVOutputDeviceRoute
- (BOOL)isDeviceRoute {
    if (!msRealRoutes && msOnSpeaker()) return YES;
    return %orig;
}
- (id)routeName {
    if (!msRealRoutes && msOnSpeaker()) return UIDevice.currentDevice.model;
    return %orig;
}
%end
%hook MPAVRoutingController
+ (id)_symbolNameForRoute:(id)route {
    if (msOnSpeaker() && [self respondsToSelector:@selector(_currentDeviceRoutingSymbolName)]) return [self _currentDeviceRoutingSymbolName];
    return %orig;
}
+ (id)_symbolNameForRoutes:(id)routes {
    if (msOnSpeaker() && [self respondsToSelector:@selector(_currentDeviceRoutingSymbolName)]) return [self _currentDeviceRoutingSymbolName];
    return %orig;
}
+ (id)_symbolImageForRoute:(id)route {
    if (msOnSpeaker() && [self respondsToSelector:@selector(_currentDeviceRoutingSymbolImage)]) return [self _currentDeviceRoutingSymbolImage];
    return %orig;
}
+ (id)_symbolImageForRoutes:(id)routes {
    if (msOnSpeaker() && [self respondsToSelector:@selector(_currentDeviceRoutingSymbolImage)]) return [self _currentDeviceRoutingSymbolImage];
    return %orig;
}
%end
// the app's output buttons and labels, kept (weakly) so a Speaker change redraws them at once: apps such as Music
// ask for the route again only when playback changes, and the route object they hold is the same one. Main thread.
static NSHashTable *msRouteViews;
static void msNoteRouteView(id v) {
    if (!NSThread.isMainThread) return;
    if (!msRouteViews) msRouteViews = [NSHashTable weakObjectsHashTable];
    [msRouteViews addObject:v];
}
// a label still shown names the iPhone, not the headphones
%hook MPRouteLabel
- (id)_formattedRouteName {
    if (!msRealRoutes && msOnSpeaker()) return UIDevice.currentDevice.model;
    return %orig;
}
- (void)setRoute:(id)route {
    msNoteRouteView(self);
    %orig;
}
%end
%hook MPRouteButton
- (void)setRoute:(id)route {
    msNoteRouteView(self);
    %orig;
}
%end
// the Speaker setting changed: the app's output buttons and labels look again
static void msRefreshRouteViews(void) {
    for (NSString *n in @[@"MPAVRoutingControllerActiveSystemRouteDidChangeNotification", @"MPAVRouteDidChangeNotification"])
        [[NSNotificationCenter defaultCenter] postNotificationName:n object:nil];
    for (UIView *v in msRouteViews.allObjects) {
        @try {
            // the same route set again, so each view works out its name and icon anew
            id route = [v respondsToSelector:@selector(route)] ? [v performSelector:@selector(route)] : nil;
            if (route && [v respondsToSelector:@selector(setRoute:)]) {
                [v performSelector:@selector(setRoute:) withObject:nil];
                [v performSelector:@selector(setRoute:) withObject:route];
            }
            SEL label = NSSelectorFromString(@"_updateRouteLabel"), icon = NSSelectorFromString(@"_updateAccessoryIcon");
            if ([v respondsToSelector:label]) ((void (*)(id, SEL))objc_msgSend)(v, label);
            if ([v respondsToSelector:icon]) ((void (*)(id, SEL))objc_msgSend)(v, icon);
            [v invalidateIntrinsicContentSize];
            [v setNeedsLayout];
            [v.superview setNeedsLayout]; // a new name or icon width: the app lays the button out again
        } @catch (NSException *e) {}
    }
    hlog(@"output views redrawn: %lu", (unsigned long)msRouteViews.count);
}

// 7. The output picker an app opens (its AirPlay button: Music, AVRoutePickerView, MPVolumeView, web video all go
//    through MPMediaControls) picks for the whole phone. With per-app output working, Mixer's card comes first: a
//    short list sliding up from the bottom (public UIKit only: a table in a sheet) with the phone's output, iPhone
//    Speaker (for this app alone), and Other Outputs, which opens iOS's picker. The list follows the outputs while it
//    is open. With the phone on its own speaker anyway there is nothing to choose between, and iOS's picker opens.
@interface MPMediaControls : NSObject
@property (nonatomic, retain) UIView *sourceView;
@property (nonatomic, copy) id dismissHandler;
@property (nonatomic, copy) id dismissHandlerWithReason;
- (void)present;
@end
@interface NSObject (MSActiveRoute)
+ (void)getActiveRouteWithTimeout:(double)timeout completion:(void (^)(id route))completion;
@end
static __weak MPMediaControls *msPickerPassThrough; // Other Outputs: this one goes to iOS's picker
static void msRefreshOutputMenu(void);
static BOOL msOutputsReady(void) {
    static int tok = -1;
    if (tok == -1 && notify_register_check("com.goldenappleguy.mixer.outputs.ready", &tok) != NOTIFY_STATUS_OK) { tok = -1; return NO; }
    uint64_t v = 0;
    notify_get_state(tok, &v);
    return v == 1;
}
static void msPickOutput(BOOL speaker) {
    static int tok = -1;
    if (tok == -1 && notify_register_check("com.goldenappleguy.mixer/appoutput", &tok) != NOTIFY_STATUS_OK) { tok = -1; return; }
    notify_set_state(tok, ((uint64_t)getpid() << 1) | (speaker ? 1 : 0));
    notify_post("com.goldenappleguy.mixer/appoutput");
    hlog(@"output menu: %@", speaker ? @"iPhone Speaker" : @"phone output");
}
// The phone's output. While the app is on the Speaker its own session reads the speaker, so it is asked of
// MediaRemote (the active route: what iOS's picker shows) and kept. Main thread.
static NSString *msPhoneRouteName; // nil: this device, or not known yet
static BOOL msPhoneRouteKnown;
static void msFetchPhoneRoute(void) {
    if (!msOutputsReady()) return; // no menu without per-app output: nothing to ask
    Class c = NSClassFromString(@"MPAVRoutingController");
    if (![c respondsToSelector:@selector(getActiveRouteWithTimeout:completion:)]) return;
    [c getActiveRouteWithTimeout:2.0 completion:^(id route) {
        NSString *name = nil;
        BOOL ok = route != nil;
        msRealRoutes++;
        NSString *detail = nil;
        @try {
            // The active route is often the iPhone's own (the local endpoint, isDeviceRoute YES) while it plays on
            // headphones: its name and names list are then the headphones' (what iOS's route label shows). Any name
            // there that isn't the phone's own is the phone's output.
            BOOL device = [route respondsToSelector:@selector(isDeviceRoute)] && ((BOOL (*)(id, SEL))objc_msgSend)(route, @selector(isDeviceRoute));
            id n = [route respondsToSelector:@selector(routeName)] ? [route performSelector:@selector(routeName)] : nil;
            id list = [route respondsToSelector:@selector(routeNames)] ? [route performSelector:@selector(routeNames)] : nil;
            NSString *own = UIDevice.currentDevice.name;
            if ([list isKindOfClass:NSArray.class]) for (id x in list) {
                if (![x isKindOfClass:NSString.class] || ![x length]) continue;
                if ([x isEqualToString:own] || [x isEqualToString:UIDevice.currentDevice.model]) continue;
                name = x;
                break;
            }
            // the iPhone's own route (the local endpoint) carries the name of the output it plays on: AirPods, not
            // the phone, so its name counts unless it is the phone's own
            if (!name && [n isKindOfClass:NSString.class] && [n length] && (!device || !([n isEqualToString:own] || [n isEqualToString:UIDevice.currentDevice.model]))) name = n;
            detail = [NSString stringWithFormat:@"%@ device %d name %@ names %@", NSStringFromClass([route class]), device, n, [list isKindOfClass:NSArray.class] ? [list componentsJoinedByString:@" | "] : list];
        } @catch (NSException *e) { ok = NO; }
        msRealRoutes--;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!ok) return;
            BOOL changed = !msPhoneRouteKnown || !(name == msPhoneRouteName || [name isEqualToString:msPhoneRouteName]);
            msPhoneRouteName = name;
            msPhoneRouteKnown = YES;
            if (!changed) return;
            hlog(@"phone output: %@ (%@)", name ?: @"this device", detail);
            msRefreshOutputMenu();
        });
    }];
}
static BOOL msPortIsBuiltIn(AVAudioSessionPortDescription *p) {
    return !p || [p.portType isEqualToString:AVAudioSessionPortBuiltInSpeaker] || [p.portType isEqualToString:AVAudioSessionPortBuiltInReceiver];
}
static NSString *msNameSymbol(NSString *name, NSString *portType) {
    NSString *n = name.lowercaseString ?: @"";
    if ([portType isEqualToString:AVAudioSessionPortAirPlay]) return @"airplayaudio";
    if ([n containsString:@"airpods max"]) return @"airpodsmax";
    if ([n containsString:@"airpods pro"]) return @"airpodspro";
    if ([n containsString:@"airpods"]) return @"airpods";
    if ([n containsString:@"homepod"]) return @"homepod.fill";
    if ([portType isEqualToString:AVAudioSessionPortCarAudio]) return @"car.fill";
    return @"headphones";
}
// where the phone plays: its name and symbol, and whether that is the iPhone itself
static void msPhoneOutput(NSString **name, NSString **symbol, BOOL *builtIn) {
    AVAudioSessionPortDescription *port = AVAudioSession.sharedInstance.currentRoute.outputs.firstObject;
    if (!msPortIsBuiltIn(port)) { // the session sees it (the app follows the phone's output)
        *name = port.portName;
        *symbol = msNameSymbol(port.portName, port.portType);
        *builtIn = NO;
    } else if (msPhoneRouteName) {
        *name = msPhoneRouteName;
        *symbol = msNameSymbol(msPhoneRouteName, nil);
        *builtIn = NO;
    } else if (!msOnSpeaker()) { // the phone itself (an app on the Speaker can't tell: both choices stay)
        *name = UIDevice.currentDevice.model;
        *symbol = @"iphone.gen3";
        *builtIn = YES;
    } else { // on the Speaker, the phone's output not named (filled in when it is)
        *name = @"Phone Output";
        *symbol = @"airplayaudio";
        *builtIn = NO;
    }
}
static void msPickerClosed(MPMediaControls *mc) {
    // the app was told a picker opened: it hears it closed (Music won't open another while it thinks one is up)
    @try {
        void (^plain)(void) = [mc respondsToSelector:@selector(dismissHandler)] ? mc.dismissHandler : nil;
        void (^withReason)(unsigned long long) = [mc respondsToSelector:@selector(dismissHandlerWithReason)] ? mc.dismissHandlerWithReason : nil;
        if (withReason) withReason(0);
        if (plain) plain();
    } @catch (NSException *e) {}
}
// the card: one row per choice, rebuilt from the current state each time it reloads
@interface MSOutputCard : UITableViewController
@property (nonatomic, weak) MPMediaControls *picker;
@property (nonatomic) BOOL handedOver; // Other Outputs: iOS's picker takes over (the app hears from it)
@property (nonatomic, copy) NSArray<NSDictionary *> *rows; // section 0: outputs; section 1: Other Outputs
@end
static __weak MSOutputCard *msOpenCard;
@implementation MSOutputCard
- (void)viewDidLoad {
    [super viewDidLoad];
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 100, 52)];
    title.text = @"Output";
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textAlignment = NSTextAlignmentCenter;
    self.tableView.tableHeaderView = title;
    [self reload];
}
- (void)reload {
    NSString *name = nil, *symbol = nil;
    BOOL builtIn = NO;
    msPhoneOutput(&name, &symbol, &builtIn);
    BOOL speaker = msOnSpeaker();
    NSMutableArray *rows = [NSMutableArray array];
    NSMutableDictionary *phone = [@{@"id": @"phone", @"title": name ?: @"Phone Output", @"symbol": symbol ?: @"airplayaudio", @"on": @(!(speaker && !builtIn))} mutableCopy];
    if (name && ![name isEqualToString:@"Phone Output"]) { // not the same words twice
        static int batteryTok = -1;
        if (batteryTok == -1 && notify_register_check(MXBATTERYNOTE, &batteryTok) != NOTIFY_STATUS_OK) batteryTok = -1;
        uint64_t b = 0;
        if (batteryTok != -1 && !builtIn) notify_get_state(batteryTok, &b);
        NSString *levels = mxBatteryText(b);
        phone[@"subtitle"] = levels ? [@"Phone Output  ·  " stringByAppendingString:levels] : @"Phone Output";
    }
    [rows addObject:phone];
    if (!builtIn) [rows addObject:@{@"id": @"speaker", @"title": @"iPhone Speaker", @"symbol": @"iphone.gen3", @"on": @(speaker)}];
    self.rows = rows;
    if (self.isViewLoaded) [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 2; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section { return section == 0 ? (NSInteger)self.rows.count : 1; }
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    NSDictionary *row = ip.section == 0 ? self.rows[ip.row] : @{@"title": @"Other Outputs", @"symbol": @"airplayaudio"};
    cell.textLabel.text = row[@"title"];
    cell.detailTextLabel.text = row[@"subtitle"];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.imageView.image = [UIImage systemImageNamed:row[@"symbol"]] ?: [UIImage systemImageNamed:@"airplayaudio"];
    cell.imageView.tintColor = UIColor.labelColor;
    cell.accessoryType = [row[@"on"] boolValue] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    if (ip.section == 1) cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.section == 1) {
        MPMediaControls *mc = self.picker;
        self.handedOver = mc != nil;
        [self dismissViewControllerAnimated:YES completion:^{
            if (!mc) return;
            msPickerPassThrough = mc;
            [mc present];
        }];
        return;
    }
    NSString *which = self.rows[ip.row][@"id"];
    BOOL speaker = [which isEqualToString:@"speaker"];
    if (speaker != msOnSpeaker()) msPickOutput(speaker);
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (!self.isBeingDismissed && self.presentingViewController) return; // covered, not closed
    if (msOpenCard == self) msOpenCard = nil;
    if (!self.handedOver) msPickerClosed(self.picker);
}
@end
// the outputs changed while the card is open: it shows them as they are now
static void msRefreshOutputMenu(void) {
    [msOpenCard reload];
}
static UIViewController *msTopController(UIView *source) {
    UIWindow *w = source.window;
    if (!w) for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        if (![sc isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *x in ((UIWindowScene *)sc).windows) if (x.isKeyWindow) { w = x; break; }
        if (w) break;
    }
    UIViewController *vc = w.rootViewController;
    while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) vc = vc.presentedViewController;
    return vc;
}
%hook MPMediaControls
- (void)present {
    if (msPickerPassThrough == self) {
        msPickerPassThrough = nil;
        %orig;
        return;
    }
    // nothing to choose between: the phone plays on its own speaker and so does this app
    AVAudioSessionPortDescription *port = AVAudioSession.sharedInstance.currentRoute.outputs.firstObject;
    UIView *source = [self respondsToSelector:@selector(sourceView)] ? self.sourceView : nil;
    UIViewController *top = NSThread.isMainThread ? msTopController(source) : nil;
    BOOL sheets = NO;
    if (@available(iOS 15.0, *)) sheets = YES;
    if (!top || !sheets || msOpenCard || !msOutputsReady() || (!msOnSpeaker() && msPortIsBuiltIn(port))) {
        %orig;
        return;
    }
    MSOutputCard *card = [[MSOutputCard alloc] initWithStyle:UITableViewStyleInsetGrouped];
    card.picker = self;
    [card reload];
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sheet = card.sheetPresentationController;
        sheet.prefersGrabberVisible = YES;
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent];
        if (@available(iOS 16.0, *)) {
            // just tall enough for the list: title, up to two outputs, Other Outputs
            sheet.detents = @[[UISheetPresentationControllerDetent customDetentWithIdentifier:@"mixer.output" resolver:^CGFloat(id<UISheetPresentationControllerDetentResolutionContext> ctx) {
                return MIN(330, ctx.maximumDetentValue);
            }]];
        }
    }
    msOpenCard = card;
    msFetchPhoneRoute(); // fills in or corrects the phone's output while the card is open
    hlog(@"output card shown in place of iOS's picker (%@)", msOnSpeaker() ? @"on the iPhone Speaker" : port.portName ?: @"phone output");
    [top presentViewController:card animated:YES completion:nil];
}
%end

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
        NSString *spk = [@"com.goldenappleguy.mixer.speaker." stringByAppendingString:bundle];
        notify_register_check(spk.UTF8String, &speakerToken);
        int spkWatch;
        notify_register_dispatch(spk.UTF8String, &spkWatch, dispatch_get_main_queue(), ^(int t) { msApplyRoutePreference(@"Speaker setting"); msTellVolumeControllers(); msRefreshRouteViews(); msFetchPhoneRoute(); msRefreshOutputMenu(); });
        volumeControllers = [NSHashTable weakObjectsHashTable];
        int volWatch;
        notify_register_dispatch(SPKVOL, &volWatch, dispatch_get_main_queue(), ^(int t) { if (msOnSpeaker()) msTellVolumeControllers(); });
        dispatch_async(dispatch_get_main_queue(), ^{ msApplyRoutePreference(@"launch"); msFetchPhoneRoute(); });
        int batteryWatch; // the headphones' battery levels changed: an open output card shows the new ones
        notify_register_dispatch(MXBATTERYNOTE, &batteryWatch, dispatch_get_main_queue(), ^(int t) { msRefreshOutputMenu(); });
        int token;
        NSString *name = [@"com.goldenappleguy.mixer.republish." stringByAppendingString:bundle];
        notify_register_dispatch(name.UTF8String, &token, dispatch_get_main_queue(), ^(int t) { republish(); });
        hlog(@"loaded in %@", bundle);
    }
}
