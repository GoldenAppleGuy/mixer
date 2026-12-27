// Mixer Player (2.0 prototype): Mixer's own Control Center media module.
// One page per app that plays audio, swiped sideways. All data and commands come from Mixer in SpringBoard
// through the MSMediaBridge class (looked up at runtime, so this bundle never links against the tweak):
//   + (void)openApp:(NSString *)bundleID     -> closes Control Center and opens the app
//   + (NSArray *)pages                         -> [{bundleID, name, title, artist, playing, artwork}]
//   + (void)send:(unsigned)cmd toApp:(NSString *)  0 play, 1 pause, 2 toggle, 4 next, 5 previous
//   + (UIImage *)iconFor:(NSString *)bundleID
// Nothing here touches Apple's media module or asks iOS to change Now Playing just to show a page.
#import <UIKit/UIKit.h>
#import <ControlCenterUIKit/CCUIContentModule-Protocol.h>
#import <ControlCenterUIKit/CCUIContentModuleContentViewController-Protocol.h>
#import <objc/message.h>

// Text that slides back and forth when it doesn't fit, like the mixer's rows. The animation restarts only when
// the text or the width changes, so the twice-a-second refresh doesn't keep resetting it.
@interface MSMarquee : UIView
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, copy) NSString *text;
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
    if (s.width > s.height) return MIN(560.0, MAX(120.0, s.height - 48.0));
    return MIN(560.0, s.height - 280.0);
}
static CGFloat MSExpandedWidth(UIViewController *vc) {
    CGSize s = MSControlCenterSize(vc);
    return MIN(s.width - 32.0, 520.0);
}

typedef struct {
    CGFloat pad;
    CGFloat artSide;
    CGFloat artRadius;
    CGFloat appGap;
    CGFloat topGap;
    CGFloat titleFont;
    CGFloat artistFont;
    CGFloat appFont;
    CGFloat titleH;
    CGFloat artistH;
    CGFloat btnSide;
    CGFloat btnInset;
    CGFloat btnStep;
    CGFloat ctrlH;
    CGFloat ctrlBottomMargin;
    CGFloat dotMargin;
    CGFloat playSymbol;
    CGFloat sideSymbol;
    CGFloat skipSymbol;
} MSPlayerMetrics;

static MSPlayerMetrics MSPlayerMetricsForSize(CGSize sz) {
    CGFloat side = MIN(sz.width, sz.height);
    CGFloat t = side >= 158.0 ? 1.0 : (side <= 136.0 ? 0.0 : (side - 136.0) / 22.0);
    MSPlayerMetrics m;
    m.pad = round(9.0 + 3.0 * t);
    m.artSide = round(30.0 + 8.0 * t);
    m.artRadius = round(6.5 + 1.5 * t);
    m.appGap = round(6.0 + 2.0 * t);
    m.topGap = round(5.0 + 3.0 * t);
    m.titleFont = round((13.0 + 1.0 * t) * 2.0) / 2.0;
    m.artistFont = round((11.0 + 1.0 * t) * 2.0) / 2.0;
    m.appFont = round((10.5 + 0.5 * t) * 2.0) / 2.0;
    m.titleH = round(16.0 + 2.0 * t);
    m.artistH = round(14.0 + 2.0 * t);
    m.btnSide = round(28.0 + 8.0 * t);
    m.btnInset = round(5.0 + 1.0 * t);
    m.btnStep = round(26.0 + 8.0 * t);
    m.ctrlH = round(26.0 + 4.0 * t);
    m.ctrlBottomMargin = round(16.0 + 6.0 * t);
    m.dotMargin = round(9.0 + 3.0 * t);
    m.playSymbol = round(19.0 + 5.0 * t);
    m.sideSymbol = round(14.0 + 3.0 * t);
    m.skipSymbol = round(16.0 + 3.0 * t);
    return m;
}

