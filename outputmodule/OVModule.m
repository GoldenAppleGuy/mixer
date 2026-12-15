#import <objc/message.h>
// Output Volume: a Control Center slider that looks like the stock volume slider and sets the volume of
// one output. Long-press lists the outputs. Phone Speaker sets the speaker gain in Mixer's audiomxd part
// (notify state "...speaker.volume" = volume 0-1000 plus 1); the route output is the system volume.
// The speaker's level can be set whether or not anything plays there yet.
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <ControlCenterUIKit/CCUIContentModule-Protocol.h>
#import <ControlCenterUIKit/CCUIContentModuleContentViewController-Protocol.h>
#import <notify.h>
#import <dlfcn.h>

#define SPKVOL "com.goldenappleguy.mixer.speaker.volume"
#define SPKACTIVE "com.goldenappleguy.mixer.speaker.active"
#define OVCHANGED "com.goldenappleguy.mixer.outputvolume.changed" // any of our sliders moved
#define SUITE @"com.goldenappleguy.mixer.outputvolume"
// Built three times: OVPIN 0 = switchable (long-press list), 1 = pinned to the iPhone speaker, 2 = pinned to the route.
#ifndef OVPIN
#define OVPIN 0
#endif
#if OVPIN == 1
#define OVViewController OVSpeakerViewController
#define OVModule OVSpeakerModule
#define OVHeadphones OVSpeakerHeadphones
#elif OVPIN == 2
#define OVViewController OVRouteViewController
#define OVModule OVRouteModule
#define OVHeadphones OVRouteHeadphones
#endif

@interface CCUIBaseSliderView : UIControl
@property (nonatomic) float value;
- (void)setValue:(float)v animated:(BOOL)animated;
- (void)setGlyphImage:(UIImage *)image;
- (BOOL)isEditingValue;
- (void)setInteractiveWhenUnexpanded:(BOOL)b;
@end
@interface CCUIContinuousSliderView : CCUIBaseSliderView
- (void)setContinuousSliderCornerRadius:(CGFloat)r;
@end
// iOS 14-16 sliders have neither isEditingValue nor setValue:animated: (iOS 17 added both): calling them there
// throws and takes SpringBoard down with it
static BOOL OVSliderEditing(CCUIBaseSliderView *s) {
    return [s respondsToSelector:@selector(isEditingValue)] ? [s isEditingValue] : s.isTracking;
}
static void OVSliderSet(CCUIBaseSliderView *s, float v, BOOL animated) {
    if ([s respondsToSelector:@selector(setValue:animated:)]) [s setValue:v animated:animated];
    else s.value = v;
}
@interface AVSystemController : NSObject
+ (instancetype)sharedAVSystemController;
- (BOOL)getActiveCategoryVolume:(float *)v andName:(NSString **)name;
- (BOOL)setActiveCategoryVolumeTo:(float)v;
- (BOOL)setAttribute:(id)a forKey:(NSString *)k error:(NSError **)e;
@end

// MediaPlayer's volume controller: what the stock slider uses. Follows the picked route, AirPlay included.
@interface MPVolumeController : NSObject
@property (nonatomic, weak) id delegate;
- (float)volumeValue;
- (float)setVolumeValue:(float)v;
- (NSString *)volumeControlLabel;
- (void)updateVolumeValue;
@end
static NSString *const kSysVolNote = @"AVSystemController_SystemVolumeDidChangeNotification";

// ---- headphone controls (expanded view) ----
// Apple's own controllers behind the stock volume module's buttons (MediaControls, iOS 17, 18 and 26): listening mode,
// Conversation Awareness and Spatial Audio for the connected headphones, plus the route's battery levels. Everything is
// looked up by name; a missing class or method just hides that control.
#define OVHPNOTE @"com.goldenappleguy.mixer.outputvolume.headphones"
static id OVSend(id o, NSString *name) {
    SEL s = NSSelectorFromString(name);
    return [o respondsToSelector:s] ? ((id (*)(id, SEL))objc_msgSend)(o, s) : nil;
}
static BOOL OVSendBool(id o, NSString *name) {
    SEL s = NSSelectorFromString(name);
    return [o respondsToSelector:s] ? ((BOOL (*)(id, SEL))objc_msgSend)(o, s) : NO;
}
static NSString *OVLoc(NSString *key, NSString *english) {
    NSBundle *b = [NSBundle bundleWithIdentifier:@"com.apple.MediaControls"];
    NSString *v = b ? [b localizedStringForKey:key value:@"\x01" table:@"MediaControls"] : nil;
    return (v.length && ![v isEqualToString:@"\x01"] && ![v isEqualToString:key]) ? v : english;
}

@interface OVHeadphones : NSObject
@property (nonatomic, strong) id controller; // MRUAudioModuleController
+ (instancetype)shared;
@end
@implementation OVHeadphones
+ (instancetype)shared {
    static OVHeadphones *h; static dispatch_once_t once;
    dispatch_once(&once, ^{
        h = [OVHeadphones new];
        dlopen("/System/Library/PrivateFrameworks/MediaControls.framework/MediaControls", RTLD_LAZY);
        Class c = NSClassFromString(@"MRUAudioModuleController");
        if (c && NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 17) {
            @try {
                h.controller = [c new];
                SEL add = NSSelectorFromString(@"addObserver:");
                if ([h.controller respondsToSelector:add]) ((void (*)(id, SEL, id))objc_msgSend)(h.controller, add, h);
            } @catch (NSException *e) { h.controller = nil; }
        }
    });
    return h;
}
- (void)changed { dispatch_async(dispatch_get_main_queue(), ^{ [NSNotificationCenter.defaultCenter postNotificationName:OVHPNOTE object:nil]; }); }
// MRUAudioModuleControllerObserver (all optional)
- (void)audioModuleController:(id)a listeningModeController:(id)l didChangePrimaryListeningMode:(id)m { [self changed]; }
- (void)audioModuleController:(id)a listeningModeController:(id)l didChangeAvailablePrimaryListeningMode:(id)m { [self changed]; }
- (void)audioModuleController:(id)a conversationAwarenessController:(id)c didChangeConversationAwarenessEnabled:(BOOL)e { [self changed]; }
- (void)audioModuleController:(id)a conversationAwarenessController:(id)c didChangeConversationAwarenessSupported:(BOOL)e { [self changed]; }
- (void)audioModuleController:(id)a spatialAudioController:(id)s didChangeSelectedSpatialMode:(id)m { [self changed]; }
- (void)audioModuleController:(id)a spatialAudioController:(id)s didChangeAvailableSpatialModes:(id)m { [self changed]; }
- (void)audioModuleController:(id)a systemOutputDeviceRouteControllerDidUpdateOutputDevices:(id)r { [self changed]; }
- (void)audioModuleController:(id)a systemOutputDeviceRouteControllerDidUpdateOutputDeviceProperties:(id)r { [self changed]; }

