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

// A row's icon, as in iOS's own Settings: a white symbol on a coloured rounded square
static UIImage *MSSettingsIcon(NSString *symbol, NSString *colorName) {
    const CGFloat side = 29.0;
    UIColor *color = nil;
    SEL sel = NSSelectorFromString([colorName stringByAppendingString:@"Color"] ?: @"");
    if (colorName && [UIColor respondsToSelector:sel]) color = ((UIColor *(*)(id, SEL))objc_msgSend)(UIColor.class, sel);
    color = color ?: UIColor.systemGrayColor;
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold];
    UIImage *glyph = [UIImage systemImageNamed:symbol withConfiguration:config] ?: [UIImage systemImageNamed:@"gearshape.fill" withConfiguration:config];
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [color setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, side, side) cornerRadius:6.5] fill];
        UIImage *white = [glyph imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
        CGSize size = white.size;
        CGFloat scale = MIN(1.0, MIN(19.0 / MAX(size.width, 1), 19.0 / MAX(size.height, 1)));
        size = CGSizeMake(size.width * scale, size.height * scale);
        [white drawInRect:CGRectMake((side - size.width) / 2, (side - size.height) / 2, size.width, size.height)];
    }];
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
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

// The page's specifier can arrive after the rows were first asked for: load them again for the right page
- (void)setSpecifier:(PSSpecifier *)specifier {
    NSString *before = [self.specifier propertyForKey:@"plist"];
    [super setSpecifier:specifier];
    NSString *after = [specifier propertyForKey:@"plist"];
    if (_specifiers && !(before == after || [before isEqualToString:after])) {
        _specifiers = nil;
        if (self.isViewLoaded) [self reloadSpecifiers];
    }
}
- (NSArray *)specifiers {
    if (!_specifiers) {
        // the main page (Root) links to a page per topic: each is this controller loading its own plist
        NSString *page = [self.specifier propertyForKey:@"plist"] ?: @"Root";
        // from Mixer's own bundle: a page pushed from the main one doesn't always get the bundle passed on (iOS 17.1 with
        // Dopamine 3 showed the topic pages blank)
        NSBundle *bundle = [NSBundle bundleForClass:MSRootListController.class];
        NSMutableArray *specifiers = [[self loadSpecifiersFromPlistName:page target:self bundle:bundle] mutableCopy];
        for (PSSpecifier *s in specifiers) {
            NSString *symbol = [s propertyForKey:@"symbol"];
            if (symbol) [s setProperty:MSSettingsIcon(symbol, [s propertyForKey:@"iconColor"]) forKey:@"iconImage"];
        }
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
            if (!f) continue; // the main page's link
            NSRange r = [f rangeOfString:@"Speaker Boost raises"];
            NSRange end = r.location == NSNotFound ? r : [f rangeOfString:@"limiter. " options:0 range:NSMakeRange(r.location, f.length - r.location)];
            if (end.location != NSNotFound) [g setProperty:[f stringByReplacingCharactersInRange:NSMakeRange(r.location, NSMaxRange(end) - r.location) withString:@""] forKey:@"footerText"];
        }
        if (!msAppAudioReady) [specifiers removeObjectsInArray:matching(@"id", @"AppAudio")];
        for (PSSpecifier *g in matching(@"id", @"AppsGroup")) { // App Audio: no output before iOS 17, nor without AltList
            NSString *f = [g propertyForKey:@"footerText"];
            if (!msAppAudioReady) f = [f stringByReplacingOccurrencesOfString:@"App Audio sets each app’s volume and output before it plays. " withString:@""];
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
    // In a separate settings app (TweakSettings and the like) tweaks that add Control Center modules
    // (CCSupport) aren't loaded, so a page made here would show only Apple's modules: open Settings instead.
    if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.Preferences"]) {
        NSURL *url = [NSURL URLWithString:@"prefs:root=ControlCenter"];
        Class ws = NSClassFromString(@"LSApplicationWorkspace");
        id workspace = [ws respondsToSelector:@selector(defaultWorkspace)] ? [ws performSelector:@selector(defaultWorkspace)] : nil;
        SEL openSel = NSSelectorFromString(@"openSensitiveURL:withOptions:");
        if ([workspace respondsToSelector:openSel] && ((BOOL (*)(id, SEL, NSURL *, NSDictionary *))objc_msgSend)(workspace, openSel, url, nil)) return;
    }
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

// mixerctl appaudio open (the add-on's Open App Audio) leaves the app here and opens Settings at Mixer: the main page
// then opens App Audio and that app's page. Taken once, and only while fresh.
#define MS_OPEN_APPAUDIO @"/var/mobile/Library/Caches/com.goldenappleguy.mixer/openappaudio.plist"
- (BOOL)msIsMainPage { return ![self.specifier propertyForKey:@"plist"]; }
- (void)msOpenPendingAppAudio {
    if (![self msIsMainPage] || !self.view.window) return;
    NSDictionary *req = [NSDictionary dictionaryWithContentsOfFile:MS_OPEN_APPAUDIO];
    if (!req) return;
    [NSFileManager.defaultManager removeItemAtPath:MS_OPEN_APPAUDIO error:nil];
    NSString *app = req[@"app"];
    double at = [req[@"at"] doubleValue];
    if (![app isKindOfClass:NSString.class] || !app.length || fabs(CFAbsoluteTimeGetCurrent() - at) > 20 || !msAppAudioReady) return;
    PSSpecifier *row = nil;
    for (PSSpecifier *sp in self.specifiers) if ([[sp propertyForKey:@"id"] isEqual:@"AppAudio"]) { row = sp; break; }
    Class listClass = NSClassFromString(@"MSAppAudioListController"), pageClass = NSClassFromString(@"MSAppAudioController");
    if (!row || !listClass || !pageClass) return;
    [self.navigationController popToViewController:self animated:NO];
    PSListController *list = [listClass new];
    [list setSpecifier:row];
    [list setRootController:self.rootController];
    [list setParentController:self];
    [self.navigationController pushViewController:list animated:NO];
    NSString *name = app;
    Class proxy = NSClassFromString(@"LSApplicationProxy");
    id p = [proxy respondsToSelector:NSSelectorFromString(@"applicationProxyForIdentifier:")] ?
        ((id (*)(id, SEL, NSString *))objc_msgSend)(proxy, NSSelectorFromString(@"applicationProxyForIdentifier:"), app) : nil;
    NSString *ln = [p respondsToSelector:NSSelectorFromString(@"localizedName")] ? ((NSString *(*)(id, SEL))objc_msgSend)(p, NSSelectorFromString(@"localizedName")) : nil;
    if ([ln isKindOfClass:NSString.class] && ln.length) name = ln;
    PSSpecifier *spec = [PSSpecifier preferenceSpecifierNamed:name target:list set:nil get:nil detail:pageClass cell:PSLinkCell edit:nil];
    [spec setProperty:app forKey:@"applicationIdentifier"];
    PSListController *page = [pageClass new];
    SEL setApp = NSSelectorFromString(@"setApplicationID:"); // AltList's page reads its app from here
    if ([page respondsToSelector:setApp]) ((void (*)(id, SEL, NSString *))objc_msgSend)(page, setApp, app);
    [page setSpecifier:spec];
    [page setRootController:self.rootController];
    [page setParentController:list];
    [self.navigationController pushViewController:page animated:YES];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self msOpenPendingAppAudio];
}
- (void)msBecameActive {
    [self refreshAppearanceRows];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self msOpenPendingAppAudio]; });
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(msBecameActive) name:UIApplicationDidBecomeActiveNotification object:nil];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self, MSSettingsChanged,
                                    MS_CHANGED, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self);
}