@implementation MSMarquee {
    NSString *_shownText;
    CGFloat _shownWidth;
    CGFloat _shownHeight;
    CGFloat _shownFontSize;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.clipsToBounds = YES;
        self.userInteractionEnabled = NO;
        _label = [UILabel new];
        [self addSubview:_label];
    }
    return self;
}
- (void)setText:(NSString *)text {
    _text = [text copy];
    [self setNeedsLayout];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    CGFloat fs = _label.font.pointSize;
    if ([_shownText isEqualToString:_text ?: @""] && fabs(_shownWidth - w) < 0.5 && fabs(_shownHeight - h) < 0.5 && fabs(_shownFontSize - fs) < 0.1) return;
    _shownText = [_text ?: @"" copy];
    _shownWidth = w;
    _shownHeight = h;
    _shownFontSize = fs;
    [_label.layer removeAnimationForKey:@"marquee"];
    _label.text = _shownText;
    CGSize need = [_label sizeThatFits:CGSizeMake(CGFLOAT_MAX, h)];
    _label.frame = CGRectMake(0, 0, MAX(w, need.width), h);
    if (need.width > w && w > 0) {
        CGFloat over = need.width - w + 8;
        CABasicAnimation *mq = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
        mq.fromValue = @(0);
        mq.toValue = @(-over);
        mq.duration = over / 18.0 + 1.6;
        mq.autoreverses = YES;
        mq.repeatCount = HUGE_VALF;
        mq.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        mq.removedOnCompletion = NO; // keep sliding after Control Center closes and reopens
        [_label.layer addAnimation:mq forKey:@"marquee"];
    }
}
@end

@interface MSPlayerPage : UIView
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, strong) UIImageView *art;
@property (nonatomic, strong) MSMarquee *title;
@property (nonatomic, strong) MSMarquee *artist;
@property (nonatomic, strong) UILabel *app;
@property (nonatomic, strong) UIButton *prev;
@property (nonatomic, strong) UIButton *play;
@property (nonatomic, strong) UIButton *next;
@property (nonatomic, strong) UIView *track;
@property (nonatomic, strong) UIView *fill;
@property (nonatomic) double fraction;
@property (nonatomic) BOOL playing;
@property (nonatomic) BOOL stopOnly; // live streams: a stop button in place of pause
@property (nonatomic) NSUInteger artHash;
@property (nonatomic, readonly) NSInteger skipBack, skipForward;
- (void)setSkipBack:(NSInteger)back forward:(NSInteger)fwd;
- (void)setAppName:(NSString *)name;
@property (nonatomic, strong) UIView *output;      // per page, so they slide with it
@property (nonatomic, strong) UIButton *mixerButton;
@end