- (id)listening { return OVSend(self.controller, @"listeningModeController"); }
- (id)awareness { return OVSend(self.controller, @"conversationAwarenessController"); }
- (id)spatial { return OVSend(self.controller, @"spatialAudioController"); }
- (NSArray *)listeningModes {
    NSArray *m = OVSend(self.listening, @"availablePrimaryListeningModes");
    return [m isKindOfClass:NSArray.class] && m.count > 1 ? m : @[];
}
- (NSString *)listeningMode { id m = OVSend(self.listening, @"primaryListeningMode"); return [m isKindOfClass:NSString.class] ? m : nil; }
- (NSString *)titleForListeningMode:(NSString *)mode {
    Class b = NSClassFromString(@"MediaControlsExpandableButton");
    SEL s = NSSelectorFromString(@"optionsForListeningModes:");
    if ([b respondsToSelector:s]) {
        @try {
            NSArray *opts = ((id (*)(id, SEL, id))objc_msgSend)(b, s, @[mode]);
            for (id o in [opts isKindOfClass:NSArray.class] ? opts : @[]) {
                NSString *t = OVSend(o, @"title");
                if ([t isKindOfClass:NSString.class] && t.length) return t;
            }
        } @catch (NSException *e) {}
    }
    if ([mode containsString:@"Automatic"]) return OVLoc(@"BLUETOOTH_LISTENING_MODE_AUTOMATIC_TITLE", @"Adaptive");
    if ([mode containsString:@"NoiseCancellation"]) return OVLoc(@"BLUETOOTH_LISTENING_MODE_NOISE_CANCELLATION_TITLE", @"Noise Cancellation");
    if ([mode containsString:@"Transparency"]) return OVLoc(@"BLUETOOTH_LISTENING_MODE_TRANSPARENCY_TITLE", @"Transparency");
    if ([mode containsString:@"Normal"]) return OVLoc(@"BLUETOOTH_LISTENING_MODE_OFF_TITLE", @"Off");
    return mode;
}
// the stock button's glyph package for a mode (MediaControls: ListeningModeOff, ...NoiseCancellation, ...)
- (NSString *)packageForListeningMode:(NSString *)mode {
    Class b = NSClassFromString(@"MediaControlsExpandableButton");
    SEL s = NSSelectorFromString(@"optionsForListeningModes:");
    if ([b respondsToSelector:s]) {
        @try {
            NSArray *opts = ((id (*)(id, SEL, id))objc_msgSend)(b, s, @[mode]);
            for (id o in [opts isKindOfClass:NSArray.class] ? opts : @[]) {
                NSString *n = OVSend(OVSend(OVSend(o, @"asset"), @"packageAsset"), @"packageName");
                if ([n isKindOfClass:NSString.class] && n.length) return n;
            }
        } @catch (NSException *e) {}
    }
    if ([mode containsString:@"Automatic"]) return @"ListeningModeAuto";
    if ([mode containsString:@"NoiseCancellation"]) return @"ListeningModeNoiseCancellation";
    if ([mode containsString:@"Transparency"]) return @"ListeningModeTransparency";
    if ([mode containsString:@"Normal"]) return @"ListeningModeOff";
    return nil;
}
- (NSString *)packageForSpatial:(id)mode {
    BOOL multi = OVSendBool(self.spatial, @"isMultichannel");
    NSString *kind = multi ? @"SpatialMultichannel" : @"SpatialStereo";
    switch ([self typeOf:mode]) {
        case 0: return [kind stringByAppendingString:@"Off"];
        case 1: return [kind stringByAppendingString:@"On"];
        case 2: return [kind stringByAppendingString:@"HeadTracked"];
    }
    return nil;
}
- (void)setListeningMode:(NSString *)mode {
    SEL s = NSSelectorFromString(@"setPrimaryListeningMode:completion:");
    id l = self.listening;
    if ([l respondsToSelector:s]) ((void (*)(id, SEL, id, id))objc_msgSend)(l, s, mode, ^{ [self changed]; });
}
- (BOOL)awarenessSupported { return OVSendBool(self.awareness, @"isConversationAwarenessSupported"); }
- (BOOL)awarenessOn { return OVSendBool(self.awareness, @"isConversationAwarenessEnabled"); }
- (void)setAwareness:(BOOL)on {
    SEL s = NSSelectorFromString(@"setConversationAwarenessEnabled:completion:");
    id c = self.awareness;
    if ([c respondsToSelector:s]) ((void (*)(id, SEL, BOOL, id))objc_msgSend)(c, s, on, ^{ [self changed]; });
}
// MRUSpatialAudioMode.type: 0 Off, 1 Fixed, 2 Head Tracked (as the stock button reads it)
- (NSArray *)spatialModes {
    NSArray *m = OVSend(self.spatial, @"availableModes");
    return [m isKindOfClass:NSArray.class] && m.count > 1 ? m : @[];
}
- (long long)typeOf:(id)mode {
    SEL s = NSSelectorFromString(@"type");
    return [mode respondsToSelector:s] ? ((long long (*)(id, SEL))objc_msgSend)(mode, s) : -1;
}
- (long long)spatialType { id m = OVSend(self.spatial, @"selectedMode"); return m ? [self typeOf:m] : -1; }
- (NSString *)titleForSpatial:(id)mode {
    switch ([self typeOf:mode]) {
        case 0: return OVLoc(@"BLUETOOTH_SPATIAL_AUDIO_OFF", @"Off");
        case 1: return OVLoc(@"BLUETOOTH_SPATIAL_AUDIO_ON", @"Fixed");
        case 2: return OVLoc(@"BLUETOOTH_SPATIAL_HEAD_TRACKED", @"Head Tracked");
    }
    return [mode description];
}
- (void)setSpatial:(id)mode {
    SEL s = NSSelectorFromString(@"setSelectedMode:");
    id c = self.spatial;
    if ([c respondsToSelector:s]) ((void (*)(id, SEL, id))objc_msgSend)(c, s, mode);
    [self changed];
}
- (void)monitorSpatial:(BOOL)on { OVSend(self.spatial, on ? @"startMonitoring" : @"stopMonitoring"); }
- (BOOL)hasControls { return self.listeningModes.count || self.awarenessSupported || self.spatialModes.count; }
// "L: 80%  R: 78%  Case: 45%", or "Battery: 80%"; nil without levels
- (NSString *)batteryText {
    id rc = OVSend(self.controller, @"outputDeviceRouteController");
    id route = OVSend(rc, @"systemOutputDeviceRoute") ?: OVSend(rc, @"primaryOutputDeviceRoute");
    id b = OVSend(route, @"batteryLevel");
    if (!b) return nil;
    // levels come as fractions (0.8) or percentages (80): fractions only when none is above 1, so a 1% level isn't 100%
    NSArray *keys = @[@"leftPercentage", @"rightPercentage", @"casePercentage", @"singlePercentage"];
    BOOL fractions = YES;
    for (NSString *k in keys) { id n = OVSend(b, k); if ([n isKindOfClass:NSNumber.class] && [n doubleValue] > 1.0) fractions = NO; }
    NSString *(^pct)(id) = ^NSString *(id n) {
        if (![n isKindOfClass:NSNumber.class]) return nil;
        double v = [n doubleValue] * (fractions ? 100 : 1);
        return v > 0 ? [NSString stringWithFormat:@"%.0f%%", MIN(v, 100)] : nil;
    };
    NSString *l = pct(OVSend(b, keys[0])), *r = pct(OVSend(b, keys[1]));
    NSString *c = pct(OVSend(b, keys[2])), *one = pct(OVSend(b, keys[3]));
    NSMutableArray *parts = [NSMutableArray array];
    if (l && r) [parts addObject:[NSString stringWithFormat:OVLoc(@"ACCESSORY_BATTERY_LEVEL_COMBINED", @"L: %1$@  R: %2$@"), l, r]];
    else if (l) [parts addObject:[NSString stringWithFormat:OVLoc(@"ACCESSORY_BATTERY_LEVEL_LEFT", @"L: %@"), l]];
    else if (r) [parts addObject:[NSString stringWithFormat:OVLoc(@"ACCESSORY_BATTERY_LEVEL_RIGHT", @"R: %@"), r]];
    else if (one) [parts addObject:[NSString stringWithFormat:OVLoc(@"ACCESSORY_BATTERY_LEVEL_SINGLE", @"Battery: %@"), one]];
    if (c) [parts addObject:[NSString stringWithFormat:OVLoc(@"ACCESSORY_BATTERY_LEVEL_CASE", @"Case: %@"), c]];
    return parts.count ? [parts componentsJoinedByString:@"  "] : nil;
}
@end