- (void)openGuide:(PSSpecifier *)specifier {
    UIViewController *guide = [NSClassFromString(@"MSGuideController") new];
    guide.modalPresentationStyle = UIModalPresentationPageSheet;
    __weak typeof(self) weakSelf = self;
    objc_setAssociatedObject(guide, "openControlCenter", ^{ [weakSelf openControlCenter:nil]; }, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [self presentViewController:guide animated:YES completion:nil];
}

- (void)showTestButton:(PSSpecifier *)specifier {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.goldenappleguy.mixer/test"), NULL, NULL, YES);
}
// Every output's curve back to flat (saved presets stay). Mixer in SpringBoard keeps the curves.
- (void)resetEqualizer:(PSSpecifier *)specifier {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Reset Equalizer?" message:@"Every output's curve goes back to flat. Saved presets are kept." preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Reset" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        notify_post("com.goldenappleguy.mixer/eqreset");
    }]];
    [self presentViewController:ac animated:YES completion:nil];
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


#pragma mark - Rows that run an action

// A button row that looks like the other rows (icon, plain text, chevron) instead of tinted button text
@interface MSActionLinkCell : PSTableCell
@end
@implementation MSActionLinkCell
- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    self.textLabel.textColor = UIColor.labelColor;
    self.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
}
- (void)tintColorDidChange {
    [super tintColorDidChange];
    self.textLabel.textColor = UIColor.labelColor;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    self.textLabel.textColor = UIColor.labelColor;
}
@end