@implementation MSPlayerPage {
    BOOL _shownStop;
    CGFloat _playSymbol;
    CGFloat _sideSymbol;
    CGFloat _skipSymbol;
}
static UIButton *msButton(NSString *symbol, CGFloat size) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *c = [UIImageSymbolConfiguration configurationWithPointSize:size weight:UIImageSymbolWeightSemibold];
    [b setImage:[UIImage systemImageNamed:symbol withConfiguration:c] forState:UIControlStateNormal];
    b.tintColor = UIColor.whiteColor;
    return b;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _playSymbol = 24;
        _sideSymbol = 17;
        _skipSymbol = 19;
        _art = [UIImageView new];
        _art.contentMode = UIViewContentModeScaleAspectFill;
        _art.clipsToBounds = YES;
        _art.layer.cornerRadius = 8;
        _art.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
        _title = [MSMarquee new];
        _title.label.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        _title.label.textColor = UIColor.whiteColor;
        _artist = [MSMarquee new];
        _artist.label.font = [UIFont systemFontOfSize:12];
        _artist.label.textColor = [UIColor colorWithWhite:1 alpha:0.65];
        _app = [UILabel new];
        _app.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
        _app.numberOfLines = 2;
        _app.textColor = [UIColor colorWithWhite:1 alpha:0.5];
        _prev = msButton(@"backward.fill", _sideSymbol);
        _play = msButton(@"play.fill", _playSymbol);
        _next = msButton(@"forward.fill", _sideSymbol);
        _track = [UIView new];
        _track.backgroundColor = [UIColor colorWithWhite:1 alpha:0.2];
        _track.layer.cornerRadius = 1.5;
        _track.clipsToBounds = YES;
        _fill = [UIView new];
        _fill.backgroundColor = [UIColor colorWithWhite:1 alpha:0.85];
        [_track addSubview:_fill];
        _fraction = -1;
        for (UIView *v in @[_art, _title, _artist, _app, _track, _prev, _play, _next]) [self addSubview:v];
    }
    return self;
}
- (void)setAppName:(NSString *)name {
    _app.text = name;
    BOOL oneWord = [name rangeOfString:@" "].location == NSNotFound;
    _app.numberOfLines = oneWord ? 1 : 2;
    _app.adjustsFontSizeToFitWidth = oneWord;
    _app.minimumScaleFactor = 0.75;
    _app.lineBreakMode = NSLineBreakByTruncatingTail;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    // 2x2 tile: artwork and app name on top, title and artist, progress bar, then the buttons
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    if (w <= 0 || h <= 0) return;
    MSPlayerMetrics m = MSPlayerMetricsForSize(self.bounds.size);
    _art.frame = CGRectMake(m.pad, m.pad, m.artSide, m.artSide);
    _art.layer.cornerRadius = m.artRadius;
    CGFloat btnX = w - m.btnInset - m.btnSide;
    // output in the top right corner, as far from the top as from the side; the mixer button under it
    _output.frame = CGRectMake(btnX, m.btnInset, m.btnSide, m.btnSide);
    _mixerButton.frame = CGRectMake(btnX, m.btnInset + m.btnStep, m.btnSide, m.btnSide);
    CGFloat appX = m.pad + m.artSide + m.appGap;
    if (fabs(_app.font.pointSize - m.appFont) > 0.1) _app.font = [UIFont systemFontOfSize:m.appFont weight:UIFontWeightMedium];
    _app.frame = CGRectMake(appX, m.pad, MAX(0, btnX - appX), m.artSide);
    if (fabs(_title.label.font.pointSize - m.titleFont) > 0.1) {
        _title.label.font = [UIFont systemFontOfSize:m.titleFont weight:UIFontWeightSemibold];
        [_title setNeedsLayout];
    }
    if (fabs(_artist.label.font.pointSize - m.artistFont) > 0.1) {
        _artist.label.font = [UIFont systemFontOfSize:m.artistFont];
        [_artist setNeedsLayout];
    }
    CGFloat titleY = m.pad + m.artSide + m.topGap;
    _title.frame = CGRectMake(m.pad, titleY, MAX(0, btnX - m.pad), m.titleH);
    CGFloat artistY = titleY + m.titleH;
    CGFloat mixerBottom = m.btnInset + m.btnStep + m.btnSide;
    CGFloat artistRight = (artistY < mixerBottom - 4) ? btnX : (w - m.pad);
    _artist.frame = CGRectMake(m.pad, artistY, MAX(0, artistRight - m.pad), m.artistH);
    CGFloat artistBottom = artistY + m.artistH;
    CGFloat by = MAX(artistBottom + 9, h - m.ctrlBottomMargin - m.ctrlH); // buttons row, raised clear of the page dots
    CGFloat trackY = MAX(artistBottom + 2, MIN(artistBottom + 6, floor((artistBottom + by - 3) / 2.0)));
    _track.frame = CGRectMake(m.pad, trackY, MAX(0, w - m.pad * 2), 3);
    [self layoutFill];
    CGFloat third = MAX(0, w - m.pad * 2) / 3.0;
    _prev.frame = CGRectMake(m.pad, by, third, m.ctrlH);
    _play.frame = CGRectMake(m.pad + third, by, third, m.ctrlH);
    _next.frame = CGRectMake(m.pad + third * 2, by, third, m.ctrlH);
    if (fabs(_playSymbol - m.playSymbol) > 0.1 || fabs(_sideSymbol - m.sideSymbol) > 0.1 || fabs(_skipSymbol - m.skipSymbol) > 0.1) {
        _playSymbol = m.playSymbol;
        _sideSymbol = m.sideSymbol;
        _skipSymbol = m.skipSymbol;
        [self applyPlayIcon];
        [self applySkipIcons];
    }
}
- (void)setOutput:(UIView *)output { [_output removeFromSuperview]; _output = output; if (output) [self addSubview:output]; [self setNeedsLayout]; }
- (void)setMixerButton:(UIButton *)button { [_mixerButton removeFromSuperview]; _mixerButton = button; if (button) [self addSubview:button]; [self setNeedsLayout]; }
- (void)layoutFill {
    _track.hidden = _fraction < 0;
    _fill.frame = CGRectMake(0, 0, _track.bounds.size.width * MAX(0, _fraction), _track.bounds.size.height);
}
- (void)setFraction:(double)fraction {
    _fraction = fraction;
    [self layoutFill];
}
- (void)applySkipIcons {
    UIImageSymbolConfiguration *c = [UIImageSymbolConfiguration configurationWithPointSize:_skipSymbol weight:UIImageSymbolWeightSemibold];
    UIImageSymbolConfiguration *plainCfg = [UIImageSymbolConfiguration configurationWithPointSize:_sideSymbol weight:UIImageSymbolWeightSemibold];
    UIImage *(^sym)(NSString *, NSInteger, NSString *) = ^UIImage *(NSString *base, NSInteger n, NSString *plain) {
        UIImage *i = n > 0 ? [UIImage systemImageNamed:[NSString stringWithFormat:@"%@.%ld", base, (long)n] withConfiguration:c] : nil;
        if (!i && n > 0) i = [UIImage systemImageNamed:base withConfiguration:c];
        return i ?: [UIImage systemImageNamed:plain withConfiguration:plainCfg];
    };
    [_prev setImage:sym(@"gobackward", _skipBack, @"backward.fill") forState:UIControlStateNormal];
    [_next setImage:sym(@"goforward", _skipForward, @"forward.fill") forState:UIControlStateNormal];
    _prev.accessibilityLabel = _skipBack > 0 ? [NSString stringWithFormat:@"Back %ld Seconds", (long)_skipBack] : @"Previous";
    _next.accessibilityLabel = _skipForward > 0 ? [NSString stringWithFormat:@"Forward %ld Seconds", (long)_skipForward] : @"Next";
}
// podcast-style apps skip by seconds in place of previous / next; 0 means a plain track button
- (void)setSkipBack:(NSInteger)back forward:(NSInteger)fwd {
    if (back == _skipBack && fwd == _skipForward && [_prev imageForState:UIControlStateNormal]) return;
    _skipBack = back; _skipForward = fwd;
    [self applySkipIcons];
}
- (void)applyPlayIcon {
    UIImageSymbolConfiguration *c = [UIImageSymbolConfiguration configurationWithPointSize:_playSymbol weight:UIImageSymbolWeightSemibold];
    [_play setImage:[UIImage systemImageNamed:_shownStop ? @"stop.fill" : _playing ? @"pause.fill" : @"play.fill" withConfiguration:c] forState:UIControlStateNormal];
}
- (void)setPlaying:(BOOL)playing {
    if (_playing == playing && _shownStop == (_stopOnly && playing) && [_play imageForState:UIControlStateNormal]) return;
    _playing = playing;
    _shownStop = _stopOnly && playing;
    [self applyPlayIcon];
}
@end