@interface OVViewController : UIViewController <CCUIContentModuleContentViewController>
@property (nonatomic, weak) id contentModuleContext;
@end

@implementation OVViewController {
    CCUIContinuousSliderView *_slider;
    UIStackView *_menu;
    UIView *_menuPanel; // Control Center's module material behind the output list (expanded only)
    BOOL _expanded;
    BOOL _speakerActive;
    NSString *_glyphSymbol;
    BOOL _glyphIsAsset; // showing the stock volume module's own glyph package for the route
    id _routeAssets;    // MRUSystemOutputDeviceRouteController (iOS 17+)
    int _volToken, _activeToken, _activeWatch, _changedWatch;
    MPVolumeController *_mpv;
    NSArray *_listenModes, *_spatialModes; // what the expanded buttons stand for (tag = index)
}

static NSUserDefaults *defaults(void) {
    static NSUserDefaults *d; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [[NSUserDefaults alloc] initWithSuiteName:SUITE]; });
    return d;
}
// the iPhone Speaker's own volume is Mixer's iOS 17+ audio part (audiomxd); before that the speaker is never picked
static BOOL speakerSupported(void) { return NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 17; }
- (BOOL)speakerPicked {
    if (!speakerSupported()) return NO;
    if (OVPIN) return OVPIN == 1;
    return [[defaults() stringForKey:@"output"] isEqualToString:@"speaker"];
}
// the switchable slider controls the speaker while it is picked, whether or not anything plays there yet
// (its level is kept and used when something does); the pinned speaker slider always does
- (BOOL)onSpeaker { return (OVPIN == 1 && speakerSupported()) || self.speakerPicked; }
- (float)speakerVolume { id v = [defaults() objectForKey:@"speakerVolume"]; return v ? [v floatValue] : 1.0f; }

