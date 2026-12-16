// Settings > App Audio: each app's output and microphone (iOS 17+) and volume, set whether or not it has played. Mixer in
// SpringBoard keeps both by bundle ID and the audio part uses them when the app's audio starts.
//
// The list and the per-app page are AltList's (ATLApplicationListSubcontrollerController and
// ATLApplicationListSubcontroller). AltList is optional, so the two classes are made at run time from the
// template classes below; without AltList the row isn't shown.
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <notify.h>
#import <objc/runtime.h>
#import <objc/message.h>

#define MSA_CMDDIR "/var/mobile/Library/Caches/com.goldenappleguy.mixer/cmd"

// One request to Mixer in SpringBoard, as mixerctl sends it; nil if it doesn't answer within the wait.
static NSString *MSARequest(NSArray<NSString *> *args, double wait) {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:@MSA_CMDDIR withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *rid = [NSString stringWithFormat:@"prefs-%u", arc4random()];
    NSString *req = [@MSA_CMDDIR stringByAppendingFormat:@"/%@.plist", rid];
    NSString *rep = [@MSA_CMDDIR stringByAppendingFormat:@"/%@.reply.plist", rid];
    if (![@{@"args": args} writeToFile:req atomically:YES]) return nil;
    notify_post("com.goldenappleguy.mixer/cmd");
    for (int i = 0; i < wait / 0.02; i++) {
        usleep(20000);
        NSDictionary *r = [NSDictionary dictionaryWithContentsOfFile:rep];
        if (!r) continue;
        [fm removeItemAtPath:rep error:nil];
        return [r[@"code"] intValue] == 0 ? (r[@"out"] ?: @"") : nil;
    }
    [fm removeItemAtPath:req error:nil];
    return nil;
}
static void MSASend(NSArray<NSString *> *args) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ MSARequest(args, 3); });
}

// What Mixer has: the top volume (above 100% with Volume Boost), whether per-app output works here, and the apps set.
// Read once each time the list opens, off the main thread; changes made here are kept as made (a read can come back
// before Mixer has handled a change sent just before it).
static double msaTop = 1.0;
static BOOL msaOutputs;
static BOOL msaMics; // the microphone choice works here (iOS 17+)
static NSMutableDictionary<NSString *, NSString *> *msaMic; // app -> phone | headset (absent = default)
static NSMutableDictionary<NSString *, NSNumber *> *msaVolumes;
static NSMutableSet<NSString *> *msaSpeaker;
static NSMutableSet<NSString *> *msaChanged; // apps changed here since the last read
static NSUInteger msaLoadGen;
static void MSAReset(void) {
    msaVolumes = [NSMutableDictionary dictionary];
    msaSpeaker = [NSMutableSet set];
    msaMic = [NSMutableDictionary dictionary];
    msaChanged = [NSMutableSet set];
    BOOL ios17 = NO;
    if (@available(iOS 17.0, *)) ios17 = YES;
    msaOutputs = ios17; // until Mixer says otherwise
    msaMics = NO; // until Mixer says it works
}
static void MSALoad(void (^done)(void)) {
    NSUInteger gen = ++msaLoadGen;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *out = MSARequest(@[@"appaudio"], 2);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gen != msaLoadGen || !out) return;
            for (NSString *line in [out componentsSeparatedByString:@"\n"]) {
                NSArray *w = [line componentsSeparatedByString:@" "];
                if (w.count >= 4 && [w[0] isEqualToString:@"top"]) {
                    msaTop = MAX(1.0, [w[1] doubleValue]);
                    msaOutputs = [w[3] boolValue];
                    msaMics = w.count >= 6 && [w[5] boolValue];
                    continue;
                }
                if (w.count < 3 || [msaChanged containsObject:w[0]]) continue;
                msaVolumes[w[0]] = @([w[1] doubleValue]);
                if ([w[2] isEqualToString:@"speaker"]) [msaSpeaker addObject:w[0]];
                if (w.count >= 4 && ([w[3] isEqualToString:@"phone"] || [w[3] isEqualToString:@"headset"])) msaMic[w[0]] = w[3];
            }
            if (done) done();
        });
    });
}
static NSString *MSAPreview(NSString *app) {
    NSMutableArray *parts = [NSMutableArray array];
    if (msaOutputs && [msaSpeaker containsObject:app]) [parts addObject:@"iPhone Speaker"];
    if (msaMics && msaMic[app]) [parts addObject:[msaMic[app] isEqualToString:@"phone"] ? @"iPhone Mic" : @"Headphone Mic"];
    NSNumber *v = msaVolumes[app];
    if (v && fabs(v.doubleValue - 1.0) > 0.004) [parts addObject:[NSString stringWithFormat:@"%ld%%", lround(v.doubleValue * 100)]];
    return [parts componentsJoinedByString:@", "];
}

