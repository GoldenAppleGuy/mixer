#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <ControlCenterUIKit/CCUIContentModule-Protocol.h>
#import <ControlCenterUIKit/CCUIContentModuleContentViewController-Protocol.h>

@interface CCUIMenuModuleViewController : UIViewController <CCUIContentModuleContentViewController>
@property (nonatomic) id contentModuleContext;
- (void)setGlyphImage:(UIImage *)image;
- (void)setTitle:(NSString *)title;
- (void)buttonTapped:(id)sender forEvent:(id)event;
- (BOOL)isExpanded;
@end

@interface MSMixerModuleViewController : CCUIMenuModuleViewController
- (void)msSizeChanged;
@end

typedef struct { unsigned long long width; unsigned long long height; } MSLayoutSize;

// Settings > Mixer > Mixer Volumes: 0 a button that opens the mixer (default), 2 four wide and two tall,
// 4 four wide and four tall. The larger sizes show the mixer rows in Control Center without a tap.
static NSInteger MSVolumesSize(void) {
    CFPreferencesAppSynchronize(CFSTR("com.goldenappleguy.mixer"));
    id v = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("MixerVolumesSize"), CFSTR("com.goldenappleguy.mixer")));
    NSInteger n = [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : 0;
    return (n == 2 || n == 4) ? n : 0;
}

// Control Center's size as it is shown now: in landscape (over a turned app) the expanded module gets the
// short side, and its rows scroll
static CGSize MSControlCenterSize(UIViewController *vc) {
    UIWindow *w = vc.viewIfLoaded.window;
    CGSize s = w ? w.bounds.size : UIScreen.mainScreen.bounds.size;
    UIInterfaceOrientation o = w.windowScene ? w.windowScene.interfaceOrientation : UIInterfaceOrientationUnknown;
    if (UIInterfaceOrientationIsLandscape(o) && s.width < s.height) s = CGSizeMake(s.height, s.width);
    return s;
}
static CGFloat MSExpandedHeight(UIViewController *vc) {
    CGSize s = MSControlCenterSize(vc);
    if (s.width > s.height) return MAX(120.0, s.height - 48.0);
    return MIN(560.0, s.height - 280.0);
}
static CGFloat MSExpandedWidth(UIViewController *vc) {
    CGSize s = MSControlCenterSize(vc);
    if (s.width > s.height) return MIN(s.width - 32.0, 520.0);
    return s.width - 32.0;
}

@implementation MSMixerModuleViewController {
    UIView *_mixer;
    BOOL _expanded;
    BOOL _shown;     // the mixer is showing (and refreshing) right now
    NSInteger _size; // MSVolumesSize() as this module was last laid out
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:24 weight:UIImageSymbolWeightSemibold];
    [self setGlyphImage:[UIImage systemImageNamed:@"slider.vertical.3" withConfiguration:config]];
    [self setTitle:@"Mixer"];
    _size = MSVolumesSize();
}

// Landscape Control Center doesn't scroll down, so a 4-wide module landed below the screen: there it stays a button
- (BOOL)isLandscape {
    CGSize s = MSControlCenterSize(self);
    return s.width > s.height;
}
- (BOOL)inlineMode {
    return _size > 0 && !self.isLandscape && NSClassFromString(@"MSMixerView") != nil;
}

- (void)msSizeChanged {
    _size = MSVolumesSize();
    if (!self.inlineMode && !_expanded) [self hideMixer];
    else if (self.inlineMode && self.viewIfLoaded.window) [self showMixer];
}

- (void)showMixer {
    Class cls = NSClassFromString(@"MSMixerView");
    if (!cls) return;
    if (!_mixer) {
        _mixer = [[cls alloc] initWithFrame:self.view.bounds];
        _mixer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    }
    if (_mixer.superview != self.view) [self.view addSubview:_mixer];
    _mixer.frame = self.view.bounds;
    [self.view bringSubviewToFront:_mixer];
    [self matchCorners];
    [self updatePaging];
    if (_shown) return;
    _shown = YES;
    if ([_mixer respondsToSelector:@selector(msModuleDidExpand)]) [(id)_mixer performSelector:@selector(msModuleDidExpand)];
}

- (void)hideMixer {
    if (!_shown) return;
    _shown = NO;
    if ([_mixer respondsToSelector:@selector(msModuleDidCollapse)]) [(id)_mixer performSelector:@selector(msModuleDidCollapse)];
}

