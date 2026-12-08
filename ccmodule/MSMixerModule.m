#import <UIKit/UIKit.h>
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
@end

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
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:24 weight:UIImageSymbolWeightSemibold];
    [self setGlyphImage:[UIImage systemImageNamed:@"slider.vertical.3" withConfiguration:config]];
    [self setTitle:@"Mixer"];
}

- (CGFloat)preferredExpandedContentHeight {
    return MSExpandedHeight(self);
}

- (CGFloat)preferredExpandedContentWidth {
    return MSExpandedWidth(self);
}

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
    if (willTransition) {
        Class cls = NSClassFromString(@"MSMixerView");
        if (!cls) return;
        if (!_mixer) {
            _mixer = [[cls alloc] initWithFrame:self.view.bounds];
            _mixer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        }
        if (_mixer.superview != self.view) [self.view addSubview:_mixer];
        _mixer.frame = self.view.bounds;
        [self.view bringSubviewToFront:_mixer];
        if ([_mixer respondsToSelector:@selector(msModuleDidExpand)]) [(id)_mixer performSelector:@selector(msModuleDidExpand)];
    } else {
        if ([_mixer respondsToSelector:@selector(msModuleDidCollapse)]) [(id)_mixer performSelector:@selector(msModuleDidCollapse)];
    }
}

@end

@interface MSMixerModule : NSObject <CCUIContentModule>
@end

@implementation MSMixerModule {
    MSMixerModuleViewController *_contentViewController;
    id _contentModuleContext;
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