- (MPVolumeController *)mpv {
    if (!_mpv) { _mpv = [NSClassFromString(@"MPVolumeController") new]; _mpv.delegate = self; }
    return _mpv;
}
- (NSString *)label {
    NSString *l = [self.mpv respondsToSelector:@selector(volumeControlLabel)] ? self.mpv.volumeControlLabel : nil;
    return l.length ? l : nil;
}
// the label names an AirPlay device when it isn't the local route (SpringBoard's own session doesn't see AirPlay)
- (BOOL)isAirPlay {
    NSString *l = self.label;
    if (!l) return NO;
    AVAudioSessionPortDescription *o = AVAudioSession.sharedInstance.currentRoute.outputs.firstObject;
    if ([o.portType isEqualToString:AVAudioSessionPortAirPlay]) return YES;
    if (o.portName && [l isEqualToString:o.portName]) return NO;
    if ([l isEqualToString:UIDevice.currentDevice.model] || [l isEqualToString:@"iPhone"] || [l isEqualToString:UIDevice.currentDevice.name]) return NO;
    return YES;
}
- (NSString *)routeName {
    if (self.label) return self.label;
    AVAudioSessionPortDescription *o = AVAudioSession.sharedInstance.currentRoute.outputs.firstObject;
    if (!o) return @"iPhone";
    if ([o.portType isEqualToString:AVAudioSessionPortBuiltInSpeaker] || [o.portType isEqualToString:AVAudioSessionPortBuiltInReceiver]) return @"iPhone";
    return o.portName ?: @"Headphones";
}
// the route's own symbol, like the stock module (AirPods, headphones, car...)
- (NSString *)routeSymbol {
    if (self.isAirPlay) {
        NSString *l = self.label.lowercaseString;
        if ([l containsString:@"tv"]) return @"appletv.fill";
        if ([l containsString:@"homepod"]) return @"homepod.fill";
        return @"airplayaudio";
    }
    AVAudioSessionPortDescription *o = AVAudioSession.sharedInstance.currentRoute.outputs.firstObject;
    NSString *t = o.portType, *n = o.portName.lowercaseString ?: @"";
    NSArray *bt = @[AVAudioSessionPortBluetoothA2DP, AVAudioSessionPortBluetoothLE, AVAudioSessionPortBluetoothHFP];
    if ([bt containsObject:t]) {
        if ([n containsString:@"airpods max"]) return @"airpodsmax";
        if ([n containsString:@"airpods pro"]) return @"airpodspro";
        if ([n containsString:@"airpods"]) return @"airpods";
        if ([n containsString:@"beats"]) return @"beats.headphones";
        return @"headphones";
    }
    if ([t isEqualToString:AVAudioSessionPortHeadphones]) return @"headphones";
    if ([t isEqualToString:AVAudioSessionPortCarAudio]) return @"car.fill";
    if ([t isEqualToString:AVAudioSessionPortAirPlay]) return @"airplayaudio";
    return @"speaker.wave.2.fill";
}
- (float)systemVolume {
    if (self.mpv) return self.mpv.volumeValue;
    float v = 0; NSString *n = nil;
    AVSystemController *c = [NSClassFromString(@"AVSystemController") sharedAVSystemController];
    if ([c getActiveCategoryVolume:&v andName:&n]) return v;
    return AVAudioSession.sharedInstance.outputVolume;
}