// Control Center doesn't reliably send viewWillAppear or controlCenterWillPresent to module controllers, so the
// view itself says when it lands in (or leaves) a window: the pages fill as Control Center opens, not on a tap.
@interface MSPlayerRootView : UIView
@property (nonatomic, copy) void (^windowChanged)(BOOL inWindow);
@end
@implementation MSPlayerRootView
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.windowChanged) self.windowChanged(self.window != nil);
}
@end

@interface MSPlayerViewController : UIViewController <CCUIContentModuleContentViewController, UIScrollViewDelegate>
@property (nonatomic, weak) id contentModuleContext;
@end

@implementation MSPlayerViewController {
    UIView *_mixer;
    UIScrollView *_scroll;
    UIPageControl *_dots;
    UILabel *_empty;
    UIView *_output;
    UIButton *_mixerButton; // opens the volume mixer, the same as a long press
    NSMutableArray<MSPlayerPage *> *_pages;
    NSArray<NSString *> *_order;
    NSTimer *_timer;
    BOOL _pendingStop;
    NSUInteger _stopGen;
    NSInteger _pageIndex; // the page the user is on, kept across size changes (mixer open/close)
    int _hiddenTicks;
}

static Class bridge(void) { return NSClassFromString(@"MSMediaBridge"); }

