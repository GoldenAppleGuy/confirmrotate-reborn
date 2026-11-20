// Settings page for ConfirmRotate Reborn. Exists as a bundle (rather than a plist-only entry) so AltList's
// app picker, used by Always Show In, is loaded into the settings app before that row is opened.

#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSTableCell.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <sys/sysctl.h>
#import <notify.h>
#import "../CRButtonLook.h"

#ifndef CR_VERSION
#define CR_VERSION "?"
#endif
#define CR_DOMAIN CFSTR("com.goldenappleguy.confirmrotatereborn")
#define CR_LOG_FILE @"/var/mobile/Documents/ConfirmRotateReborn/log.txt"
#define CR_STATUS_FILE @"/var/mobile/Documents/ConfirmRotateReborn/status.plist"
#define CR_RESPRING_NOTIFICATION CFSTR("com.goldenappleguy.confirmrotatereborn/respring")
#define CR_ROTATION_TEST_NOTIFICATION CFSTR("com.goldenappleguy.confirmrotatereborn/rotationtest")
#define CR_SURVEY_FILE @"/var/mobile/Documents/ConfirmRotateReborn/runtime.txt"

@interface CRRootListController : PSListController <UIColorPickerViewControllerDelegate>
- (void)refreshCounts;
@end

// Settings read and written directly in the shared store (the color rows and the preview aren't plain
// specifier values); a write tells the tweak, as the other rows do
static id CRPref(NSString *key) {
    CFPreferencesAppSynchronize(CR_DOMAIN);
    return CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, CR_DOMAIN));
}

static void CRSetPrefs(NSDictionary *values) {
    for (NSString *key in values) CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)values[key], CR_DOMAIN);
    CFPreferencesAppSynchronize(CR_DOMAIN);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.goldenappleguy.confirmrotatereborn/changed"), NULL, NULL, YES);
}

// Text set in code, translated from the same table (Root.strings) that translates Root.plist
static NSString *CRLocalized(NSString *key) {
    return [[NSBundle bundleForClass:[CRRootListController class]] localizedStringForKey:key value:key table:@"Root"];
}

@interface PSListController ()
- (BOOL)containsSpecifier:(PSSpecifier *)specifier;
@end

// Rows with "dependsOn" = AutoRotate are shown only while that switch is on, and rows with "hiddenBy" =
// AutoRotate only while it is off
// Where the jailbreak lives ("" rootful, "/var/jb" rootless, a .jbroot path on roothide), from where
// this settings bundle was loaded
static NSString *CRJailbreakRoot(void) {
    NSString *path = [NSBundle bundleForClass:[CRRootListController class]].bundlePath ?: @"";
    NSRange range = [path rangeOfString:@"/Library/PreferenceBundles/"];
    return range.location != NSNotFound ? [path substringToIndex:range.location] : @"/var/jb";
}

// Only the type is reported: the actual folders carry per-device or random IDs (Dopamine's /var/jb
// resolves to /private/preboot/<device ID>/..., roothide uses a random .jbroot folder)
static NSString *CRJailbreakType(void) {
    NSString *root = CRJailbreakRoot();
    if (root.length == 0) return @"rootful";
    if ([root containsString:@".jbroot"]) return @"roothide";
    NSString *varJB = [[NSFileManager defaultManager] destinationOfSymbolicLinkAtPath:@"/var/jb" error:nil];
    if ([root isEqualToString:@"/var/jb"] || [root hasPrefix:@"/private/preboot/"] || (varJB.length && [root hasPrefix:varJB])) return @"rootless";
    return @"other";
}

static NSString *CRSysctlString(const char *name) {
    size_t size = 0;
    if (sysctlbyname(name, NULL, &size, NULL, 0) != 0 || size == 0) return @"?";
    char *value = malloc(size);
    NSString *result = sysctlbyname(name, value, &size, NULL, 0) == 0 ? @(value) : @"?";
    free(value);
    return result;
}

static NSDictionary *CRStatus(void) {
    return [NSDictionary dictionaryWithContentsOfFile:CR_STATUS_FILE] ?: @{};
}

@implementation CRRootListController {
    NSArray<PSSpecifier *> *_autoRotateOptions; // shown while Auto-Rotate is on ("dependsOn")
    NSArray<PSSpecifier *> *_autoRotateHides;   // shown while it is off ("hiddenBy")
    NSString *_pickerKey;                        // color row the color picker is open for
}

