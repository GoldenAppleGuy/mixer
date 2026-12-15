// Mixer settings: solo button appearance with a live preview rendered by the same shared
// CRButtonLook.h the tweak uses. This is a narrow port of ConfirmRotate Reborn's settings controller.
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSTableCell.h>
#import <notify.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "../CRButtonLook.h"

#define MS_DOMAIN CFSTR("com.goldenappleguy.mixer")
#define MS_CHANGED CFSTR("com.goldenappleguy.mixer/changed")

BOOL MSRegisterAppAudioControllers(void); // MSAppAudio.m
static BOOL msAppAudioReady; // AltList is there: Settings > App Audio can show
@interface MSRootListController : PSListController <UIColorPickerViewControllerDelegate>
- (void)refreshAppearanceRows;
@end

@interface PSListController ()
- (BOOL)containsSpecifier:(PSSpecifier *)specifier;
@end

static NSString *MSJailbreakRoot(void) {
    NSString *path = [NSBundle bundleForClass:[MSRootListController class]].bundlePath ?: @"";
    NSRange range = [path rangeOfString:@"/Library/PreferenceBundles/"];
    return range.location != NSNotFound ? [path substringToIndex:range.location] : @"/var/jb";
}

static id MSPref(NSString *key) {
    CFPreferencesAppSynchronize(MS_DOMAIN);
    return CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, MS_DOMAIN));
}

static void MSSetPrefs(NSDictionary *values) {
    for (NSString *key in values) CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)values[key], MS_DOMAIN);
    CFPreferencesAppSynchronize(MS_DOMAIN);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), MS_CHANGED, NULL, NULL, YES);
}

static NSString *MSLocalized(NSString *key) {
    return key;
}

@implementation MSRootListController {
    NSArray<PSSpecifier *> *_autoSoloOptions;
    NSArray<PSSpecifier *> *_autoSoloHides;
    NSArray<PSSpecifier *> *_chosenRows;
    NSString *_pickerKey;
}

#define kMSSelectedTitle MSLocalized(@"Selected")

static NSString *MSAppID(PSSpecifier *specifier) {
    if (specifier.cellType == PSGroupCell) return nil;
    return [specifier propertyForKey:@"applicationIdentifier"] ?: specifier.identifier;
}

static NSSet *MSSelectedApps(PSListController *controller) {
    id selection = nil;
    @try { selection = [controller valueForKey:@"_selectedApplications"]; } @catch (NSException *e) {}
    if ([selection isKindOfClass:[NSSet class]]) return selection;
    id saved = [controller readPreferenceValue:controller.specifier];
    return [saved isKindOfClass:[NSArray class]] ? [NSSet setWithArray:saved] : [NSSet set];
}

// The cell's own checked state: unlike setting the checkmark directly, it survives the cell being
// redrawn (AltList redraws rows as their icons load)
static void MSSetChecked(UITableViewCell *cell, BOOL checked) {
    if ([cell respondsToSelector:@selector(setChecked:)]) [(PSTableCell *)cell setChecked:checked];
    else cell.accessoryType = checked ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
}

static BOOL MSIsSelectedGroup(PSSpecifier *specifier) {
    return specifier.cellType == PSGroupCell && [specifier.name isEqualToString:kMSSelectedTitle];
}

// Letter section an app belongs to (as AltList groups them)
static NSString *MSLetterFor(PSSpecifier *specifier) {
    NSString *name = specifier.name.length ? [[specifier.name substringToIndex:1] uppercaseString] : @"#";
    unichar c = [name characterAtIndex:0];
    return (c >= 'A' && c <= 'Z') ? name : @"#";
}

static NSArray *MSSelectedFirst(PSListController *controller, NSArray<PSSpecifier *> *specifiers) {
    NSSet *selectedIDs = MSSelectedApps(controller);
    if (selectedIDs.count == 0) return specifiers;
    NSMutableArray *selected = [NSMutableArray array], *rest = [NSMutableArray array];
    for (PSSpecifier *specifier in specifiers) {
        NSString *app = MSAppID(specifier);
        if (app && [selectedIDs containsObject:app]) [selected addObject:specifier];
        else [rest addObject:specifier];
    }
    if (selected.count == 0) return specifiers;
    NSMutableArray *result = [NSMutableArray arrayWithObject:[PSSpecifier groupSpecifierWithName:kMSSelectedTitle]];
    [result addObjectsFromArray:[selected sortedArrayUsingComparator:^NSComparisonResult(PSSpecifier *a, PSSpecifier *b) {
        return [a.name localizedCaseInsensitiveCompare:b.name];
    }]];
    for (NSUInteger i = 0; i < rest.count; i++) { // drop letter groups left empty
        PSSpecifier *specifier = rest[i];
        BOOL emptyGroup = specifier.cellType == PSGroupCell && (i + 1 == rest.count || ((PSSpecifier *)rest[i + 1]).cellType == PSGroupCell);
        if (!emptyGroup) [result addObject:specifier];
    }
    return result;
}