// SF Symbols carry baseline and alignment offsets, and wide ones (AirPods, a car) aren't square: the slider showed
// them off centre. Drawn into a square canvas centred on the symbol itself, every glyph sits in the middle.
// The module material Control Center draws behind its own expanded modules (Wi-Fi, Focus...): the slider has its own
// background, so the module provides its own platter and the expanded list needs this one.
static UIView *OVModulePanel(void) {
    Class m = NSClassFromString(@"CCUIControlCenterMaterialView");
    for (NSString *n in @[@"_moduleBackgroundMaterialView", @"moduleBackgroundMaterialView"]) {
        SEL sel = NSSelectorFromString(n);
        if ([m respondsToSelector:sel]) {
            UIView *v = ((id (*)(id, SEL))objc_msgSend)(m, sel);
            if ([v isKindOfClass:UIView.class]) return v;
        }
    }
    return [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];
}
static UIImage *OVCenteredGlyph(UIImage *img) {
    if (!img) return nil;
    CGSize z = img.size;
    CGFloat side = ceil(MAX(z.width, z.height));
    UIGraphicsImageRendererFormat *f = [UIGraphicsImageRendererFormat preferredFormat];
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side) format:f];
    UIImage *out = [r imageWithActions:^(UIGraphicsImageRendererContext *c) {
        [img drawInRect:CGRectMake((side - z.width) / 2, (side - z.height) / 2, z.width, z.height)];
    }];
    return [out imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.clipsToBounds = NO; // the stock slider stretches past its frame when pulled beyond the ends
    // iOS 17+: the stock volume module's own slider (MRUContinuousSliderView), set up as it sets it up
    // (MRUVolumeView initWithFrame:), so the material, fill and glyph match it rather than Brightness
    Class sliderClass = NSClassFromString(@"CCUIContinuousSliderView");
    if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 17) {
        dlopen("/System/Library/PrivateFrameworks/MediaControls.framework/MediaControls", RTLD_LAZY);
        Class mru = NSClassFromString(@"MRUContinuousSliderView");
        if ([mru isSubclassOfClass:sliderClass]) sliderClass = mru;
    }
    _slider = [[sliderClass alloc] initWithFrame:self.view.bounds];
    _slider.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    if (sliderClass != NSClassFromString(@"CCUIContinuousSliderView")) {
        if ([_slider respondsToSelector:@selector(setGlyphScale:)]) ((void (*)(id, SEL, double))objc_msgSend)(_slider, @selector(setGlyphScale:), 1.16); // MRUVolumeSliderGlyphScale
        if ([_slider respondsToSelector:@selector(setBehaviorIdentifier:)]) ((void (*)(id, SEL, unsigned long long))objc_msgSend)(_slider, @selector(setBehaviorIdentifier:), 2);
    }
    if ([_slider respondsToSelector:@selector(setInteractiveWhenUnexpanded:)]) [(id)_slider setInteractiveWhenUnexpanded:YES];
    CGFloat (*radius)(void) = (CGFloat (*)(void))dlsym(RTLD_DEFAULT, "CCUICompactModuleContinuousCornerRadius");
    if (radius && [_slider respondsToSelector:@selector(setContinuousSliderCornerRadius:)]) [_slider setContinuousSliderCornerRadius:radius()];
    [_slider addTarget:self action:@selector(sliderChanged) forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:_slider];

    _menuPanel = OVModulePanel();
    _menuPanel.frame = self.view.bounds;
    _menuPanel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _menuPanel.layer.cornerRadius = 38;
    _menuPanel.layer.cornerCurve = kCACornerCurveContinuous;
    _menuPanel.clipsToBounds = YES;
    _menuPanel.hidden = YES;
    [self.view insertSubview:_menuPanel belowSubview:_slider];

    _menu = [UIStackView new];
    _menu.axis = UILayoutConstraintAxisVertical;
    _menu.spacing = 8;
    _menu.hidden = YES;
    _menu.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_menu];
    [NSLayoutConstraint activateConstraints:@[
        [_menu.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [_menu.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [_menu.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:16],
    ]];

    // speaker in use: published by Mixer's audiomxd part
    notify_register_check(SPKACTIVE, &_activeToken);
    __weak OVViewController *weakSelf = self;
    notify_register_dispatch(SPKACTIVE, &_activeWatch, dispatch_get_main_queue(), ^(int t) { [weakSelf refresh:YES]; });
    notify_register_dispatch(OVCHANGED, &_changedWatch, dispatch_get_main_queue(), ^(int t) { [weakSelf refresh:YES]; });
    notify_register_check(SPKVOL, &_volToken);
    [AVAudioSession.sharedInstance addObserver:self forKeyPath:@"outputVolume" options:0 context:NULL];
    [self sendSpeakerVolume:self.speakerVolume]; // audiomxd may have restarted

    AVSystemController *c = [NSClassFromString(@"AVSystemController") sharedAVSystemController];
    [c setAttribute:@[kSysVolNote] forKey:@"AVSystemController_SubscribeToNotificationsAttribute" error:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(systemVolumeChanged) name:kSysVolNote object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(routeChanged) name:AVAudioSessionRouteChangeNotification object:nil];
    if (OVPIN != 1 && speakerSupported()) {
        [OVHeadphones shared];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(headphonesChanged) name:OVHPNOTE object:nil];
    }
    [self refresh:NO];
}
- (void)dealloc {
    notify_cancel(_activeWatch); notify_cancel(_changedWatch);
    @try { [AVAudioSession.sharedInstance removeObserver:self forKeyPath:@"outputVolume"]; } @catch (NSException *e) {}
    [NSNotificationCenter.defaultCenter removeObserver:self];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if ([self.mpv respondsToSelector:@selector(updateVolumeValue)]) [self.mpv updateVolumeValue];
    [self refresh:NO];
}

- (void)refresh:(BOOL)animated {
    uint64_t s = 0; notify_get_state(_activeToken, &s);
    _speakerActive = s != 0;
    BOOL spk = self.onSpeaker;
    if (!OVSliderEditing(_slider)) OVSliderSet(_slider, spk ? self.speakerVolume : self.systemVolume, animated);
    [self updateGlyph];

    if (_expanded) [self buildMenu];
}
// The stock slider's speaker glyph gains and loses waves with the level; route glyphs (AirPods, a car) stay put.
- (void)updateGlyph {
    BOOL spk = self.onSpeaker;
    NSString *sym = !spk ? self.routeSymbol : @"iphone.gen3";
    if ([sym isEqualToString:@"speaker.wave.2.fill"]) {
        float v = _slider.value;
        sym = v <= 0 ? @"speaker.fill" : v < 0.34f ? @"speaker.wave.1.fill" : v < 0.67f ? @"speaker.wave.2.fill" : @"speaker.wave.3.fill";
    }
    _slider.accessibilityLabel = spk ? @"iPhone Speaker" : self.routeName;
    // The route: the stock volume module's own glyph package (speaker waves, AirPods...) and its level state, set the
    // way MRUVolumeViewController updateSliderAsset sets them. A plain image is cut out of the fill, so it looked
    // darker than the stock glyph, which is drawn on top of it.
    SEL setAsset = NSSelectorFromString(@"setOutputDeviceAsset:state:animated:");
    if (!spk && [_slider respondsToSelector:setAsset]) {
        if (!_routeAssets) _routeAssets = [NSClassFromString(@"MRUSystemOutputDeviceRouteController") new];
        SEL assetSel = NSSelectorFromString(@"systemOutputDeviceAssetWithInCall"), stateSel = NSSelectorFromString(@"packageStateForVolumeValue:");
        Class vc = NSClassFromString(@"MRUSystemVolumeController");
        id asset = [_routeAssets respondsToSelector:assetSel] ? ((id (*)(id, SEL))objc_msgSend)(_routeAssets, assetSel) : nil;
        id state = [vc respondsToSelector:stateSel] ? ((id (*)(id, SEL, float))objc_msgSend)(vc, stateSel, _slider.value) : nil;
        if (asset && state) {
            ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(_slider, setAsset, asset, state, self.viewIfLoaded.window != nil);
            _glyphIsAsset = YES;
            _glyphSymbol = nil;
            return;
        }
    }
    if (_glyphIsAsset) { // back to a symbol: clear the package first
        ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(_slider, setAsset, nil, nil, NO);
        _glyphIsAsset = NO;
    }
    if ([sym isEqualToString:_glyphSymbol]) return;
    _glyphSymbol = sym;
    // the stock volume glyph: 24 pt, regular, medium scale
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:24 weight:UIImageSymbolWeightRegular scale:UIImageSymbolScaleMedium];
    UIImage *img = [UIImage systemImageNamed:sym withConfiguration:cfg] ?: [UIImage systemImageNamed:spk ? @"iphone" : @"speaker.wave.2.fill" withConfiguration:cfg];
    [_slider setGlyphImage:OVCenteredGlyph(img)];
}
- (void)systemVolumeChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.onSpeaker && !OVSliderEditing(self->_slider)) OVSliderSet(self->_slider, self.systemVolume, YES);
        [self updateGlyph];
    });
}
- (void)observeValueForKeyPath:(NSString *)k ofObject:(id)o change:(NSDictionary *)c context:(void *)ctx { [self systemVolumeChanged]; }
// MPVolumeControllerDelegate (names differ between versions: answer all of them)
- (void)volumeController:(id)c volumeValueDidChange:(float)v { [self systemVolumeChanged]; }
- (void)volumeController:(id)c volumeControlLabelDidChange:(id)l { [self routeChanged]; }
- (void)volumeController:(id)c volumeControlAvailableDidChange:(BOOL)a { [self routeChanged]; }
- (void)volumeController:(id)c volumeControlCapabilitiesDidChange:(unsigned)a { [self routeChanged]; }
- (void)volumeController:(id)c mutedStateDidChange:(BOOL)m { [self systemVolumeChanged]; }
- (void)headphonesChanged { if (_expanded) [self buildMenu]; }
- (void)routeChanged { dispatch_async(dispatch_get_main_queue(), ^{ [self refresh:YES]; }); }
- (void)sendSpeakerVolume:(float)v {
    notify_set_state(_volToken, (uint64_t)lroundf(MIN(MAX(v, 0), 1) * 1000) + 1);
    notify_post(SPKVOL);
}
- (void)sliderChanged {
    float v = _slider.value;
    if (self.onSpeaker) {
        [defaults() setFloat:v forKey:@"speakerVolume"];
        [self sendSpeakerVolume:v];
    } else {
        if (self.mpv) [self.mpv setVolumeValue:v];
        else [[NSClassFromString(@"AVSystemController") sharedAVSystemController] setActiveCategoryVolumeTo:v];
    }
    [self updateGlyph];
    notify_post(OVCHANGED);
}