// Medium in Control Center: one app per page, swiped sideways. Large and the expanded mixer scroll.
- (void)updatePaging {
    if ([_mixer respondsToSelector:@selector(msSetPaged:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(_mixer, @selector(msSetPaged:), !_expanded && _size == 2);
}

// In Control Center the mixer takes the module's own rounded corners; expanded, it keeps its own
- (void)matchCorners {
    if (!_mixer) return;
    CGFloat r = 28;
    if (!_expanded) {
        for (UIView *v = self.view.superview; v && ![v isKindOfClass:UIWindow.class]; v = v.superview) {
            if (v.layer.cornerRadius > 0 && v.layer.cornerRadius < 40) { r = v.layer.cornerRadius; break; }
        }
    }
    _mixer.layer.cornerRadius = r;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // turned between portrait and landscape: rows in portrait, a button in landscape
    if (!_expanded && self.viewIfLoaded.window) {
        if (self.inlineMode) { if (!_shown) [self showMixer]; } // guarded: showMixer reorders subviews, which lays out again
        else [self hideMixer];
    }
    if (_mixer.superview == self.view) {
        _mixer.frame = self.view.bounds;
        [self matchCorners];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (self.inlineMode) [self showMixer];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (!_expanded) [self hideMixer];
}

- (void)controlCenterWillPresent {
    if ([CCUIMenuModuleViewController instancesRespondToSelector:@selector(controlCenterWillPresent)]) [super controlCenterWillPresent];
    if (self.inlineMode) [self showMixer];
}

- (void)controlCenterDidDismiss {
    if ([CCUIMenuModuleViewController instancesRespondToSelector:@selector(controlCenterDidDismiss)]) [super controlCenterDidDismiss];
    [self hideMixer];
}

- (CGFloat)preferredExpandedContentHeight {
    return MSExpandedHeight(self);
}

- (CGFloat)preferredExpandedContentWidth {
    return MSExpandedWidth(self);
}

// UIKit hides a view controller's views on the lock screen unless it answers YES (Apple's modules all do)
- (BOOL)_canShowWhileLocked { return YES; }
- (BOOL)providesOwnPlatter {
    return NO;
}

- (BOOL)shouldBeginTransitionToExpandedContentModule {
    return NSClassFromString(@"MSMixerView") != nil;
}

- (void)buttonTapped:(id)sender forEvent:(id)event {
    [super buttonTapped:sender forEvent:event];
    if (!_expanded && self.contentModuleContext && [self.contentModuleContext respondsToSelector:@selector(requestExpandModule)]) {
        [self.contentModuleContext performSelector:@selector(requestExpandModule)];
    }
}

- (void)willTransitionToExpandedContentMode:(BOOL)willTransition {
    [super willTransitionToExpandedContentMode:willTransition];
    _expanded = willTransition;
    if (willTransition) [self showMixer];
    else if (self.inlineMode) { [self matchCorners]; [self updatePaging]; } // back in Control Center: the rows stay
    else [self hideMixer];
}

@end

@interface MSMixerModule : NSObject <CCUIContentModule>
- (void)prefsChanged;
@end

static void MSVolumesPrefsChanged(CFNotificationCenterRef c, void *observer, CFStringRef name, const void *obj, CFDictionaryRef info) {
    MSMixerModule *m = (__bridge MSMixerModule *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{ [m prefsChanged]; });
}

@implementation MSMixerModule {
    MSMixerModuleViewController *_contentViewController;
    id _contentModuleContext;
    NSInteger _lastSize;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lastSize = MSVolumesSize();
        // Control Center keeps its modules for SpringBoard's life, so the observer is never removed
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge void *)self, MSVolumesPrefsChanged,
                                        CFSTR("com.goldenappleguy.mixer/changed"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    return self;
}

- (void)dealloc {
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge void *)self, NULL, NULL);
}

- (void)prefsChanged {
    NSInteger n = MSVolumesSize();
    if (n == _lastSize) return;
    _lastSize = n;
    [_contentViewController msSizeChanged];
    // CCSupport asks every module with CCSGetModuleSizeAtRuntime for its size again
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.opa334.ccsupport/ReloadSizes"), NULL, NULL, YES);
}

// CCSupport (CCSGetModuleSizeAtRuntime in Info.plist): the module's size in Control Center's grid
- (MSLayoutSize)moduleSizeForOrientation:(int)orientation {
    NSInteger n = MSVolumesSize();
    // CCSupport passes 1 for landscape, 0 for portrait
    if (!n || orientation == 1 || !NSClassFromString(@"MSMixerView")) return (MSLayoutSize){1, 1};
    return (MSLayoutSize){4, (unsigned long long)n};
}

- (void)setContentModuleContext:(id)context {
    _contentModuleContext = context;
    if (_contentViewController) _contentViewController.contentModuleContext = context;
}

- (UIViewController <CCUIContentModuleContentViewController> *)contentViewController {
    if (!_contentViewController) {
        _contentViewController = [MSMixerModuleViewController new];
        _contentViewController.contentModuleContext = _contentModuleContext;
    }
    return _contentViewController;
}

- (UIViewController *)backgroundViewController {
    return nil;
}

@end