// Inserts an app in its section (creating the section if needed), sorted by name. Positions are always
// taken from the current list: each insert or remove can replace PSListController's array.
static void MSInsertSorted(PSListController *controller, PSSpecifier *app, BOOL intoSelected) {
    NSMutableArray<PSSpecifier *> *all = [controller valueForKey:@"_specifiers"];
    NSString *title = intoSelected ? kMSSelectedTitle : MSLetterFor(app);
    NSUInteger groupIndex = NSNotFound;
    for (NSUInteger i = 0; i < all.count; i++) {
        if (all[i].cellType == PSGroupCell && [all[i].name isEqualToString:title]) { groupIndex = i; break; }
    }
    if (groupIndex == NSNotFound) { // new section: Selected first, letters in order after it
        NSUInteger at = all.count;
        if (intoSelected) at = 0;
        else for (NSUInteger i = 0; i < all.count; i++) {
            if (all[i].cellType == PSGroupCell && !MSIsSelectedGroup(all[i]) && [all[i].name compare:title] == NSOrderedDescending) { at = i; break; }
        }
        PSSpecifier *newGroup = [PSSpecifier groupSpecifierWithName:title];
        [controller insertSpecifier:newGroup atIndex:at animated:YES];
        all = [controller valueForKey:@"_specifiers"]; // inserting can replace the array: read it again
        groupIndex = [all indexOfObject:newGroup];
        if (groupIndex == NSNotFound) return;
    }
    NSUInteger at = groupIndex + 1;
    while (at < all.count && all[at].cellType != PSGroupCell && [all[at].name localizedCaseInsensitiveCompare:app.name] == NSOrderedAscending) at++;
    [controller insertSpecifier:app atIndex:at animated:YES];
}

static void MSToggleApp(PSListController *controller, PSSpecifier *app, Class base) {
    NSString *appID = MSAppID(app);
    BOOL select = ![MSSelectedApps(controller) containsObject:appID];
    struct objc_super sup = {controller, base};
    ((void (*)(struct objc_super *, SEL, NSNumber *, PSSpecifier *))objc_msgSendSuper)(&sup, @selector(setApplicationEnabled:specifier:), @(select), app);

    UITableView *table = controller.table;
    UISearchController *search = nil;
    @try { search = [controller valueForKey:@"_searchController"]; } @catch (NSException *e) {}
    if (search.isActive) { // searching: just the checkmark, results stay where they are
        NSIndexPath *path = [controller indexPathForSpecifier:app];
        if (path) MSSetChecked([table cellForRowAtIndexPath:path], select);
        return;
    }

    // Move: out of its section (dropping the section if left empty), into the other, in one animation
    NSMutableArray<PSSpecifier *> *all = [controller valueForKey:@"_specifiers"];
    NSUInteger index = [all indexOfObject:app];
    if (index == NSNotFound) return;
    [table beginUpdates];
    PSSpecifier *group = nil;
    for (NSInteger i = index - 1; i >= 0; i--) if (all[i].cellType == PSGroupCell) { group = all[i]; break; }
    BOOL alone = group && (index + 1 == all.count || all[index + 1].cellType == PSGroupCell) && all[index - 1] == group;
    [controller removeSpecifier:app animated:YES];
    if (alone) [controller removeSpecifier:group animated:YES];
    MSInsertSorted(controller, app, select);
    [table endUpdates];
}