// ---- expanded: the output list ----
- (UIButton *)row:(NSString *)title detail:(NSString *)detail symbol:(NSString *)symbol checked:(BOOL)checked enabled:(BOOL)enabled action:(SEL)action {
    UIButtonConfiguration *c = [UIButtonConfiguration filledButtonConfiguration];
    c.baseBackgroundColor = [UIColor colorWithWhite:1 alpha:checked ? 0.32 : 0.14];
    c.baseForegroundColor = UIColor.whiteColor;
    c.title = title;
    c.subtitle = detail;
    c.image = [UIImage systemImageNamed:symbol];
    c.imagePadding = 10;
    c.cornerStyle = UIButtonConfigurationCornerStyleLarge;
    c.contentInsets = NSDirectionalEdgeInsetsMake(12, 14, 12, 14);
    UIButton *b = [UIButton buttonWithConfiguration:c primaryAction:nil];
    b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
    b.enabled = enabled;
    if (checked) {
        UIImageView *mark = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark"]];
        mark.tintColor = UIColor.whiteColor;
        mark.translatesAutoresizingMaskIntoConstraints = NO;
        [b addSubview:mark];
        [NSLayoutConstraint activateConstraints:@[[mark.trailingAnchor constraintEqualToAnchor:b.trailingAnchor constant:-14], [mark.centerYAnchor constraintEqualToAnchor:b.centerYAnchor]]];
    }
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}
- (UILabel *)header:(NSString *)text {
    UILabel *l = [UILabel new];
    l.text = text;
    l.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    l.textColor = UIColor.whiteColor;
    return l;
}
// iOS's own Control Center glyph (a CA package in MediaControls, drawn by its MRUCAPackageView), or an SF Symbol
static UIView *OVGlyph(NSString *package, NSString *state, NSString *symbol, UIColor *tint) {
    Class v = NSClassFromString(@"MRUCAPackageView"), a = NSClassFromString(@"MRUCAPackageAsset");
    SEL named = NSSelectorFromString(@"packageNamed:");
    if (!state.length) state = nil;
    if (package.length && v && [a respondsToSelector:named]) {
        @try {
            id asset = ((id (*)(id, SEL, id))objc_msgSend)(a, named, package);
            UIView *g = [[v alloc] initWithFrame:CGRectMake(0, 0, 30, 30)];
            if (asset && [g respondsToSelector:NSSelectorFromString(@"setAsset:")]) {
                ((void (*)(id, SEL, id))objc_msgSend)(g, NSSelectorFromString(@"setAsset:"), asset);
                if (state && [g respondsToSelector:NSSelectorFromString(@"setGlyphState:")]) ((void (*)(id, SEL, id))objc_msgSend)(g, NSSelectorFromString(@"setGlyphState:"), state);
                g.tintColor = tint;
                g.userInteractionEnabled = NO;
                return g;
            }
        } @catch (NSException *e) {}
    }
    UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol ?: @"circle"]];
    iv.preferredSymbolConfiguration = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightSemibold];
    iv.contentMode = UIViewContentModeCenter;
    iv.tintColor = tint;
    return iv;
}
// one row of round buttons with small text below, like the stock module's (Noise Control, Spatial Audio...).
// Item keys: title, package, state, symbol, on, enabled.
- (UIStackView *)circles:(NSArray<NSDictionary *> *)items action:(SEL)action {
    UIStackView *row = [UIStackView new];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.distribution = UIStackViewDistributionFillEqually;
    row.alignment = UIStackViewAlignmentTop;
    row.spacing = 2;
    [items enumerateObjectsUsingBlock:^(NSDictionary *it, NSUInteger i, BOOL *stop) {
        BOOL on = [it[@"on"] boolValue], enabled = it[@"enabled"] ? [it[@"enabled"] boolValue] : YES;
        UIControl *cell = [UIControl new];
        cell.tag = (NSInteger)i;
        cell.enabled = enabled;
        cell.alpha = enabled ? 1 : 0.4;
        cell.accessibilityLabel = it[@"title"];
        cell.isAccessibilityElement = YES;
        cell.accessibilityTraits = UIAccessibilityTraitButton | (on ? UIAccessibilityTraitSelected : 0);
        UIView *disc = [UIView new];
        disc.userInteractionEnabled = NO;
        disc.backgroundColor = on ? UIColor.whiteColor : [UIColor colorWithWhite:1 alpha:0.16];
        disc.layer.cornerRadius = 26;
        disc.translatesAutoresizingMaskIntoConstraints = NO;
        UIView *glyph = OVGlyph(it[@"package"], it[@"state"], it[@"symbol"], on ? UIColor.blackColor : UIColor.whiteColor);
        glyph.translatesAutoresizingMaskIntoConstraints = NO;
        [disc addSubview:glyph];
        UILabel *l = [UILabel new];
        l.text = it[@"title"];
        l.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
        l.textColor = UIColor.whiteColor;
        l.textAlignment = NSTextAlignmentCenter;
        // one word ("Transparency") stays on one line, a little smaller if it must; two words may take two lines
        BOOL oneWord = [it[@"title"] rangeOfString:@" "].location == NSNotFound;
        l.numberOfLines = oneWord ? 1 : 2;
        l.adjustsFontSizeToFitWidth = oneWord;
        l.minimumScaleFactor = 0.7;
        l.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:disc];
        [cell addSubview:l];
        [NSLayoutConstraint activateConstraints:@[
            [disc.topAnchor constraintEqualToAnchor:cell.topAnchor],
            [disc.centerXAnchor constraintEqualToAnchor:cell.centerXAnchor],
            [disc.widthAnchor constraintEqualToConstant:52], [disc.heightAnchor constraintEqualToConstant:52],
            [glyph.centerXAnchor constraintEqualToAnchor:disc.centerXAnchor], [glyph.centerYAnchor constraintEqualToAnchor:disc.centerYAnchor],
            [glyph.widthAnchor constraintEqualToConstant:30], [glyph.heightAnchor constraintEqualToConstant:30],
            [l.topAnchor constraintEqualToAnchor:disc.bottomAnchor constant:6],
            [l.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor], [l.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor],
            [l.bottomAnchor constraintEqualToAnchor:cell.bottomAnchor],
        ]];
        [cell addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
        [row addArrangedSubview:cell];
    }];
    return row;
}
- (void)buildMenu {
    for (UIView *v in _menu.arrangedSubviews) { [_menu removeArrangedSubview:v]; [v removeFromSuperview]; }
    OVHeadphones *hp = (OVPIN != 1 && speakerSupported()) ? [OVHeadphones shared] : nil;
    NSString *battery = hp.batteryText;
    BOOL spk = self.speakerPicked;
    if (OVPIN == 0) {
        [_menu addArrangedSubview:[self header:@"Output"]];
        [_menu addArrangedSubview:[self row:self.routeName detail:battery ?: @"System volume" symbol:self.routeSymbol checked:!spk enabled:YES action:@selector(pickRoute)]];
        if (speakerSupported()) [_menu addArrangedSubview:[self row:@"iPhone Speaker" detail:_speakerActive ? @"Playing" : @"Nothing playing here" symbol:@"iphone.gen3" checked:spk enabled:YES action:@selector(pickSpeaker)]];
    } else {
        [_menu addArrangedSubview:[self header:self.routeName]];
        if (battery) {
            UILabel *l = [UILabel new];
            l.text = battery;
            l.font = [UIFont systemFontOfSize:13];
            l.textColor = [UIColor colorWithWhite:1 alpha:0.7];
            [_menu addArrangedSubview:l];
        }
    }
    _listenModes = hp.listeningModes;
    if (_listenModes.count) {
        [_menu setCustomSpacing:14 afterView:_menu.arrangedSubviews.lastObject];
        [_menu addArrangedSubview:[self header:OVLoc(@"BLUETOOTH_LISTENING_MODE_NOISE_CONTROL_TITLE", @"Noise Control")]];
        NSString *cur = hp.listeningMode;
        NSMutableArray *items = [NSMutableArray array];
        for (NSString *m in _listenModes) {
            BOOL on = [m isEqualToString:cur];
            NSString *pkg = [hp packageForListeningMode:m];
            [items addObject:@{@"title": [hp titleForListeningMode:m], @"package": pkg ?: @"", @"state": on ? @"on" : @"", @"symbol": @"ear", @"on": @(on)}];
        }
        [_menu addArrangedSubview:[self circles:items action:@selector(pickListening:)]];
    }
    if (hp.awarenessSupported) {
        [_menu setCustomSpacing:14 afterView:_menu.arrangedSubviews.lastObject];
        BOOL on = hp.awarenessOn;
        [_menu addArrangedSubview:[self header:OVLoc(@"CONVERSATION_DETECTION_TITLE", @"Conversation Awareness")]];
        NSString *state = on ? OVLoc(@"CONVERSATION_DETECTION_STATE_ON", @"On") : OVLoc(@"CONVERSATION_DETECTION_STATE_OFF", @"Off");
        // one button, as wide and as far left as the first of a row of four, with empty places after it
        NSDictionary *blank = @{@"title": @"", @"on": @NO, @"enabled": @NO};
        UIStackView *row = [self circles:@[@{@"title": state, @"package": @"ConversationAwareness", @"state": on ? @"On" : @"", @"symbol": @"person.wave.2.fill", @"on": @(on)}, blank, blank, blank] action:@selector(toggleAwareness)];
        for (NSUInteger i = 1; i < row.arrangedSubviews.count; i++) row.arrangedSubviews[i].alpha = 0;
        [_menu addArrangedSubview:row];
    }
    _spatialModes = hp.spatialModes;
    if (_spatialModes.count) {
        [_menu setCustomSpacing:14 afterView:_menu.arrangedSubviews.lastObject];
        [_menu addArrangedSubview:[self header:OVLoc(@"BLUETOOTH_SPATIAL_AUDIO_TITLE", @"Spatial Audio")]];
        NSMutableArray *items = [NSMutableArray array];
        long long cur = hp.spatialType;
        for (id m in _spatialModes) {
            BOOL on = [hp typeOf:m] == cur;
            BOOL en = OVSendBool(m, @"isEnabled") || ![m respondsToSelector:NSSelectorFromString(@"isEnabled")];
            NSString *pkg = [hp packageForSpatial:m];
            [items addObject:@{@"title": [hp titleForSpatial:m], @"package": pkg ?: @"", @"state": (on && [hp typeOf:m] == 2) ? @"head-tracked" : @"", @"symbol": @"person.spatialaudio.fill", @"on": @(on), @"enabled": @(en)}];
        }
        [_menu addArrangedSubview:[self circles:items action:@selector(pickSpatial:)]];
    }
}
- (void)pickListening:(UIControl *)b {
    if (b.tag < 0 || (NSUInteger)b.tag >= _listenModes.count) return;
    [[OVHeadphones shared] setListeningMode:_listenModes[b.tag]];
    [self buildMenu];
}
- (void)toggleAwareness {
    OVHeadphones *hp = [OVHeadphones shared];
    [hp setAwareness:!hp.awarenessOn];
}
- (void)pickSpatial:(UIControl *)b {
    if (b.tag < 0 || (NSUInteger)b.tag >= _spatialModes.count) return;
    [[OVHeadphones shared] setSpatial:_spatialModes[b.tag]];
}
- (void)pick:(NSString *)output {
    [defaults() setObject:output forKey:@"output"];
    [self refresh:YES];
    id ctx = self.contentModuleContext;
    if ([ctx respondsToSelector:@selector(dismissExpandedModule)]) [ctx performSelector:@selector(dismissExpandedModule)];
    else if ([ctx respondsToSelector:@selector(dismissModule)]) [ctx performSelector:@selector(dismissModule)];
}
- (void)pickRoute { [self pick:@"route"]; }
- (void)pickSpeaker { [self pick:@"speaker"]; }