#pragma mark - Getting Started

// A short step-by-step guide for first use: one step at a time, Back and Next, a swipe also turns the page
@interface MSGuideController : UIViewController
@end
@implementation MSGuideController {
    NSArray<NSDictionary *> *_steps;
    NSUInteger _index;
    UIImageView *_icon;
    UILabel *_count, *_title, *_body;
    UIButton *_action, *_back, *_next;
    UIStackView *_content;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    BOOL ios17 = NO;
    if (@available(iOS 17.0, *)) ios17 = YES;
    NSMutableArray *steps = [NSMutableArray arrayWithArray:@[
        @{@"symbol": @"switch.2", @"color": @"systemGray", @"title": @"Add Mixer Player",
          @"body": ios17 ? @"Add Mixer Player in Control Center settings. It has a page for each app that plays and the volume mixer. The output volume modules can be added there too, one for each output."
                         : @"Add Mixer Player in Control Center settings. It has a page for each app that plays and the volume mixer.",
          @"action": @"Open Control Center Settings"},
        @{@"symbol": @"music.note.list", @"color": @"systemPink", @"title": @"Play Together",
          @"body": @"Start a sound while another plays: both keep going. Mixing sets which apps join in and which interrupt as usual."},
        @{@"symbol": @"slider.vertical.3", @"color": @"systemOrange", @"title": @"Set Each Volume",
          @"body": @"Mixer Volumes in Control Center gives every app its own slider. With Volume Boost, an app can go above 100%."},
    ]];
    if (ios17) [steps addObject:@{@"symbol": @"hifispeaker.fill", @"color": @"systemBlue", @"title": @"Choose an Output",
          @"body": @"With headphones or another output connected, App Audio can keep an app on the iPhone Speaker. The volume buttons then show a slider for each output and for each app playing."}];
    [steps addObjectsFromArray:@[
        @{@"symbol": @"pause.circle.fill", @"color": @"systemGreen", @"title": @"Solo",
          @"body": @"When a new sound starts, the Solo button offers to pause the rest. Auto-Solo can do it on its own."},
        @{@"symbol": @"checkmark", @"color": @"systemIndigo", @"title": @"All Set",
          @"body": @"Everything else is in these settings, grouped by topic. This guide stays at the top of the page."},
    ]];
    _steps = steps;

    _icon = [UIImageView new];
    _icon.contentMode = UIViewContentModeScaleAspectFit;
    [_icon.widthAnchor constraintEqualToConstant:72].active = YES;
    [_icon.heightAnchor constraintEqualToConstant:72].active = YES;
    _count = [UILabel new];
    _count.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _count.textColor = UIColor.secondaryLabelColor;
    _title = [UILabel new];
    _title.font = [UIFont systemFontOfSize:28 weight:UIFontWeightBold];
    _title.textAlignment = NSTextAlignmentCenter;
    _title.numberOfLines = 0;
    _body = [UILabel new];
    _body.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    _body.textColor = UIColor.secondaryLabelColor;
    _body.textAlignment = NSTextAlignmentCenter;
    _body.numberOfLines = 0;
    _action = [UIButton buttonWithType:UIButtonTypeSystem];
    _action.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    [_action addTarget:self action:@selector(runAction) forControlEvents:UIControlEventTouchUpInside];

    _content = [[UIStackView alloc] initWithArrangedSubviews:@[_icon, _count, _title, _body, _action]];
    _content.axis = UILayoutConstraintAxisVertical;
    _content.alignment = UIStackViewAlignmentCenter;
    _content.spacing = 12;
    [_content setCustomSpacing:24 afterView:_icon];
    [_content setCustomSpacing:20 afterView:_body];
    _content.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_content];

    _back = [UIButton buttonWithType:UIButtonTypeSystem];
    [_back setTitle:@"Back" forState:UIControlStateNormal];
    _back.titleLabel.font = [UIFont systemFontOfSize:17];
    [_back addTarget:self action:@selector(goBack) forControlEvents:UIControlEventTouchUpInside];
    _next = [UIButton buttonWithType:UIButtonTypeSystem];
    _next.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    _next.backgroundColor = UIColor.systemBlueColor;
    [_next setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _next.layer.cornerRadius = 14;
    _next.layer.cornerCurve = kCACornerCurveContinuous;
    [_next addTarget:self action:@selector(goNext) forControlEvents:UIControlEventTouchUpInside];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeClose];
    [close addTarget:self action:@selector(finish) forControlEvents:UIControlEventTouchUpInside];
    for (UIView *v in @[_back, _next, close]) { v.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:v]; }

    UILayoutGuide *g = self.view.layoutMarginsGuide, *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [close.topAnchor constraintEqualToAnchor:safe.topAnchor constant:16],
        [close.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
        [_content.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12],
        [_content.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12],
        [_content.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor constant:-40],
        [_next.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-20],
        [_next.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:8],
        [_next.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-8],
        [_next.heightAnchor constraintEqualToConstant:50],
        [_back.bottomAnchor constraintEqualToAnchor:_next.topAnchor constant:-8],
        [_back.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
    ]];
    for (NSNumber *dir in @[@(UISwipeGestureRecognizerDirectionLeft), @(UISwipeGestureRecognizerDirectionRight)]) {
        UISwipeGestureRecognizer *sw = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(swiped:)];
        sw.direction = dir.unsignedIntegerValue;
        [self.view addGestureRecognizer:sw];
    }
    [self show:0 animated:NO];
}
- (void)show:(NSUInteger)i animated:(BOOL)animated {
    _index = MIN(i, _steps.count - 1);
    NSDictionary *st = _steps[_index];
    void (^fill)(void) = ^{
        self->_icon.image = MSSettingsIcon(st[@"symbol"], st[@"color"]);
        self->_count.text = [NSString stringWithFormat:@"Step %lu of %lu", (unsigned long)self->_index + 1, (unsigned long)self->_steps.count];
        self->_title.text = st[@"title"];
        self->_body.text = st[@"body"];
        [self->_action setTitle:st[@"action"] forState:UIControlStateNormal];
        self->_action.hidden = !st[@"action"];
        self->_back.hidden = self->_index == 0;
        [self->_next setTitle:self->_index + 1 == self->_steps.count ? @"Done" : @"Next" forState:UIControlStateNormal];
    };
    if (!animated) { fill(); return; }
    [UIView transitionWithView:_content duration:0.25 options:UIViewAnimationOptionTransitionCrossDissolve animations:fill completion:nil];
    [UIView performWithoutAnimation:^{ [self->_next setTitle:self->_index + 1 == self->_steps.count ? @"Done" : @"Next" forState:UIControlStateNormal]; [self->_next layoutIfNeeded]; }];
    _back.hidden = _index == 0;
}
- (void)goNext { if (_index + 1 >= _steps.count) [self finish]; else [self show:_index + 1 animated:YES]; }
- (void)goBack { if (_index > 0) [self show:_index - 1 animated:YES]; }
- (void)swiped:(UISwipeGestureRecognizer *)sw {
    if (sw.direction == UISwipeGestureRecognizerDirectionLeft) { if (_index + 1 < _steps.count) [self show:_index + 1 animated:YES]; }
    else [self goBack];
}
- (void)finish { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)runAction {
    void (^open)(void) = objc_getAssociatedObject(self, "openControlCenter");
    [self dismissViewControllerAnimated:YES completion:^{ if (open) open(); }];
}
@end