static void MSRegisterSelectedFirstListController(void) {
    Class base = NSClassFromString(@"ATLApplicationListMultiSelectionController");
    if (!base || NSClassFromString(@"MSSelectedFirstListController")) return;
    Class cls = objc_allocateClassPair(base, "MSSelectedFirstListController", 0);
    if (!cls) return;

    // The list as AltList builds it, with the selected apps moved to the top
    SEL sel = @selector(specifiers);
    IMP imp = imp_implementationWithBlock(^NSArray *(PSListController *controller) {
        struct objc_super sup = {controller, base};
        NSArray *specifiers = ((NSArray *(*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, sel);
        if (specifiers.count && objc_getAssociatedObject(controller, @selector(specifiers)) != specifiers) {
            NSArray *ordered = MSSelectedFirst(controller, specifiers);
            if (ordered != specifiers) {
                [controller setValue:[ordered mutableCopy] forKey:@"_specifiers"];
                specifiers = [controller valueForKey:@"_specifiers"];
            }
            objc_setAssociatedObject(controller, @selector(specifiers), specifiers, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return specifiers;
    });
    class_addMethod(cls, sel, imp, method_getTypeEncoding(class_getInstanceMethod(base, sel)));

    // Plain rows instead of switches
    SEL cellType = @selector(cellTypeForApplicationCells);
    if (class_getInstanceMethod(base, cellType)) {
        class_addMethod(cls, cellType, imp_implementationWithBlock(^NSInteger(id controller) { return PSListItemCell; }),
                        method_getTypeEncoding(class_getInstanceMethod(base, cellType)));
    }

    // Checkmark on selected apps
    SEL cellForRow = @selector(tableView:cellForRowAtIndexPath:);
    class_addMethod(cls, cellForRow, imp_implementationWithBlock(^UITableViewCell *(PSListController *controller, UITableView *table, NSIndexPath *path) {
        struct objc_super sup = {controller, base};
        UITableViewCell *cell = ((UITableViewCell *(*)(struct objc_super *, SEL, UITableView *, NSIndexPath *))objc_msgSendSuper)(&sup, cellForRow, table, path);
        NSString *app = MSAppID([controller specifierAtIndexPath:path]);
        if (app) MSSetChecked(cell, [MSSelectedApps(controller) containsObject:app]);
        return cell;
    }), method_getTypeEncoding(class_getInstanceMethod(base, cellForRow)));

    // Tapping an app toggles it
    SEL didSelect = @selector(tableView:didSelectRowAtIndexPath:);
    class_addMethod(cls, didSelect, imp_implementationWithBlock(^(PSListController *controller, UITableView *table, NSIndexPath *path) {
        PSSpecifier *specifier = [controller specifierAtIndexPath:path];
        if (!MSAppID(specifier)) {
            struct objc_super sup = {controller, base};
            ((void (*)(struct objc_super *, SEL, UITableView *, NSIndexPath *))objc_msgSendSuper)(&sup, didSelect, table, path);
            return;
        }
        [table deselectRowAtIndexPath:path animated:YES];
        MSToggleApp(controller, specifier, base);
    }), method_getTypeEncoding(class_getInstanceMethod(base, didSelect)));

    objc_registerClassPair(cls);
}

+ (void)initialize {
    if (self == [MSRootListController class]) {
        dlopen([MSJailbreakRoot() stringByAppendingPathComponent:@"Library/Frameworks/AltList.framework/AltList"].fileSystemRepresentation, RTLD_NOW);
        MSRegisterSelectedFirstListController();
        msAppAudioReady = MSRegisterAppAudioControllers();
    }
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *specifiers = [[self loadSpecifiersFromPlistName:@"Root" target:self] mutableCopy];
        NSArray *(^matching)(NSString *, NSString *) = ^NSArray *(NSString *property, NSString *value) {
            return [specifiers filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(PSSpecifier *specifier, NSDictionary *bindings) {
                return [[specifier propertyForKey:property] isEqualToString:value];
            }]];
        };
        _autoSoloOptions = matching(@"dependsOn", @"AutoSolo");
        _autoSoloHides = matching(@"hiddenBy", @"AutoSolo");
        PSSpecifier *autoSolo = matching(@"key", @"AutoSolo").firstObject;
        BOOL on = autoSolo && [[self readPreferenceValue:autoSolo] boolValue];
        [specifiers removeObjectsInArray:on ? _autoSoloHides : _autoSoloOptions];
        // Chosen Apps shows only while Mix is set to Chosen Apps
        _chosenRows = matching(@"dependsOn", @"MixMode");
        PSSpecifier *mode = matching(@"key", @"MixMode").firstObject;
        if (!(mode && [[self readPreferenceValue:mode] boolValue])) [specifiers removeObjectsInArray:_chosenRows];
        // rows for outputs that exist only on iOS 17 and later (per-app speaker output)
        BOOL ios17 = NO;
        if (@available(iOS 17.0, *)) ios17 = YES;
        if (!ios17) [specifiers removeObjectsInArray:matching(@"minOS", @"17")];
        if (!ios17) for (PSSpecifier *g in matching(@"label", @"Volume Boost")) {
            NSString *f = [g propertyForKey:@"footerText"];
            NSRange r = [f rangeOfString:@"Speaker Boost raises"];
            NSRange end = r.location == NSNotFound ? r : [f rangeOfString:@"limiter. " options:0 range:NSMakeRange(r.location, f.length - r.location)];
            if (end.location != NSNotFound) [g setProperty:[f stringByReplacingCharactersInRange:NSMakeRange(r.location, NSMaxRange(end) - r.location) withString:@""] forKey:@"footerText"];
        }
        if (!msAppAudioReady) [specifiers removeObjectsInArray:matching(@"id", @"AppAudio")];
        for (PSSpecifier *g in matching(@"label", @"Volume Mixer")) { // App Audio: no output before iOS 17, nor without AltList
            NSString *f = [g propertyForKey:@"footerText"];
            if (!msAppAudioReady) f = [f stringByReplacingOccurrencesOfString:@" App Audio sets an app's volume and output before it plays." withString:@""];
            else if (!ios17) f = [f stringByReplacingOccurrencesOfString:@"volume and output before" withString:@"volume before"];
            if (f) [g setProperty:f forKey:@"footerText"];
        }
        PSSpecifier *ccGroup = matching(@"id", @"ControlCenterGroup").firstObject;
        NSString *footer = MSPlayerModuleFooter();
        if (ccGroup && footer) [ccGroup setProperty:footer forKey:@"footerText"];
        _specifiers = specifiers;
    }
    return _specifiers;
}

// Whether Mixer Player is in Control Center, from CCSupport's list of added modules: 1 yes, 0 no, -1 can't tell
static int MSPlayerModuleAdded(void) {
    NSString *rel = @"var/mobile/Library/ControlCenter/ModuleConfiguration_CCSupport.plist";
    for (NSString *dir in @[MSJailbreakRoot(), @"/"]) {
        NSDictionary *config = [NSDictionary dictionaryWithContentsOfFile:[dir stringByAppendingPathComponent:rel]];
        NSArray *added = config[@"module-identifiers"];
        if ([added isKindOfClass:NSArray.class]) return [added containsObject:@"com.goldenappleguy.mixer.playermodule"];
    }
    return -1;
}
static NSString *MSPlayerModuleFooter(void) {
    // the output volume modules are only installed on iOS 17 and later (see postinst)
    BOOL outputs = NO;
    if (@available(iOS 17.0, *)) outputs = YES;
    NSString *more = outputs ? MSLocalized(@" The output volume modules each set the level of one output.") : @"";
    switch (MSPlayerModuleAdded()) {
        case 1: return [MSLocalized(@"Mixer Player is in Control Center. It has the player pages and volume mixer.") stringByAppendingString:more];
        case 0: return [MSLocalized(@"Mixer Player isn't in Control Center yet. Add it there to get the player pages and volume mixer.") stringByAppendingString:more];
        default: return outputs ? nil : MSLocalized(@"The player pages and volume mixer are in the Mixer Player module, added in Control Center settings.");
    }
}

- (void)openControlCenter:(PSSpecifier *)specifier {
    // Settings ignores prefs: links to itself, so load Apple's Control Center page and push it here.
    NSBundle *b = [NSBundle bundleWithPath:@"/System/Library/PreferenceBundles/ControlCenterSettings.bundle"];
    Class cls = [b load] ? (b.principalClass ?: NSClassFromString(@"CCUISettingsListController")) : nil;
    if (![cls isSubclassOfClass:UIViewController.class]) return;
    UIViewController *vc = [cls new];
    if ([vc isKindOfClass:PSViewController.class]) {
        PSSpecifier *spec = [PSSpecifier preferenceSpecifierNamed:[b localizedStringForKey:@"CONTROL_CENTER" value:@"Control Center" table:@"ControlCenterSettings"]
                                                           target:nil set:nil get:nil detail:cls cell:PSLinkCell edit:nil];
        [spec setProperty:b.bundlePath forKey:@"lazy-bundle"];
        [(PSViewController *)vc setSpecifier:spec];
        [(PSViewController *)vc setRootController:self.rootController];
        [(PSViewController *)vc setParentController:self];
    }
    [self.navigationController pushViewController:vc animated:YES];
}

// back from Control Center settings, the footer may have changed
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshAppearanceRows];
    PSSpecifier *ccGroup = [self specifierForID:@"ControlCenterGroup"];
    NSString *footer = MSPlayerModuleFooter();
    if (ccGroup && footer && ![[ccGroup propertyForKey:@"footerText"] isEqualToString:footer]) {
        [ccGroup setProperty:footer forKey:@"footerText"];
        [self reloadSpecifier:ccGroup animated:NO];
    }
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    if ([[specifier propertyForKey:@"key"] isEqualToString:@"MixMode"]) {
        BOOL chosen = [value boolValue];
        if (!chosen && _chosenRows.count && [self containsSpecifier:_chosenRows.firstObject]) [self removeContiguousSpecifiers:_chosenRows animated:YES];
        if (chosen && _chosenRows.count && ![self containsSpecifier:_chosenRows.firstObject]) [self insertContiguousSpecifiers:_chosenRows afterSpecifier:specifier animated:YES];
        return;
    }
    if (![[specifier propertyForKey:@"key"] isEqualToString:@"AutoSolo"]) return;
    NSArray *show = [value boolValue] ? _autoSoloOptions : _autoSoloHides;
    NSArray *hide = [value boolValue] ? _autoSoloHides : _autoSoloOptions;
    if (hide.count && [self containsSpecifier:hide.firstObject]) [self removeContiguousSpecifiers:hide animated:YES];
    if (show.count && ![self containsSpecifier:show.firstObject]) [self insertContiguousSpecifiers:show afterSpecifier:specifier animated:YES];
    [self refreshAppearanceRows];
}