// AltList's multi-selection list, shown as a checklist: tapping an app ticks it, and the ticked apps sit
// in a "Selected" section at the top, moving there (and back) with an animation as they are toggled.
// AltList is loaded at runtime, so this subclass is made at runtime too.
#define kCRSelectedTitle CRLocalized(@"Selected")

static NSString *CRAppID(PSSpecifier *specifier) {
    if (specifier.cellType == PSGroupCell) return nil;
    return [specifier propertyForKey:@"applicationIdentifier"] ?: specifier.identifier;
}

static NSSet *CRSelectedApps(PSListController *controller) {
    id selection = nil;
    @try { selection = [controller valueForKey:@"_selectedApplications"]; } @catch (NSException *e) {}
    if ([selection isKindOfClass:[NSSet class]]) return selection;
    id saved = [controller readPreferenceValue:controller.specifier];
    return [saved isKindOfClass:[NSArray class]] ? [NSSet setWithArray:saved] : [NSSet set];
}

// The cell's own checked state: unlike setting the checkmark directly, it survives the cell being
// redrawn (AltList redraws rows as their icons load)
static void CRSetChecked(UITableViewCell *cell, BOOL checked) {
    if ([cell respondsToSelector:@selector(setChecked:)]) [(PSTableCell *)cell setChecked:checked];
    else cell.accessoryType = checked ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
}

static BOOL CRIsSelectedGroup(PSSpecifier *specifier) {
    return specifier.cellType == PSGroupCell && [specifier.name isEqualToString:kCRSelectedTitle];
}

// Letter section an app belongs to (as AltList groups them)
static NSString *CRLetterFor(PSSpecifier *specifier) {
    NSString *name = specifier.name.length ? [[specifier.name substringToIndex:1] uppercaseString] : @"#";
    unichar c = [name characterAtIndex:0];
    return (c >= 'A' && c <= 'Z') ? name : @"#";
}