- (void)loadView {
    MSPlayerRootView *v = [MSPlayerRootView new];
    __weak typeof(self) weakSelf = self;
    v.windowChanged = ^(BOOL inWindow) { if (inWindow) [weakSelf appear]; else [weakSelf deferStop]; };
    self.view = v;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    self.view.clipsToBounds = YES;
    _pages = [NSMutableArray array];
    _scroll = [UIScrollView new];
    _scroll.pagingEnabled = YES;
    _scroll.showsHorizontalScrollIndicator = NO;
    _scroll.delegate = self;
    [self.view addSubview:_scroll];
    _dots = [UIPageControl new];
    _dots.userInteractionEnabled = NO;
    _dots.hidesForSinglePage = YES;
    [self.view addSubview:_dots];
    _empty = [UILabel new];
    _empty.text = @"Not Playing";
    _empty.textAlignment = NSTextAlignmentCenter;
    _empty.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    _empty.textColor = [UIColor colorWithWhite:1 alpha:0.6];
    [self.view addSubview:_empty];
    // output and mixer buttons for when nothing is playing (each page has its own pair)
    _output = [self makeOutput];
    if (_output) [self.view addSubview:_output];
    _mixerButton = [self makeMixerButton];
    if (_mixerButton) [self.view addSubview:_mixerButton];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    _scroll.frame = b;
    _empty.frame = b;
    if (b.size.width > 0 && b.size.height > 0) {
        MSPlayerMetrics m = MSPlayerMetricsForSize(b.size);
        _dots.transform = CGAffineTransformIdentity;
        _dots.frame = CGRectMake(0, 0, b.size.width, 12);
        _dots.transform = CGAffineTransformMakeScale(0.6, 0.6);
        _dots.center = CGPointMake(b.size.width / 2, b.size.height - m.dotMargin); // off the bottom edge, under the buttons
        // the glyph sits as far from the top as from the side, inside the module's rounded corner
        // the module's own pair shows only while there are no pages (Not Playing); each page has its own
        CGFloat btnX = b.size.width - m.btnInset - m.btnSide;
        _output.frame = CGRectMake(btnX, m.btnInset, m.btnSide, m.btnSide);
        _mixerButton.frame = CGRectMake(btnX, m.btnInset + m.btnStep, m.btnSide, m.btnSide);
    }
    _output.hidden = _mixerButton.hidden = _pages.count > 0;
    if (!_mixer.superview) { // the expanded mixer has its own
        [self.view bringSubviewToFront:_output];
        if (_mixerButton) [self.view bringSubviewToFront:_mixerButton];
    }
    [self layoutPages];
    if (_pages.count && _scroll.contentOffset.x == 0) [self updateDots];
}

- (void)layoutPages {
    CGSize s = _scroll.bounds.size;
    for (NSUInteger i = 0; i < _pages.count; i++) _pages[i].frame = CGRectMake(i * s.width, 0, s.width, s.height);
    _scroll.contentSize = CGSizeMake(s.width * _pages.count, s.height);
    // a size change (the mixer opening or closing) left the offset where UIScrollView put it, often page 0
    if (s.width > 0 && _pages.count && !_scroll.isDragging && !_scroll.isDecelerating) {
        NSInteger i = MAX(0, MIN(_pageIndex, (NSInteger)_pages.count - 1));
        if (fabs(_scroll.contentOffset.x - i * s.width) > 0.5) _scroll.contentOffset = CGPointMake(i * s.width, 0);
    }
}