// Rows showing settings that change elsewhere redraw on any change.
- (void)refreshAppearanceRows {
    for (UITableViewCell *cell in self.table.visibleCells) {
        for (NSString *name in @[@"MSCountLinkCell", @"MSColorCell", @"MSPreviewCell"]) {
            if ([cell isKindOfClass:NSClassFromString(name)]) [(PSTableCell *)cell refreshCellContentsWithSpecifier:((PSTableCell *)cell).specifier];
        }
    }
}

#pragma mark - Colors

// Icon Color and Background rows: a menu of choices, "Custom…" opening the system color picker
- (void)chooseColor:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    BOOL background = [key isEqualToString:@"SoloBackground"];
    UIAlertController *menu = [UIAlertController alertControllerWithTitle:MSLocalized(specifier.name) message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    NSMutableArray<NSString *> *choices = [NSMutableArray arrayWithObject:background ? @"Blur" : @"Default"];
    if (!background) [choices addObjectsFromArray:CRPresetColorNames()];
    __weak typeof(self) weakSelf = self;
    for (NSString *choice in choices) {
        [menu addAction:[UIAlertAction actionWithTitle:MSLocalized([choice isEqualToString:@"Blur"] ? @"System Blur" : choice) style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            MSSetPrefs(@{key: choice});
            [weakSelf refreshAppearanceRows];
        }]];
    }
    [menu addAction:[UIAlertAction actionWithTitle:MSLocalized(@"Custom…") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf showColorPickerForKey:key title:specifier.name];
    }]];
    [menu addAction:[UIAlertAction actionWithTitle:MSLocalized(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    UITableViewCell *cell = [self cachedCellForSpecifier:specifier];
    menu.popoverPresentationController.sourceView = cell ?: self.view;
    menu.popoverPresentationController.sourceRect = cell ? cell.bounds : CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:menu animated:YES completion:nil];
}

- (void)showColorPickerForKey:(NSString *)key title:(NSString *)title {
    BOOL background = [key isEqualToString:@"SoloBackground"];
    NSString *hexKey = background ? @"SoloBackgroundColor" : @"SoloIconCustomColor";
    UIColorPickerViewController *picker = [UIColorPickerViewController new];
    picker.title = MSLocalized(title);
    picker.supportsAlpha = background;
    UIColor *current = CRColorFromHex(MSPref(hexKey));
    if (!current) current = background ? [[UIColor systemBackgroundColor] colorWithAlphaComponent:0.8] : [UIColor systemBlueColor];
    picker.selectedColor = current;
    picker.delegate = self;
    _pickerKey = key;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)colorPickerViewController:(UIColorPickerViewController *)picker didSelectColor:(UIColor *)color continuously:(BOOL)continuously {
    if (!_pickerKey) return;
    BOOL background = [_pickerKey isEqualToString:@"SoloBackground"];
    NSString *hex = CRHexFromColor(color, background);
    if (!hex) return;
    MSSetPrefs(@{_pickerKey: @"Custom", (background ? @"SoloBackgroundColor" : @"SoloIconCustomColor"): hex});
    [self refreshAppearanceRows];
}

- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)picker {
    _pickerKey = nil;
    [self refreshAppearanceRows];
}