static NSArray *CRSelectedFirst(PSListController *controller, NSArray<PSSpecifier *> *specifiers) {
    NSSet *selectedIDs = CRSelectedApps(controller);
    if (selectedIDs.count == 0) return specifiers;
    NSMutableArray *selected = [NSMutableArray array], *rest = [NSMutableArray array];
    for (PSSpecifier *specifier in specifiers) {
        NSString *app = CRAppID(specifier);
        if (app && [selectedIDs containsObject:app]) [selected addObject:specifier];
        else [rest addObject:specifier];
    }
    if (selected.count == 0) return specifiers;
    NSMutableArray *result = [NSMutableArray arrayWithObject:[PSSpecifier groupSpecifierWithName:kCRSelectedTitle]];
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
static void CRInsertSorted(PSListController *controller, PSSpecifier *app, BOOL intoSelected) {
    NSMutableArray<PSSpecifier *> *all = [controller valueForKey:@"_specifiers"];
    NSString *title = intoSelected ? kCRSelectedTitle : CRLetterFor(app);
    NSUInteger groupIndex = NSNotFound;
    for (NSUInteger i = 0; i < all.count; i++) {
        if (all[i].cellType == PSGroupCell && [all[i].name isEqualToString:title]) { groupIndex = i; break; }
    }
    if (groupIndex == NSNotFound) { // new section: Selected first, letters in order after it
        NSUInteger at = all.count;
        if (intoSelected) at = 0;
        else for (NSUInteger i = 0; i < all.count; i++) {
            if (all[i].cellType == PSGroupCell && !CRIsSelectedGroup(all[i]) && [all[i].name compare:title] == NSOrderedDescending) { at = i; break; }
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

static void CRToggleApp(PSListController *controller, PSSpecifier *app, Class base) {
    NSString *appID = CRAppID(app);
    BOOL select = ![CRSelectedApps(controller) containsObject:appID];
    struct objc_super sup = {controller, base};
    ((void (*)(struct objc_super *, SEL, NSNumber *, PSSpecifier *))objc_msgSendSuper)(&sup, @selector(setApplicationEnabled:specifier:), @(select), app);

    UITableView *table = controller.table;
    UISearchController *search = nil;
    @try { search = [controller valueForKey:@"_searchController"]; } @catch (NSException *e) {}
    if (search.isActive) { // searching: just the checkmark, results stay where they are
        NSIndexPath *path = [controller indexPathForSpecifier:app];
        if (path) CRSetChecked([table cellForRowAtIndexPath:path], select);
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
    CRInsertSorted(controller, app, select);
    [table endUpdates];
}

static void CRRegisterSelectedFirstListController(void) {
    Class base = NSClassFromString(@"ATLApplicationListMultiSelectionController");
    if (!base || NSClassFromString(@"CRSelectedFirstListController")) return;
    Class cls = objc_allocateClassPair(base, "CRSelectedFirstListController", 0);
    if (!cls) return;

    // The list as AltList builds it, with the selected apps moved to the top
    SEL sel = @selector(specifiers);
    IMP imp = imp_implementationWithBlock(^NSArray *(PSListController *controller) {
        struct objc_super sup = {controller, base};
        NSArray *specifiers = ((NSArray *(*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, sel);
        if (specifiers.count && objc_getAssociatedObject(controller, @selector(specifiers)) != specifiers) {
            NSArray *ordered = CRSelectedFirst(controller, specifiers);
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
        NSString *app = CRAppID([controller specifierAtIndexPath:path]);
        if (app) CRSetChecked(cell, [CRSelectedApps(controller) containsObject:app]);
        return cell;
    }), method_getTypeEncoding(class_getInstanceMethod(base, cellForRow)));

    // Tapping an app toggles it
    SEL didSelect = @selector(tableView:didSelectRowAtIndexPath:);
    class_addMethod(cls, didSelect, imp_implementationWithBlock(^(PSListController *controller, UITableView *table, NSIndexPath *path) {
        PSSpecifier *specifier = [controller specifierAtIndexPath:path];
        if (!CRAppID(specifier)) {
            struct objc_super sup = {controller, base};
            ((void (*)(struct objc_super *, SEL, UITableView *, NSIndexPath *))objc_msgSendSuper)(&sup, didSelect, table, path);
            return;
        }
        [table deselectRowAtIndexPath:path animated:YES];
        CRToggleApp(controller, specifier, base);
    }), method_getTypeEncoding(class_getInstanceMethod(base, didSelect)));

    objc_registerClassPair(cls);
}

+ (void)initialize {
    if (self == [CRRootListController class]) {
        dlopen([CRJailbreakRoot() stringByAppendingPathComponent:@"Library/Frameworks/AltList.framework/AltList"].fileSystemRepresentation, RTLD_NOW);
        CRRegisterSelectedFirstListController();
    }
}

// The app list counts are refreshed when coming back from a list, when the settings app comes back to
// the front, and when the tweak changes a setting itself (long press to blacklist). Reloading the
// specifiers does not redraw these cells, so they are refreshed directly.
// Rows showing settings that change elsewhere (app counts, colors, the preview) redraw on any change
- (void)refreshCounts {
    for (UITableViewCell *cell in self.table.visibleCells) {
        for (NSString *name in @[@"CRCountLinkCell", @"CRColorCell", @"CRPreviewCell"]) {
            if ([cell isKindOfClass:NSClassFromString(name)]) [(PSTableCell *)cell refreshCellContentsWithSpecifier:((PSTableCell *)cell).specifier];
        }
    }
}

#pragma mark - Colors

// Icon Color and Background rows: a menu of choices, "Custom…" opening the system color picker
- (void)chooseColor:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    BOOL background = [key isEqualToString:@"Background"];
    UIAlertController *menu = [UIAlertController alertControllerWithTitle:CRLocalized(specifier.name) message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    NSMutableArray<NSString *> *choices = [NSMutableArray arrayWithObject:background ? @"Blur" : @"Default"];
    if (!background) [choices addObjectsFromArray:CRPresetColorNames()];
    __weak typeof(self) weakSelf = self;
    for (NSString *choice in choices) {
        [menu addAction:[UIAlertAction actionWithTitle:CRLocalized([choice isEqualToString:@"Blur"] ? @"System Blur" : choice) style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            CRSetPrefs(@{key: choice});
            [weakSelf refreshCounts];
        }]];
    }
    [menu addAction:[UIAlertAction actionWithTitle:CRLocalized(@"Custom…") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf showColorPickerForKey:key title:specifier.name];
    }]];
    [menu addAction:[UIAlertAction actionWithTitle:CRLocalized(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    UITableViewCell *cell = [self cachedCellForSpecifier:specifier];
    menu.popoverPresentationController.sourceView = cell ?: self.view;
    menu.popoverPresentationController.sourceRect = cell ? cell.bounds : CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:menu animated:YES completion:nil];
}

- (void)showColorPickerForKey:(NSString *)key title:(NSString *)title {
    BOOL background = [key isEqualToString:@"Background"];
    NSString *hexKey = background ? @"BackgroundColor" : @"IconCustomColor";
    UIColorPickerViewController *picker = [UIColorPickerViewController new];
    picker.title = CRLocalized(title);
    picker.supportsAlpha = background; // a see-through background; the icon stays solid
    UIColor *current = CRColorFromHex(CRPref(hexKey));
    if (!current) current = background ? [[UIColor systemBackgroundColor] colorWithAlphaComponent:0.8] : [UIColor systemBlueColor];
    picker.selectedColor = current;
    picker.delegate = self;
    _pickerKey = key;
    [self presentViewController:picker animated:YES completion:nil];
}

// Saved as it changes, so the preview follows the picker
- (void)colorPickerViewController:(UIColorPickerViewController *)picker didSelectColor:(UIColor *)color continuously:(BOOL)continuously {
    if (!_pickerKey) return;
    BOOL background = [_pickerKey isEqualToString:@"Background"];
    NSString *hex = CRHexFromColor(color, background);
    if (!hex) return;
    CRSetPrefs(@{_pickerKey: @"Custom", (background ? @"BackgroundColor" : @"IconCustomColor"): hex});
    [self refreshCounts];
}

- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)picker {
    _pickerKey = nil;
    [self refreshCounts];
}

static void CRSettingsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    CRRootListController *controller = (__bridge CRRootListController *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{ [controller refreshCounts]; });
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refreshCounts) name:UIApplicationDidBecomeActiveNotification object:nil];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self, CRSettingsChanged,
                                    CFSTR("com.goldenappleguy.confirmrotatereborn/changed"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshCounts];
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *specifiers = [[self loadSpecifiersFromPlistName:@"Root" target:self] mutableCopy];
        NSArray *(^matching)(NSString *, NSString *) = ^NSArray *(NSString *property, NSString *value) {
            return [specifiers filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(PSSpecifier *specifier, NSDictionary *bindings) {
                return [[specifier propertyForKey:property] isEqualToString:value];
            }]];
        };
        _autoRotateOptions = matching(@"dependsOn", @"AutoRotate");
        _autoRotateHides = matching(@"hiddenBy", @"AutoRotate");
        PSSpecifier *autoRotate = matching(@"key", @"AutoRotate").firstObject;
        BOOL on = autoRotate && [[self readPreferenceValue:autoRotate] boolValue];
        [specifiers removeObjectsInArray:on ? _autoRotateHides : _autoRotateOptions];
        if (![CRStatus()[@"state"] isEqual:@"paused"]) { // Try Again only while the crash guard has paused the tweak
            [specifiers filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(PSSpecifier *specifier, NSDictionary *bindings) {
                return ![[specifier propertyForKey:@"id"] isEqual:@"TryAgain"];
            }]];
        }
        _specifiers = specifiers;
    }
    return _specifiers;
}