// ---- the list: every app, with its settings beside it
@interface MSAppAudioListTemplate : PSListController
@end
@implementation MSAppAudioListTemplate
- (Class)msaBase { return NSClassFromString(@"ATLApplicationListSubcontrollerController"); }
- (void)viewDidLoad {
    MSAReset();
    struct objc_super sup = {self, [self msaBase]};
    ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, _cmd);
    __weak PSListController *weakSelf = self;
    MSALoad(^{ [weakSelf reloadSpecifiers]; });
}
- (void)prepareForPopulatingSections {
    if (!msaVolumes) MSAReset();
    SEL setSub = NSSelectorFromString(@"setSubcontrollerClass:");
    if ([self respondsToSelector:setSub]) ((void (*)(id, SEL, Class))objc_msgSend)(self, setSub, NSClassFromString(@"MSAppAudioController"));
    struct objc_super sup = {self, [self msaBase]};
    ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, _cmd);
}
- (NSString *)previewStringForApplicationWithIdentifier:(NSString *)app { return MSAPreview(app); }
// back from an app's page: its row shows the settings as set there
- (void)viewWillAppear:(BOOL)animated {
    struct objc_super sup = {self, [self msaBase]};
    ((void (*)(struct objc_super *, SEL, BOOL))objc_msgSendSuper)(&sup, _cmd, animated);
    if (self.navigationController.topViewController == self && msaChanged.count) [self reloadSpecifiers];
}
@end