- (void)reloadData {
    Class br = bridge();
    NSArray *data = br ? ((NSArray *(*)(id, SEL))objc_msgSend)(br, NSSelectorFromString(@"pages")) : @[];
    NSMutableArray *order = [NSMutableArray array];
    for (NSDictionary *d in data) [order addObject:d[@"bundleID"]];
    // Rebuild only when the set of apps changes, keeping the page the user is on (same app, not same index).
    if (![order isEqualToArray:_order ?: @[]]) {
        NSString *current = [self currentBundle];
        for (UIView *v in _pages) [v removeFromSuperview];
        [_pages removeAllObjects];
        for (NSString *b in order) {
            MSPlayerPage *p = [MSPlayerPage new];
            p.bundleID = b;
            [p.play addTarget:self action:@selector(playTapped:) forControlEvents:UIControlEventTouchUpInside];
            [p.prev addTarget:self action:@selector(prevTapped:) forControlEvents:UIControlEventTouchUpInside];
            [p.next addTarget:self action:@selector(nextTapped:) forControlEvents:UIControlEventTouchUpInside];
            p.output = [self makeOutputFor:b];
            p.mixerButton = [self makeMixerButton];
            // tap the artwork to open the app
            p.art.userInteractionEnabled = YES;
            p.art.accessibilityIdentifier = [@"open-" stringByAppendingString:b];
            [p.art addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(artTapped:)]];
            [_scroll addSubview:p];
            [_pages addObject:p];
        }
        _order = [order copy];
        [self layoutPages];
        NSUInteger idx = current ? [order indexOfObject:current] : NSNotFound;
        _pageIndex = idx != NSNotFound ? (NSInteger)idx : 0;
        _scroll.contentOffset = CGPointMake(_pageIndex * _scroll.bounds.size.width, 0);
        _dots.numberOfPages = order.count;
    }
    _empty.hidden = order.count > 0;
    _output.hidden = _mixerButton.hidden = order.count > 0;
    for (NSUInteger i = 0; i < data.count && i < _pages.count; i++) {
        NSDictionary *d = data[i];
        MSPlayerPage *p = _pages[i];
        [p setAppName:d[@"name"]];
        p.title.text = [d[@"title"] length] ? d[@"title"] : d[@"name"];
        p.artist.text = d[@"artist"] ?: @"";
        p.stopOnly = d[@"canPause"] && ![d[@"canPause"] boolValue];
        p.playing = [d[@"playing"] boolValue];
        [p setSkipBack:[d[@"skipBack"] integerValue] forward:[d[@"skipForward"] integerValue]];
        double du = [d[@"duration"] doubleValue];
        p.fraction = du > 0 ? [d[@"elapsed"] doubleValue] / du : -1;
        NSData *art = d[@"artwork"];
        NSUInteger h = art ? art.hash ^ art.length : (NSUInteger)p.bundleID.hash;
        if (h != p.artHash) {
            p.artHash = h;
            UIImage *img = art ? [UIImage imageWithData:art] : nil;
            if (!img && br) img = ((UIImage *(*)(id, SEL, NSString *))objc_msgSend)(br, NSSelectorFromString(@"iconFor:"), p.bundleID);
            p.art.image = img;
        }
    }
    [self updateDots];
}

- (UIView *)makeOutputFor:(NSString *)app {
    SEL oba = NSSelectorFromString(@"outputButton:forApp:");
    if (app && [bridge() respondsToSelector:oba]) return ((UIView *(*)(id, SEL, CGFloat, NSString *))objc_msgSend)(bridge(), oba, 36, app);
    return [self makeOutput];
}
- (UIView *)makeOutput {
    SEL ob = NSSelectorFromString(@"outputButton:");
    return [bridge() respondsToSelector:ob] ? ((UIView *(*)(id, SEL, CGFloat))objc_msgSend)(bridge(), ob, 36) : nil;
}
- (UIButton *)makeMixerButton {
    SEL mb = NSSelectorFromString(@"mixerButton:");
    UIButton *b = [bridge() respondsToSelector:mb] ? ((UIButton *(*)(id, SEL, CGFloat))objc_msgSend)(bridge(), mb, 36) : nil;
    [b addTarget:self action:@selector(mixerTapped) forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (NSString *)currentBundle {
    if (!_pages.count || _scroll.bounds.size.width <= 0) return nil;
    NSInteger i = lround(_scroll.contentOffset.x / _scroll.bounds.size.width);
    if (i < 0 || i >= (NSInteger)_pages.count) return nil;
    return _pages[i].bundleID;
}

- (void)updateDots {
    if (_scroll.bounds.size.width > 0) _dots.currentPage = lround(_scroll.contentOffset.x / _scroll.bounds.size.width);
}
- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if ((scrollView.isDragging || scrollView.isDecelerating) && scrollView.bounds.size.width > 0)
        _pageIndex = lround(scrollView.contentOffset.x / scrollView.bounds.size.width);
    [self updateDots];
}
- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    if (scrollView.bounds.size.width > 0) _pageIndex = lround(scrollView.contentOffset.x / scrollView.bounds.size.width);
}

