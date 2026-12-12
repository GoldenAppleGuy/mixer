#import <objc/message.h>
// Output Volume: a Control Center slider that looks like the stock volume slider and sets the volume of
// one output. Long-press lists the outputs. Phone Speaker sets the speaker gain in Mixer's audiomxd part
// (notify state "...speaker.volume" = volume 0-1000 plus 1); the route output is the system volume.
// When nothing plays on the speaker it acts like the stock slider.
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
#elif OVPIN == 2
#define OVViewController OVRouteViewController
#define OVModule OVRouteModule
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
    int _volToken, _activeToken, _activeWatch, _changedWatch;
    MPVolumeController *_mpv;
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
// the switchable slider controls the speaker only while it is picked and something plays there;
// the pinned speaker slider always does (it dims while nothing plays there)
- (BOOL)onSpeaker { return (OVPIN == 1 && speakerSupported()) || (self.speakerPicked && _speakerActive); }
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
    _slider = [[NSClassFromString(@"CCUIContinuousSliderView") alloc] initWithFrame:self.view.bounds];
    _slider.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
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
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightSemibold];
    NSString *sym = !spk ? self.routeSymbol : @"iphone.gen3";
    UIImage *img = [UIImage systemImageNamed:sym withConfiguration:cfg] ?: [UIImage systemImageNamed:spk ? @"iphone" : @"speaker.wave.2.fill" withConfiguration:cfg];
    if (![sym isEqualToString:_glyphSymbol]) {
        _glyphSymbol = sym;
        [_slider setGlyphImage:OVCenteredGlyph(img)];
    }
    if (!OVSliderEditing(_slider)) OVSliderSet(_slider, spk ? self.speakerVolume : self.systemVolume, animated);

    if (_expanded) [self buildMenu];
}
- (void)systemVolumeChanged {
    dispatch_async(dispatch_get_main_queue(), ^{ if (!self.onSpeaker && !OVSliderEditing(self->_slider)) OVSliderSet(self->_slider, self.systemVolume, YES); });
}
- (void)observeValueForKeyPath:(NSString *)k ofObject:(id)o change:(NSDictionary *)c context:(void *)ctx { [self systemVolumeChanged]; }
// MPVolumeControllerDelegate (names differ between versions: answer all of them)
- (void)volumeController:(id)c volumeValueDidChange:(float)v { [self systemVolumeChanged]; }
- (void)volumeController:(id)c volumeControlLabelDidChange:(id)l { [self routeChanged]; }
- (void)volumeController:(id)c volumeControlAvailableDidChange:(BOOL)a { [self routeChanged]; }
- (void)volumeController:(id)c volumeControlCapabilitiesDidChange:(unsigned)a { [self routeChanged]; }
- (void)volumeController:(id)c mutedStateDidChange:(BOOL)m { [self systemVolumeChanged]; }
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
- (void)buildMenu {
    for (UIView *v in _menu.arrangedSubviews) { [_menu removeArrangedSubview:v]; [v removeFromSuperview]; }
    UILabel *head = [UILabel new];
    head.text = @"Output";
    head.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    head.textColor = UIColor.whiteColor;
    [_menu addArrangedSubview:head];
    BOOL spk = self.speakerPicked;
    [_menu addArrangedSubview:[self row:self.routeName detail:@"System volume" symbol:self.routeSymbol checked:!(spk && _speakerActive) enabled:YES action:@selector(pickRoute)]];
    if (speakerSupported()) [_menu addArrangedSubview:[self row:@"iPhone Speaker" detail:_speakerActive ? @"Playing" : @"Nothing playing here" symbol:@"iphone.gen3" checked:spk && _speakerActive enabled:_speakerActive action:@selector(pickSpeaker)]];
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
- (CGFloat)preferredExpandedContentHeight { return 230; }
- (CGFloat)preferredExpandedContentWidth { return MIN(UIScreen.mainScreen.bounds.size.width - 64, 340); }
// The slider draws its own background, like the stock Brightness slider. With Control Center's platter behind it as
// well, the bar looked darker than Brightness and the platter's outline stood still while a hold stretched the slider.
// Expanded, the output list sits on Control Center's dimmed backdrop, like Brightness's expanded view.
- (BOOL)providesOwnPlatter { return YES; }
- (BOOL)shouldBeginTransitionToExpandedContentModule { return OVPIN == 0; }
- (void)willTransitionToExpandedContentMode:(BOOL)expanded {
    _expanded = expanded;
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