// Rows follow the Auto-Rotate switch, right after it: its options (Tap to Cancel, Delay) while it is on,
// and Hide After while it is off (with auto-rotate, the delay decides when the button goes)
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    if (![[specifier propertyForKey:@"key"] isEqualToString:@"AutoRotate"]) return;
    NSArray *show = [value boolValue] ? _autoRotateOptions : _autoRotateHides;
    NSArray *hide = [value boolValue] ? _autoRotateHides : _autoRotateOptions;
    if (hide.count && [self containsSpecifier:hide.firstObject]) [self removeContiguousSpecifiers:hide animated:YES];
    if (show.count && ![self containsSpecifier:show.firstObject]) [self insertContiguousSpecifiers:show afterSpecifier:specifier animated:YES];
}


#pragma mark - Diagnostics

// Status row: whether the tweak runs, from the status file the tweak writes at startup
- (id)statusText:(PSSpecifier *)specifier {
    NSDictionary *status = CRStatus();
    NSString *state = status[@"state"];
    CFPreferencesAppSynchronize(CR_DOMAIN);
    NSNumber *enabled = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("Enabled"), CR_DOMAIN));
    // Paused by a command (RemoteCompanion): the tweak keeps 0 off, 1 on, 2 paused as this notification's state
    uint64_t running = 1;
    int token;
    if (notify_register_check("com.goldenappleguy.confirmrotatereborn/enabled", &token) == NOTIFY_STATUS_OK) {
        notify_get_state(token, &running);
        notify_cancel(token);
    }
    if ([state isEqual:@"active"] && running == 2 && !(enabled && !enabled.boolValue)) return CRLocalized(@"Paused");
    if ([state isEqual:@"active"]) return CRLocalized(enabled && !enabled.boolValue ? @"Off" : @"Active");
    if ([state isEqual:@"paused"]) return CRLocalized(@"Paused");
    if ([state isEqual:@"unsupported"]) return CRLocalized(@"Unsupported");
    return CRLocalized(@"Not Running");
}