- (MSPlayerPage *)pageFor:(UIView *)v {
    while (v && ![v isKindOfClass:MSPlayerPage.class]) v = v.superview;
    return (MSPlayerPage *)v;
}
- (void)send:(unsigned int)cmd from:(UIView *)sender {
    MSPlayerPage *p = [self pageFor:sender];
    Class br = bridge();
    if (!p.bundleID || !br) return;
    ((void (*)(id, SEL, unsigned int, NSString *))objc_msgSend)(br, NSSelectorFromString(@"send:toApp:"), cmd, p.bundleID);
    [[UIImpactFeedbackGenerator.alloc initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    if (cmd <= 2) p.playing = !p.playing; // the bridge records the pressed state; show it now
}
- (void)playTapped:(UIButton *)b { MSPlayerPage *p = [self pageFor:b]; [self send:(p.playing ? 1 : 0) from:b]; }
- (void)prevTapped:(UIButton *)b { [self send:([self pageFor:b].skipBack > 0 ? 18 : 5) from:b]; }
- (void)artTapped:(UITapGestureRecognizer *)gr {
    MSPlayerPage *p = [self pageFor:gr.view];
    Class br = bridge();
    // from: lets Mixer open it through this module's Control Center context, which asks to unlock first when locked
    SEL openFrom = NSSelectorFromString(@"openApp:from:"), open = NSSelectorFromString(@"openApp:");
    if (!p.bundleID) return;
    if ([br respondsToSelector:openFrom]) ((void (*)(id, SEL, NSString *, UIView *))objc_msgSend)(br, openFrom, p.bundleID, gr.view);
    else if ([br respondsToSelector:open]) ((void (*)(id, SEL, NSString *))objc_msgSend)(br, open, p.bundleID);
}
- (void)nextTapped:(UIButton *)b { [self send:([self pageFor:b].skipForward > 0 ? 17 : 4) from:b]; }

- (void)start {
    if (_timer) return; // window attach, viewWillAppear and controlCenterWillPresent can all arrive for one opening
    Class br = bridge();
    if ([br respondsToSelector:NSSelectorFromString(@"controlCenterWillPresent")])
        ((void (*)(id, SEL))objc_msgSend)(br, NSSelectorFromString(@"controlCenterWillPresent"));
    _hiddenTicks = 0;
    [self reloadData];
    // Control Center opens on the first app (the newest stream, as Mixer orders them)
    _pageIndex = 0;
    _scroll.contentOffset = CGPointZero;
    [self updateDots];
    // common modes: a default-mode timer doesn't fire while the Control Center pull-down is still being dragged
    _timer = [NSTimer timerWithTimeInterval:0.5 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
    // and one quick follow-up for what Mixer fetches when Control Center opens (song info, app list)
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (self->_timer) [self reloadData]; });
}
- (void)stop {
    if (!_timer) return;
    [_timer invalidate];
    _timer = nil;
    Class br = bridge();
    if ([br respondsToSelector:NSSelectorFromString(@"controlCenterDidDismiss")])
        ((void (*)(id, SEL))objc_msgSend)(br, NSSelectorFromString(@"controlCenterDidDismiss"));
}

// opening or closing the mixer makes Control Center send a close (viewDidDisappear or
// controlCenterDidDismiss) and an open (viewWillAppear or controlCenterWillPresent) a few ms apart. Treating that as
// Control Center closing and opening reset the page to the first app and Mixer's "Control Center is open"
// state, so every stop waits a moment and an open right after cancels it.
// SpringBoard's own answer to "is Control Center showing": 1 yes, 0 no, -1 unknown
- (int)ccShowing {
    Class br = bridge();
    SEL q = NSSelectorFromString(@"controlCenterShowing");
    return [br respondsToSelector:q] ? ((int (*)(id, SEL))objc_msgSend)(br, q) : -1;
}
- (void)deferStop {
    if (!_timer) return;
    _pendingStop = YES;
    [self checkStop:++_stopGen tries:0 after:0.35];
}
// a real close is often still animating at 0.35 s (Control Center "showing"); 0.6.2 gave up then and left
// Mixer thinking Control Center was open for ~2 s. Keep checking every 0.25 s for up to 2 s; stop as soon
// as it's gone. An appear in the meantime (the mixer case) cancels it.
- (void)checkStop:(NSUInteger)gen tries:(int)n after:(double)delay {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!self->_pendingStop || gen != self->_stopGen) return;
        int showing = [self ccShowing];
        if (showing == 1) {
            if (n < 8) [self checkStop:gen tries:n + 1 after:0.25];
            else self->_pendingStop = NO; // still up after 2 s: the mixer is open; the tick handles a later close
            return;
        }
        self->_pendingStop = NO;
        [self stop];
    });
}
// The refresh timer also stops itself once Control Center has been gone for 2 s, whatever the view events said
// (0.6.1 kept running from a respring onward: Control Center loads the module without ever showing it).
- (void)tick {
    int showing = [self ccShowing];
    if (showing == 0 || (showing == -1 && !self.view.window)) {
        if (++_hiddenTicks >= 4) { _pendingStop = NO; [self stop]; return; }
    } else _hiddenTicks = 0;
    [self reloadData];
}
- (void)appear {
    if (_pendingStop) { _pendingStop = NO; return; }
    [self start];
}
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self appear]; }
- (void)viewDidDisappear:(BOOL)animated { [super viewDidDisappear:animated]; [self deferStop]; }
- (void)controlCenterWillPresent { [self appear]; }
- (void)controlCenterDidDismiss { [self deferStop]; }