// ---- CCUIContentModuleContentViewController ----
// tall enough for the output list plus whatever headphone controls the route offers
- (CGFloat)preferredExpandedContentHeight {
    [self buildMenu];
    CGFloat w = self.preferredExpandedContentWidth - 32;
    CGFloat h = [_menu systemLayoutSizeFittingSize:CGSizeMake(w, UILayoutFittingCompressedSize.height) withHorizontalFittingPriority:UILayoutPriorityRequired verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height;
    return MAX(OVPIN == 0 ? 230 : 120, ceil(h) + 32);
}
- (CGFloat)preferredExpandedContentWidth { return MIN(UIScreen.mainScreen.bounds.size.width - 64, 340); }
// The slider draws its own background, like the stock Brightness slider. With Control Center's platter behind it as
// well, the bar looked darker than Brightness and the platter's outline stood still while a hold stretched the slider.
// Expanded, the output list sits on Control Center's dimmed backdrop, like Brightness's expanded view.
- (BOOL)providesOwnPlatter { return YES; }
// UIKit hides a view controller's views on the lock screen unless it answers YES (Apple's modules all do)
- (BOOL)_canShowWhileLocked { return YES; }
// CCUIGroupRendering, passed on to the slider as MRUVolumeViewController does: Control Center then draws the glyph as
// a punch-out through to its own backdrop (light grey). Without it the cut-out glyph showed the slider's dark material.
- (BOOL)isGroupRenderingRequired {
    UIView *v = self.view; (void)v; // loads the slider
    return [_slider respondsToSelector:@selector(isGroupRenderingRequired)] && ((BOOL (*)(id, SEL))objc_msgSend)(_slider, @selector(isGroupRenderingRequired));
}
- (NSArray *)punchOutRenderingViews {
    UIView *v = self.view; (void)v;
    return [_slider respondsToSelector:@selector(punchOutRenderingViews)] ? ((NSArray *(*)(id, SEL))objc_msgSend)(_slider, @selector(punchOutRenderingViews)) : @[];
}
- (NSArray *)punchOutRootLayers {
    UIView *v = self.view; (void)v;
    return [_slider respondsToSelector:@selector(punchOutRootLayers)] ? ((NSArray *(*)(id, SEL))objc_msgSend)(_slider, @selector(punchOutRootLayers)) : @[];
}
// the route slider expands only for headphones with controls of their own
- (BOOL)shouldBeginTransitionToExpandedContentModule {
    if (OVPIN == 2) return speakerSupported() && [OVHeadphones shared].hasControls;
    return OVPIN == 0;
}
- (void)willTransitionToExpandedContentMode:(BOOL)expanded {
    _expanded = expanded;
    if (OVPIN != 1 && speakerSupported()) [[OVHeadphones shared] monitorSpatial:expanded];
    if (expanded) [self buildMenu];
    _menu.hidden = !expanded;
    _menuPanel.hidden = !expanded;
    _slider.hidden = expanded;
}
@end

@interface OVModule : NSObject <CCUIContentModule>
@end
@implementation OVModule {
    OVViewController *_vc;
    id _ctx;
}
- (void)setContentModuleContext:(id)context { _ctx = context; _vc.contentModuleContext = context; }
- (UIViewController<CCUIContentModuleContentViewController> *)contentViewController {
    if (!_vc) { _vc = [OVViewController new]; _vc.contentModuleContext = _ctx; }
    return _vc;
}
- (UIViewController *)backgroundViewController { return nil; }
@end