// Crash Protection: on unless the tweak's folder holds a guard-off file. A file, not a preference: the
// tweak reads it while SpringBoard is still loading, where only plain C file calls are safe.
#define CR_GUARD_OFF_FILE @"/var/mobile/Documents/ConfirmRotateReborn/guard-off"

- (id)crashProtection:(PSSpecifier *)specifier {
    return @(![[NSFileManager defaultManager] fileExistsAtPath:CR_GUARD_OFF_FILE]);
}

- (void)setCrashProtection:(id)value specifier:(PSSpecifier *)specifier {
    NSFileManager *files = [NSFileManager defaultManager];
    if ([value boolValue]) {
        [files removeItemAtPath:CR_GUARD_OFF_FILE error:nil];
    } else {
        [files createDirectoryAtPath:[CR_GUARD_OFF_FILE stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
        [files createFileAtPath:CR_GUARD_OFF_FILE contents:[NSData data] attributes:nil];
    }
}

// Try Again: clear the crash guard and respring (the tweak listens for this even while paused)
- (void)tryAgain:(PSSpecifier *)specifier {
    [[NSFileManager defaultManager] removeItemAtPath:@"/var/mobile/Documents/ConfirmRotateReborn/guard" error:nil];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CR_RESPRING_NOTIFICATION, NULL, NULL, YES);
}

// Record Rotation Test: the tweak logs SpringBoard's orientation calls for 30 s while the tester turns
// the phone (works even where the tweak is otherwise unsupported)
- (void)recordRotationTest:(PSSpecifier *)specifier {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CR_ROTATION_TEST_NOTIFICATION, NULL, NULL, YES);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CRLocalized(@"Rotation Test")
        message:CRLocalized(@"Recording for 30 seconds. Open an app that rotates, such as Safari, then turn the phone to the left, to the right and back upright, pausing at each. Then come back here and tap Share Log.")
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:CRLocalized(@"OK") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// Jailbreak and tweak support packages for the report, by name and version - never the list of installed tweaks
static NSString *CRPackageReport(void) {
    NSString *status = [NSString stringWithContentsOfFile:[CRJailbreakRoot() stringByAppendingString:@"/var/lib/dpkg/status"] encoding:NSUTF8StringEncoding error:nil];
    NSRegularExpression *support = [NSRegularExpression regularExpressionWithPattern:@"dopamine|palera1n|nathanlr|serotonin|xina|roothide|ellekit|libhooker|substitute|mobilesubstrate|preferenceloader|altlist|ccsupport|choicy" options:NSRegularExpressionCaseInsensitive error:nil];
    NSMutableArray *lines = [NSMutableArray array];
    for (NSString *entry in [status componentsSeparatedByString:@"\n\n"]) {
        NSMutableDictionary *fields = [NSMutableDictionary dictionary];
        for (NSString *line in [entry componentsSeparatedByString:@"\n"]) {
            NSRange colon = [line rangeOfString:@": "];
            if (colon.location != NSNotFound && ![line hasPrefix:@" "]) fields[[line substringToIndex:colon.location]] = [line substringFromIndex:colon.location + 2];
        }
        NSString *package = fields[@"Package"];
        if (!package || ![fields[@"Status"] hasSuffix:@" installed"] || ![support firstMatchInString:package options:0 range:NSMakeRange(0, package.length)]) continue;
        [lines addObject:[NSString stringWithFormat:@"  %@ %@", fields[@"Name"] ?: package, fields[@"Version"] ?: @"?"]];
    }
    return [NSString stringWithFormat:@"Jailbreak and tweak support:\n%@\n", [[lines sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)] componentsJoinedByString:@"\n"]];
}

// Detailed Logging names the apps it sees (app switches, their orientations). The report keeps Apple's
// own and this tweak's IDs, and replaces any other bundle ID with "<app>".
static NSString *CRWithoutAppIDs(NSString *text) {
    static NSRegularExpression *bundleID;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bundleID = [NSRegularExpression regularExpressionWithPattern:@"(?<![\\w.-])(?!com\\.apple\\.|com\\.goldenappleguy\\.)[A-Za-z][A-Za-z0-9-]*(\\.[A-Za-z0-9-]+){2,}\\b" options:0 error:nil];
    });
    return [bundleID stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:@"<app>"];
}