static void MSSettingsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    MSRootListController *controller = (__bridge MSRootListController *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{ [controller refreshAppearanceRows]; });
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refreshAppearanceRows) name:UIApplicationDidBecomeActiveNotification object:nil];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self, MSSettingsChanged,
                                    MS_CHANGED, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self);
}


- (void)showTestButton:(PSSpecifier *)specifier {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.goldenappleguy.mixer/test"), NULL, NULL, YES);
}
@end

// Slider row whose value reads as a whole number, or with "decimals" places (plus an optional
// "valueSuffix", or "zeroText" for 0, from the specifier) at all times, and can be typed in with a long press. The slider's own value label
// sits inside the slider and is sized and laid out by it, so instead of covering it, that label's class
// is swapped for one that formats whatever text the slider sets (it prints decimals, on every change).
#import <Preferences/PSSliderTableCell.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#import <objc/message.h>

static char kMSFormatKey;   // label: block formatting a value
static char kMSWidthKey;    // label: width reserved for the value (widest text, larger font)
static char kMSReserveKey;  // slider: space kept free of the track (and knob) at the trailing end
static char kMSLeadingKey;  // slider: space kept free at the leading end, for an inline label
#define MS_VALUE_FONT_SIZE 16.0

@interface MSValueLabel : UILabel // no ivars: installed on an existing label with object_setClass
@end

@implementation MSValueLabel
// Wherever the slider puts this label, it goes at the trailing end in the space kept free of the track,
// sized for the widest value and centered vertically
- (void)setFrame:(CGRect)frame {
    NSNumber *width = objc_getAssociatedObject(self, &kMSWidthKey);
    if (width && self.superview) {
        CGFloat w = width.doubleValue, h = ceil(self.font.lineHeight) + 2, H = self.superview.bounds.size.height;
        frame = CGRectMake(self.superview.bounds.size.width - w, round((H - h) / 2), w, h);
    }
    [super setFrame:frame];
}