// The mixer button asks Control Center to expand the module, the same as a long press.
- (void)mixerTapped {
    id ctx = self.contentModuleContext;
    if ([ctx respondsToSelector:@selector(requestExpandModule)]) [ctx performSelector:@selector(requestExpandModule)];
}
// Long press: Control Center expands the module and it shows Mixer's mixer (MSMixerView, from the tweak).
- (CGFloat)preferredExpandedContentHeight { return MSExpandedHeight(self); }
- (CGFloat)preferredExpandedContentWidth { return MSExpandedWidth(self); }
- (BOOL)providesOwnPlatter { return NO; }
// UIKit hides a view controller's views on the lock screen unless it answers YES (Apple's modules all do)
- (BOOL)_canShowWhileLocked { return YES; }
- (BOOL)shouldBeginTransitionToExpandedContentModule { return NSClassFromString(@"MSMixerView") != nil; }
- (void)willTransitionToExpandedContentMode:(BOOL)expanded {
    if (expanded) {
        Class cls = NSClassFromString(@"MSMixerView");
        if (!cls) return;
        if (!_mixer) {
            _mixer = [[cls alloc] initWithFrame:self.view.bounds];
            _mixer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        }
        if (_mixer.superview != self.view) [self.view addSubview:_mixer];
        _mixer.frame = self.view.bounds;
        _mixer.alpha = 0;
        [self.view bringSubviewToFront:_mixer];
        [UIView animateWithDuration:0.2 animations:^{ self->_mixer.alpha = 1; self->_scroll.alpha = 0; self->_dots.alpha = 0; self->_output.alpha = 0; self->_mixerButton.alpha = 0; }];
        if ([_mixer respondsToSelector:@selector(msModuleDidExpand)]) [(id)_mixer performSelector:@selector(msModuleDidExpand)];
    } else {
        if ([_mixer respondsToSelector:@selector(msModuleDidCollapse)]) [(id)_mixer performSelector:@selector(msModuleDidCollapse)];
        [UIView animateWithDuration:0.2 animations:^{ self->_mixer.alpha = 0; self->_scroll.alpha = 1; self->_dots.alpha = 1; self->_output.alpha = 1; self->_mixerButton.alpha = 1; }
                         completion:^(BOOL done) { [self->_mixer removeFromSuperview]; }];
    }
}
@end

@interface MSPlayerModule : NSObject <CCUIContentModule>
@end

@implementation MSPlayerModule {
    MSPlayerViewController *_vc;
    id _context;
}
- (void)setContentModuleContext:(id)context {
    _context = context;
    _vc.contentModuleContext = context;
}
- (UIViewController <CCUIContentModuleContentViewController> *)contentViewController {
    if (!_vc) { _vc = [MSPlayerViewController new]; _vc.contentModuleContext = _context; }
    return _vc;
}
- (UIViewController *)backgroundViewController { return nil; }
@end