// Share Log: a report with what is needed to look into a problem, through the share sheet
- (void)shareLog:(PSSpecifier *)specifier {
    NSMutableString *report = [NSMutableString string];
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    NSDictionary *status = CRStatus();
    [report appendFormat:@"ConfirmRotate Reborn report, %@\n\n", [formatter stringFromDate:[NSDate date]]];
    [report appendFormat:@"Tweak version: %s (settings) / %@ (running)\n", CR_VERSION, status[@"version"] ?: @"?"];
    [report appendFormat:@"Device: %@, iOS %@ (%@)\n", CRSysctlString("hw.machine"), [UIDevice currentDevice].systemVersion, CRSysctlString("kern.osversion")];
    [report appendFormat:@"Jailbreak: %@\n", CRJailbreakType()];
    [report appendFormat:@"Status: %@, method: %@\n", status[@"state"] ?: @"not running", status[@"method"] ?: @"none"];
    NSString *guard = [NSString stringWithContentsOfFile:@"/var/mobile/Documents/ConfirmRotateReborn/guard" encoding:NSUTF8StringEncoding error:nil];
    if (guard.length) [report appendFormat:@"Crash guard: %@\n", [guard stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]];
    if ([[NSFileManager defaultManager] fileExistsAtPath:CR_GUARD_OFF_FILE]) [report appendString:@"Crash Protection: off\n"];
    NSArray *missing = status[@"missing"];
    if (missing.count) [report appendFormat:@"Missing on this iOS: %@\n", [missing componentsJoinedByString:@"; "]];

    [report appendString:@"\nSettings:\n"];
    CFPreferencesAppSynchronize(CR_DOMAIN);
    NSDictionary *settings = CFBridgingRelease(CFPreferencesCopyMultiple(NULL, CR_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
    for (NSString *key in [settings.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        id value = settings[key];
        // App lists by count only: which apps someone has is private
        NSString *text = [value isKindOfClass:[NSArray class]] ? [NSString stringWithFormat:@"%lu apps", (unsigned long)[value count]] : [value description];
        [report appendFormat:@"  %@ = %@\n", key, [text stringByReplacingOccurrencesOfString:@"\n" withString:@" "]];
    }

    [report appendString:@"\n"];
    [report appendString:CRPackageReport()];

    [report appendString:@"\nLog:\n"];
    NSString *log = [NSString stringWithContentsOfFile:CR_LOG_FILE encoding:NSUTF8StringEncoding error:nil];
    [report appendString:log ? CRWithoutAppIDs(log) : @"(no log yet)\n"];

    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ConfirmRotateReborn"];
    [[NSFileManager defaultManager] removeItemAtPath:folder error:nil];
    [[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *reportPath = [folder stringByAppendingPathComponent:@"ConfirmRotateReborn-report.txt"];
    [report writeToFile:reportPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSMutableArray *items = [NSMutableArray arrayWithObject:[NSURL fileURLWithPath:reportPath]];
    NSString *surveyCopy = [folder stringByAppendingPathComponent:@"ConfirmRotateReborn-runtime.txt"];
    if ([[NSFileManager defaultManager] copyItemAtPath:CR_SURVEY_FILE toPath:surveyCopy error:nil]) [items addObject:[NSURL fileURLWithPath:surveyCopy]];

    // The latest SpringBoard crash report from the past week, if this app may read it
    NSString *crashFolder = @"/var/mobile/Library/Logs/CrashReporter";
    NSString *latest = nil;
    NSDate *latestDate = [NSDate dateWithTimeIntervalSinceNow:-7 * 24 * 3600];
    for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:crashFolder error:nil]) {
        if (![name hasPrefix:@"SpringBoard"] || ![name hasSuffix:@".ips"]) continue;
        NSDate *date = [[NSFileManager defaultManager] attributesOfItemAtPath:[crashFolder stringByAppendingPathComponent:name] error:nil].fileModificationDate;
        if ([date compare:latestDate] == NSOrderedDescending) { latestDate = date; latest = name; }
    }
    if (latest) {
        NSString *copy = [folder stringByAppendingPathComponent:latest];
        if ([[NSFileManager defaultManager] copyItemAtPath:[crashFolder stringByAppendingPathComponent:latest] toPath:copy error:nil]) {
            [items addObject:[NSURL fileURLWithPath:copy]];
        }
    }

    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:items applicationActivities:nil];
    UITableViewCell *cell = [self cachedCellForSpecifier:specifier];
    share.popoverPresentationController.sourceView = cell ?: self.view;
    share.popoverPresentationController.sourceRect = cell ? cell.bounds : CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:share animated:YES completion:nil];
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

static char kCRFormatKey;   // label: block formatting a value
static char kCRWidthKey;    // label: width reserved for the value (widest text, larger font)
static char kCRReserveKey;  // slider: space kept free of the track (and knob) at the trailing end
static char kCRLeadingKey;  // slider: space kept free at the leading end, for an inline label
#define CR_VALUE_FONT_SIZE 16.0

@interface CRValueLabel : UILabel // no ivars: installed on an existing label with object_setClass
@end

@implementation CRValueLabel
// Wherever the slider puts this label, it goes at the trailing end in the space kept free of the track,
// sized for the widest value and centered vertically
- (void)setFrame:(CGRect)frame {
    NSNumber *width = objc_getAssociatedObject(self, &kCRWidthKey);
    if (width && self.superview) {
        CGFloat w = width.doubleValue, h = ceil(self.font.lineHeight) + 2, H = self.superview.bounds.size.height;
        frame = CGRectMake(self.superview.bounds.size.width - w, round((H - h) / 2), w, h);
    }
    [super setFrame:frame];
}

- (void)setText:(NSString *)text {
    NSString *(^format)(double) = objc_getAssociatedObject(self, &kCRFormatKey);
    NSScanner *scanner = [NSScanner scannerWithString:text ?: @""];
    double value;
    if (format && [scanner scanDouble:&value]) text = format(value);
    [super setText:text];
}
@end

// A subclass of the slider's own class, made at runtime, whose track (and so the knob) stops short of the
// trailing end by the reserved amount, and starts after the leading reserve (if any)
static Class CRPaddedSliderClass(Class base) {
    NSString *name = [@"CRPadded_" stringByAppendingString:NSStringFromClass(base)];
    Class cls = NSClassFromString(name);
    if (cls) return cls;
    cls = objc_allocateClassPair(base, name.UTF8String, 0);
    if (!cls) return base;
    SEL sel = @selector(trackRectForBounds:);
    IMP imp = imp_implementationWithBlock(^CGRect(UISlider *slider, CGRect bounds) {
        struct objc_super sup = {slider, base};
        CGRect rect = ((CGRect (*)(struct objc_super *, SEL, CGRect))objc_msgSendSuper)(&sup, sel, bounds);
        NSNumber *reserve = objc_getAssociatedObject(slider, &kCRReserveKey);
        if (reserve) {
            CGFloat maxX = bounds.size.width - reserve.doubleValue;
            if (CGRectGetMaxX(rect) > maxX) rect.size.width = MAX(0, maxX - rect.origin.x);
        }
        NSNumber *leading = objc_getAssociatedObject(slider, &kCRLeadingKey);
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

@interface CRIntegerSliderCell : PSSliderTableCell
@end

// An "inlineLabel" property puts a title at the leading end of the row (e.g. "Delay"), for a slider that
// sits in a group with other rows rather than under its own header.
@implementation CRIntegerSliderCell {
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
    NSString *suffix = CRLocalized([self.specifier propertyForKey:@"valueSuffix"] ?: @"");
    return [[self numberText:value] stringByAppendingString:suffix];
}

// The slider's value label: a label inside the slider showing a number
- (UILabel *)valueLabelIn:(UIView *)view {
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:[UILabel class]]) {
            NSScanner *scanner = [NSScanner scannerWithString:((UILabel *)subview).text ?: @""];
            double number;
            if ([subview isKindOfClass:[CRValueLabel class]] || [scanner scanDouble:&number]) return (UILabel *)subview;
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
    objc_setAssociatedObject(label, &kCRFormatKey, ^NSString *(double value) {
        return [weakSelf textForValue:value] ?: [NSString stringWithFormat:@"%.0f", value];
    }, OBJC_ASSOCIATION_COPY_NONATOMIC);
    if (![label isKindOfClass:[CRValueLabel class]]) {
        object_setClass(label, [CRValueLabel class]);
        label.userInteractionEnabled = YES;
        [label addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(valueLabelLongPressed:)]];
    }
    // Larger than the slider's own size; room for the widest value is taken from the end of the track
    UISlider *slider = [self slider];
    label.font = [label.font fontWithSize:CR_VALUE_FONT_SIZE];
    label.textAlignment = NSTextAlignmentRight;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.8;
    CGFloat width = 0;
    for (NSString *key in @[@"min", @"max"]) {
        NSString *text = [self textForValue:[[self.specifier propertyForKey:key] floatValue]];
        width = MAX(width, ceil([text sizeWithAttributes:@{NSFontAttributeName: label.font}].width) + 2);
    }
    objc_setAssociatedObject(label, &kCRWidthKey, @(width), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CGFloat knobOverhang = 8, gap = 8; // the knob reaches past the end of the track
    NSNumber *reserve = @(width + gap + knobOverhang);
    if (![objc_getAssociatedObject(slider, &kCRReserveKey) isEqual:reserve]) {
        objc_setAssociatedObject(slider, &kCRReserveKey, reserve, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (![NSStringFromClass([slider class]) hasPrefix:@"CRPadded_"]) object_setClass(slider, CRPaddedSliderClass([slider class]));
        [label.superview setNeedsLayout];
        [slider setNeedsLayout];
    }
    NSString *inlineText = [self.specifier propertyForKey:@"inlineLabel"];
    if (inlineText.length) inlineText = CRLocalized(inlineText);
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
        if (![objc_getAssociatedObject(slider, &kCRLeadingKey) isEqual:leading]) {
            objc_setAssociatedObject(slider, &kCRLeadingKey, leading, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CRLocalized(@"Enter Value")
        message:[NSString stringWithFormat:CRLocalized(@"From %1$@ to %2$@."), [self numberText:min], [self textForValue:max]]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.keyboardType = [self decimals] ? UIKeyboardTypeDecimalPad : UIKeyboardTypeNumberPad;
        field.text = [self numberText:slider.value];
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:CRLocalized(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:CRLocalized(@"Set") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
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

// App list row that shows how many apps the list holds, at the trailing end beside the chevron (a stray
// whitelisted app is easy to miss otherwise). The row's own getter must stay as it is, since AltList
// reads the list through it.
@interface CRCountLinkCell : PSTableCell
@end

@implementation CRCountLinkCell {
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
    // From the shared settings store, which also sees changes made from SpringBoard; the page's own read
    // as a fallback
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

// Icon Color / Background row: its title, the current choice by name and a swatch of it
@interface CRColorCell : PSTableCell
@end

@implementation CRColorCell {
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
    BOOL background = [[specifier propertyForKey:@"key"] isEqualToString:@"Background"];
    NSString *setting = CRPref(background ? @"Background" : @"IconColor") ?: (background ? @"Blur" : @"Default");
    NSString *hex = CRPref(background ? @"BackgroundColor" : @"IconCustomColor");
    UIColor *color = background ? CRBackgroundColorFor(setting, hex) : CRIconColorFor(setting, hex);
    if ([setting isEqualToString:@"Custom"]) _valueLabel.text = CRLocalized(@"Custom");
    else if (background) _valueLabel.text = CRLocalized(@"System Blur");
    else _valueLabel.text = CRLocalized(CRPresetColor(setting) ? setting : @"Default");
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
@interface CRPreviewCell : PSTableCell
@end

@implementation CRPreviewCell {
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
        id value = CRPref(key);
        return [value respondsToSelector:@selector(doubleValue)] ? MAX(min, MIN(max, [value doubleValue])) : fallback;
    };
    CGFloat size = round(number(@"ButtonSize", 56, 44, 96));
    BOOL rounded = number(@"ButtonShape", 0, 0, 1) == 1;
    NSInteger theme = (NSInteger)round(number(@"Theme", 0, 0, 2));
    BOOL cancels = number(@"AutoRotate", 0, 0, 1) != 0 && number(@"TapToCancel", 1, 0, 1) != 0;
    NSBundle *bundle = [NSBundle bundleForClass:[CRPreviewCell class]];
    NSString *caption = [bundle localizedStringForKey:(cancels ? @"Cancel?" : @"Rotate?") value:nil table:@"Tweak"];

    UIView *button = [UIView new];
    button.overrideUserInterfaceStyle = theme == 1 ? UIUserInterfaceStyleLight : theme == 2 ? UIUserInterfaceStyleDark : UIUserInterfaceStyleUnspecified;
    CRBuildButtonLook(button, size, rounded, CRIconColorFor(CRPref(@"IconColor"), CRPref(@"IconCustomColor")),
                      CRBackgroundColorFor(CRPref(@"Background"), CRPref(@"BackgroundColor")), caption);
    button.alpha = round(number(@"ButtonOpacity", 100, 20, 100)) / 100.0;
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