- (void)setText:(NSString *)text {
    NSString *(^format)(double) = objc_getAssociatedObject(self, &kMSFormatKey);
    NSScanner *scanner = [NSScanner scannerWithString:text ?: @""];
    double value;
    if (format && [scanner scanDouble:&value]) text = format(value);
    [super setText:text];
}
@end

// A subclass of the slider's own class, made at runtime, whose track (and so the knob) stops short of the
// trailing end by the reserved amount, and starts after the leading reserve (if any)
static Class MSPaddedSliderClass(Class base) {
    NSString *name = [@"MSPadded_" stringByAppendingString:NSStringFromClass(base)];
    Class cls = NSClassFromString(name);
    if (cls) return cls;
    cls = objc_allocateClassPair(base, name.UTF8String, 0);
    if (!cls) return base;
    SEL sel = @selector(trackRectForBounds:);
    IMP imp = imp_implementationWithBlock(^CGRect(UISlider *slider, CGRect bounds) {
        struct objc_super sup = {slider, base};
        CGRect rect = ((CGRect (*)(struct objc_super *, SEL, CGRect))objc_msgSendSuper)(&sup, sel, bounds);
        NSNumber *reserve = objc_getAssociatedObject(slider, &kMSReserveKey);
        if (reserve) {
            CGFloat maxX = bounds.size.width - reserve.doubleValue;
            if (CGRectGetMaxX(rect) > maxX) rect.size.width = MAX(0, maxX - rect.origin.x);
        }
        NSNumber *leading = objc_getAssociatedObject(slider, &kMSLeadingKey);
        if (leading && rect.origin.x < leading.doubleValue) {
            CGFloat maxX = CGRectGetMaxX(rect);
            rect.origin.x = leading.doubleValue;
            rect.size.width = MAX(0, maxX - rect.origin.x);
        }
        return rect;
    });
    class_addMethod(cls, sel, imp, method_getTypeEncoding(class_getInstanceMethod(base, sel)));
    objc_registerClassPair(cls);
    return cls;
}

@interface MSIntegerSliderCell : PSSliderTableCell
@end

// An "inlineLabel" property puts a title at the leading end of the row (e.g. "Delay"), for a slider that
// sits in a group with other rows rather than under its own header.
@implementation MSIntegerSliderCell {
    UILabel *_inlineLabel;
}

- (UISlider *)slider {
    return [self.control isKindOfClass:[UISlider class]] ? (UISlider *)self.control : nil;
}

- (NSInteger)decimals {
    return MAX(0, MIN(3, [[self.specifier propertyForKey:@"decimals"] integerValue]));
}

// The value rounded to the row's decimal places
- (double)roundedValue:(double)value {
    double scale = pow(10, [self decimals]);
    return round(value * scale) / scale;
}

// The number alone, with the phone's decimal separator
- (NSString *)numberText:(double)value {
    NSNumberFormatter *formatter = [NSNumberFormatter new];
    formatter.numberStyle = NSNumberFormatterDecimalStyle;
    formatter.usesGroupingSeparator = NO;
    formatter.minimumFractionDigits = formatter.maximumFractionDigits = [self decimals];
    return [formatter stringFromNumber:@([self roundedValue:value])];
}

- (NSString *)textForValue:(float)value {
    NSString *zeroText = [self.specifier propertyForKey:@"zeroText"]; // e.g. "Off" for a setting where 0 disables it
    if (zeroText && [self roundedValue:value] == 0) return zeroText;
    NSString *suffix = MSLocalized([self.specifier propertyForKey:@"valueSuffix"] ?: @"");
    return [[self numberText:value] stringByAppendingString:suffix];
}

// The slider's value label: a label inside the slider showing a number
- (UILabel *)valueLabelIn:(UIView *)view {
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:[UILabel class]]) {
            NSScanner *scanner = [NSScanner scannerWithString:((UILabel *)subview).text ?: @""];
            double number;
            if ([subview isKindOfClass:[MSValueLabel class]] || [scanner scanDouble:&number]) return (UILabel *)subview;
        }
        UILabel *found = [self valueLabelIn:subview];
        if (found) return found;
    }
    return nil;
}