// ---- one app's page: Output (iOS 17+) and Volume
@interface MSAppAudioTemplate : PSListController
@end
@implementation MSAppAudioTemplate
- (NSString *)msaApp {
    NSString *app = nil;
    SEL s = NSSelectorFromString(@"applicationID");
    if ([self respondsToSelector:s]) app = ((NSString *(*)(id, SEL))objc_msgSend)(self, s);
    return app ?: [self.specifier propertyForKey:@"applicationIdentifier"];
}
// read what Mixer has, then show it: opened on its own (Open App Audio) nothing has read it yet, and settings changed
// elsewhere since the list was read show too
- (void)viewDidLoad {
    struct objc_super sup = {self, NSClassFromString(@"ATLApplicationListSubcontroller")};
    ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, _cmd);
    if (!msaVolumes) MSAReset();
    __weak PSListController *weakSelf = self;
    MSALoad(^{ [weakSelf reloadSpecifiers]; });
}
- (NSArray *)specifiers {
    NSMutableArray *specs = [self valueForKey:@"_specifiers"];
    if (specs) return specs;
    if (!msaVolumes) MSAReset();
    specs = [NSMutableArray array];
    if (msaOutputs) {
        PSSpecifier *g = [PSSpecifier groupSpecifierWithName:@"Output"];
        [g setProperty:@"Phone Output follows the phone's output: headphones, a car, AirPlay. iPhone Speaker plays from the phone at the same time." forKey:@"footerText"];
        [specs addObject:g];
        PSSpecifier *seg = [PSSpecifier preferenceSpecifierNamed:@"Output" target:self set:@selector(msaSetOutput:specifier:) get:@selector(msaOutput:) detail:nil cell:PSSegmentCell edit:nil];
        ((void (*)(id, SEL, id, id))objc_msgSend)(seg, NSSelectorFromString(@"setValues:titles:"), @[@"phone", @"speaker"], @[@"Phone Output", @"iPhone Speaker"]);
        [seg setProperty:@"output" forKey:@"key"];
        [specs addObject:seg];
    }
    if (msaMics) {
        PSSpecifier *mg = [PSSpecifier groupSpecifierWithName:@"Microphone"];
        [mg setProperty:@"With Bluetooth headphones. iPhone keeps full-quality sound in the headphones, about 0.3 seconds behind. Default follows Use iPhone Microphone." forKey:@"footerText"];
        [specs addObject:mg];
        PSSpecifier *mseg = [PSSpecifier preferenceSpecifierNamed:@"Microphone" target:self set:@selector(msaSetMic:specifier:) get:@selector(msaMic:) detail:nil cell:PSSegmentCell edit:nil];
        ((void (*)(id, SEL, id, id))objc_msgSend)(mseg, NSSelectorFromString(@"setValues:titles:"), @[@"default", @"phone", @"headset"], @[@"Default", @"iPhone Mic", @"Headphones"]);
        [mseg setProperty:@"mic" forKey:@"key"];
        [specs addObject:mseg];
    }
    PSSpecifier *g = [PSSpecifier groupSpecifierWithName:@"Volume"];
    [g setProperty:@"Used when the app plays, whether or not it has played yet." forKey:@"footerText"];
    [specs addObject:g];
    PSSpecifier *slider = [PSSpecifier preferenceSpecifierNamed:@"Volume" target:self set:@selector(msaSetVolume:specifier:) get:@selector(msaVolume:) detail:nil cell:PSSliderCell edit:nil];
    [slider setProperty:@0 forKey:@"min"];
    [slider setProperty:@(lround(msaTop * 100)) forKey:@"max"];
    [slider setProperty:@YES forKey:@"showValue"];
    [slider setProperty:@"%" forKey:@"valueSuffix"];
    [slider setProperty:@0 forKey:@"decimals"];
    [slider setProperty:@"volume" forKey:@"key"];
    Class cell = NSClassFromString(@"MSIntegerSliderCell");
    if (cell) [slider setProperty:cell forKey:@"cellClass"];
    [specs addObject:slider];
    [self setValue:specs forKey:@"_specifiers"];
    return specs;
}
- (id)msaOutput:(PSSpecifier *)s { return [msaSpeaker containsObject:self.msaApp] ? @"speaker" : @"phone"; }
- (void)msaSetOutput:(id)value specifier:(PSSpecifier *)s {
    NSString *app = self.msaApp;
    if (!app) return;
    BOOL spk = [value isEqual:@"speaker"];
    [msaChanged addObject:app];
    if (spk) [msaSpeaker addObject:app]; else [msaSpeaker removeObject:app];
    MSASend(@[@"appaudio", app, @"output", spk ? @"speaker" : @"phone"]);
}
- (id)msaMic:(PSSpecifier *)s { return msaMic[self.msaApp] ?: @"default"; }
- (void)msaSetMic:(id)value specifier:(PSSpecifier *)s {
    NSString *app = self.msaApp;
    if (!app || ![value isKindOfClass:NSString.class]) return;
    [msaChanged addObject:app];
    if ([value isEqualToString:@"default"]) [msaMic removeObjectForKey:app]; else msaMic[app] = value;
    MSASend(@[@"appaudio", app, @"mic", value]);
}
- (id)msaVolume:(PSSpecifier *)s { return @(lround([msaVolumes[self.msaApp] ?: @1 doubleValue] * 100)); }
- (void)msaSetVolume:(id)value specifier:(PSSpecifier *)s {
    NSString *app = self.msaApp;
    if (!app) return;
    double v = round([value doubleValue]) / 100.0;
    msaVolumes[app] = @(v);
    [msaChanged addObject:app];
    // while dragging: only the last value of a quick run goes out
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(msaSendVolume) object:nil];
    [self performSelector:@selector(msaSendVolume) withObject:nil afterDelay:0.15];
}
- (void)msaSendVolume {
    NSString *app = self.msaApp;
    if (app) MSASend(@[@"appaudio", app, @"volume", [NSString stringWithFormat:@"%.2f", [msaVolumes[app] ?: @1 doubleValue]]]);
}
@end

// Makes MSAppAudioListController and MSAppAudioController from AltList's classes and the templates' methods
static void MSACopyMethods(Class from, Class to) {
    unsigned n = 0;
    Method *ms = class_copyMethodList(from, &n);
    for (unsigned i = 0; i < n; i++) class_addMethod(to, method_getName(ms[i]), method_getImplementation(ms[i]), method_getTypeEncoding(ms[i]));
    free(ms);
}
static Class MSAMake(NSString *baseName, const char *name, Class template) {
    Class base = NSClassFromString(baseName);
    if (!base) return nil;
    Class existing = objc_getClass(name);
    if (existing) return existing;
    Class cls = objc_allocateClassPair(base, name, 0);
    if (!cls) return nil;
    MSACopyMethods(template, cls);
    objc_registerClassPair(cls);
    return cls;
}
BOOL MSRegisterAppAudioControllers(void) {
    Class page = MSAMake(@"ATLApplicationListSubcontroller", "MSAppAudioController", MSAppAudioTemplate.class);
    Class list = MSAMake(@"ATLApplicationListSubcontrollerController", "MSAppAudioListController", MSAppAudioListTemplate.class);
    return page && list;
}