- (void)installValueFormatting {
    UILabel *label = [self valueLabelIn:[self slider]];
    if (!label) return;
    __weak typeof(self) weakSelf = self;
    objc_setAssociatedObject(label, &kMSFormatKey, ^NSString *(double value) {
        return [weakSelf textForValue:value] ?: [NSString stringWithFormat:@"%.0f", value];
    }, OBJC_ASSOCIATION_COPY_NONATOMIC);
    if (![label isKindOfClass:[MSValueLabel class]]) {
        object_setClass(label, [MSValueLabel class]);
        label.userInteractionEnabled = YES;
        [label addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(valueLabelLongPressed:)]];
    }
    // Larger than the slider's own size; room for the widest value is taken from the end of the track
    UISlider *slider = [self slider];
    label.font = [label.font fontWithSize:MS_VALUE_FONT_SIZE];
    label.textAlignment = NSTextAlignmentRight;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.8;
    CGFloat width = 0;
    for (NSString *key in @[@"min", @"max"]) {
        NSString *text = [self textForValue:[[self.specifier propertyForKey:key] floatValue]];
        width = MAX(width, ceil([text sizeWithAttributes:@{NSFontAttributeName: label.font}].width) + 2);
    }
    objc_setAssociatedObject(label, &kMSWidthKey, @(width), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CGFloat knobOverhang = 8, gap = 8; // the knob reaches past the end of the track
    NSNumber *reserve = @(width + gap + knobOverhang);
    if (![objc_getAssociatedObject(slider, &kMSReserveKey) isEqual:reserve]) {
        objc_setAssociatedObject(slider, &kMSReserveKey, reserve, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (![NSStringFromClass([slider class]) hasPrefix:@"MSPadded_"]) object_setClass(slider, MSPaddedSliderClass([slider class]));
        [label.superview setNeedsLayout];
        [slider setNeedsLayout];
    }
    NSString *inlineText = [self.specifier propertyForKey:@"inlineLabel"];
    if (inlineText.length) inlineText = MSLocalized(inlineText);
    if (inlineText.length) {
        if (!_inlineLabel) {
            _inlineLabel = [UILabel new];
            _inlineLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
            _inlineLabel.textColor = [UIColor labelColor];
            _inlineLabel.userInteractionEnabled = NO;
            [slider addSubview:_inlineLabel];
        }
        _inlineLabel.text = inlineText;
        [_inlineLabel sizeToFit];
        CGFloat h = _inlineLabel.bounds.size.height;
        _inlineLabel.frame = CGRectMake(0, round((slider.bounds.size.height - h) / 2), _inlineLabel.bounds.size.width, h);
        NSNumber *leading = @(_inlineLabel.bounds.size.width + gap + knobOverhang);
        if (![objc_getAssociatedObject(slider, &kMSLeadingKey) isEqual:leading]) {
            objc_setAssociatedObject(slider, &kMSLeadingKey, leading, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [label.superview setNeedsLayout];
            [slider setNeedsLayout];
        }
    }
    label.frame = label.frame; // place it in the reserved space
    label.text = label.text;   // reformat what is showing now
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    [self installValueFormatting];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self installValueFormatting]; // the slider may create its label lazily
}

- (void)valueLabelLongPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    UISlider *slider = [self slider];
    UIViewController *presenter = nil;
    for (UIResponder *r = self; r; r = r.nextResponder) {
        if ([r isKindOfClass:[UIViewController class]]) { presenter = (UIViewController *)r; break; }
    }
    if (!slider || !presenter) return;

    float min = [[self.specifier propertyForKey:@"min"] floatValue], max = [[self.specifier propertyForKey:@"max"] floatValue];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:MSLocalized(@"Enter Value")
        message:[NSString stringWithFormat:MSLocalized(@"From %1$@ to %2$@."), [self numberText:min], [self textForValue:max]]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.keyboardType = min < 0 ? UIKeyboardTypeNumbersAndPunctuation : [self decimals] ? UIKeyboardTypeDecimalPad : UIKeyboardTypeNumberPad;
        field.text = [self numberText:slider.value];
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:MSLocalized(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:MSLocalized(@"Set") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *text = alert.textFields.firstObject.text;
        if (text.length == 0) return;
        NSNumberFormatter *formatter = [NSNumberFormatter new];
        formatter.numberStyle = NSNumberFormatterDecimalStyle;
        NSNumber *number = [formatter numberFromString:text] ?: @(text.doubleValue);
        float value = MAX(min, MIN(max, (float)[weakSelf roundedValue:number.doubleValue]));
        [slider setValue:value animated:YES];
        [weakSelf controlChanged:slider]; // saves through the specifier, as dragging does
    }]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

@end

// Link row with the number of chosen apps at its right edge
@interface MSCountLinkCell : PSTableCell
@end

@implementation MSCountLinkCell {
    UILabel *_countLabel;
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    if (!_countLabel) {
        _countLabel = [UILabel new];
        _countLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        _countLabel.textColor = [UIColor secondaryLabelColor];
        _countLabel.textAlignment = NSTextAlignmentRight;
        [self.contentView addSubview:_countLabel];
    }
    NSString *key = [specifier propertyForKey:@"key"], *domain = [specifier propertyForKey:@"defaults"];
    id apps = nil;
    if (key && domain) {
        CFPreferencesAppSynchronize((__bridge CFStringRef)domain);
        apps = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)domain));
    }
    if (!apps && [specifier.target respondsToSelector:@selector(readPreferenceValue:)]) apps = [specifier.target readPreferenceValue:specifier];
    NSUInteger count = [apps isKindOfClass:[NSArray class]] ? [apps count] : 0;
    _countLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)count];
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.contentView.bounds;
    CGFloat width = ceil([_countLabel sizeThatFits:bounds.size].width);
    _countLabel.frame = CGRectMake(bounds.size.width - self.contentView.layoutMargins.right - width, 0, width, bounds.size.height);
}
@end

@interface MSColorCell : PSTableCell
@end

@implementation MSColorCell {
    UILabel *_valueLabel;
    UIView *_swatch;
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    self.textLabel.textColor = [UIColor labelColor]; // a choice, not an action: not tinted like a button
    if (!_valueLabel) {
        _valueLabel = [UILabel new];
        _valueLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        _valueLabel.textColor = [UIColor secondaryLabelColor];
        _valueLabel.textAlignment = NSTextAlignmentRight;
        [self.contentView addSubview:_valueLabel];
        _swatch = [UIView new];
        _swatch.layer.cornerRadius = 11;
        _swatch.layer.borderWidth = 1;
        [self.contentView addSubview:_swatch];
    }
    BOOL background = [[specifier propertyForKey:@"key"] isEqualToString:@"SoloBackground"];
    NSString *setting = MSPref(background ? @"SoloBackground" : @"SoloIconColor") ?: (background ? @"Blur" : @"Default");
    NSString *hex = MSPref(background ? @"SoloBackgroundColor" : @"SoloIconCustomColor");
    UIColor *color = background ? CRBackgroundColorFor(setting, hex) : CRIconColorFor(setting, hex);
    if ([setting isEqualToString:@"Custom"]) _valueLabel.text = MSLocalized(@"Custom");
    else if (background) _valueLabel.text = MSLocalized(@"System Blur");
    else _valueLabel.text = MSLocalized(CRPresetColor(setting) ? setting : @"Default");
    _swatch.backgroundColor = color ?: [UIColor systemFillColor];
    _swatch.layer.borderColor = [UIColor separatorColor].CGColor;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.contentView.bounds;
    CGFloat right = bounds.size.width - self.contentView.layoutMargins.right, size = 22;
    _swatch.frame = CGRectMake(right - size, round((bounds.size.height - size) / 2), size, size);
    CGFloat width = ceil([_valueLabel sizeThatFits:bounds.size].width);
    _valueLabel.frame = CGRectMake(right - size - 8 - width, 0, width, bounds.size.height);
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    _swatch.layer.borderColor = [UIColor separatorColor].CGColor;
}
@end

// Preview at the top of Appearance: the button as the current settings draw it, on a colorful backdrop
// so the blur and the opacity show
@interface MSPreviewCell : PSTableCell
@end

@implementation MSPreviewCell {
    CAGradientLayer *_backdrop;
    UIView *_button;
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    self.textLabel.text = nil;
    if (!_backdrop) {
        _backdrop = [CAGradientLayer layer];
        _backdrop.colors = @[(id)[UIColor systemTealColor].CGColor, (id)[UIColor systemIndigoColor].CGColor, (id)[UIColor systemPinkColor].CGColor];
        _backdrop.startPoint = CGPointMake(0, 0);
        _backdrop.endPoint = CGPointMake(1, 1);
        [self.contentView.layer insertSublayer:_backdrop atIndex:0];
    }
    [_button removeFromSuperview];

    double (^number)(NSString *, double, double, double) = ^double(NSString *key, double fallback, double min, double max) {
        id value = MSPref(key);
        return [value respondsToSelector:@selector(doubleValue)] ? MAX(min, MIN(max, [value doubleValue])) : fallback;
    };
    CGFloat size = round(number(@"SoloSize", 72, 44, 96));
    BOOL rounded = number(@"SoloShape", 0, 0, 1) == 1;
    NSInteger theme = (NSInteger)round(number(@"SoloTheme", 0, 0, 2));
    BOOL cancels = number(@"AutoSolo", 0, 0, 1) != 0 && number(@"SoloTapToCancel", 1, 0, 1) != 0;
    NSString *caption = cancels ? @"Mix?" : @"Solo?";

    UIView *button = [UIView new];
    button.overrideUserInterfaceStyle = theme == 1 ? UIUserInterfaceStyleLight : theme == 2 ? UIUserInterfaceStyleDark : UIUserInterfaceStyleUnspecified;
    CRBuildButtonLookWithSymbol(button, size, rounded, CRIconColorFor(MSPref(@"SoloIconColor"), MSPref(@"SoloIconCustomColor")),
                                CRBackgroundColorFor(MSPref(@"SoloBackground"), MSPref(@"SoloBackgroundColor")), caption,
                                cancels ? @"slider.vertical.3" : @"speaker.wave.2.fill");
    button.alpha = round(number(@"SoloOpacity", 100, 20, 100)) / 100.0;
    button.userInteractionEnabled = NO;
    button.isAccessibilityElement = NO;
    [self.contentView addSubview:button];
    _button = button;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _backdrop.frame = self.contentView.bounds;
    [CATransaction commit];
    _button.center = CGPointMake(CGRectGetMidX(self.contentView.bounds), CGRectGetMidY(self.contentView.bounds));
}
@end
