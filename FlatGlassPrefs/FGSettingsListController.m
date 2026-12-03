//
//  FGSettingsListController.m
//  FlatGlassPrefs.bundle
//
//  由 FlatGlassPrefs 二进制（169248 字节）反汇编还原。
//  地址对照：0x4000 localized: / 0x418c specifiers / 0x44e4 readMode: / 0x456c writeMode:specifier:
//

#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <notify.h>
#import "../Shared/FGPreferences.h"

@interface FGSettingsListController : PSListController
@end

static NSString *FGDiagnosticsText(void);

@implementation FGSettingsListController

// 原 0x4000：手动做本地化，而不是靠 NSBundle 的默认机制。
// 原因：这个 bundle 只有 en.lproj / ru.lproj，且 Settings 进程的
// preferredLanguages 不一定落在 bundle 的 localizations 里，必须显式挑一次。
- (NSString *)localized:(NSString *)key {
    NSBundle *bundle = [NSBundle bundleForClass:[FGSettingsListController class]];

    NSString *language = [[NSBundle preferredLocalizationsFromArray:[bundle localizations]
                                                     forPreferences:[NSLocale preferredLanguages]]
                          firstObject];
    if (!language) language = @"en";

    NSString *lproj = [bundle pathForResource:language ofType:@"lproj"];
    NSBundle *target = lproj ? [NSBundle bundleWithPath:lproj] : bundle;
    return [target localizedStringForKey:key value:nil table:@"FlatGlass"];
}

// 原 0x418c：把 Root.plist 里写死英文的 footer 与 Mode 标题替换成当前语言。
- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }

    for (PSSpecifier *spec in _specifiers) {
        // footerText → 本地化文本（Root.plist 里存的是 key 本身）
        if ([spec propertyForKey:@"footerText"]) {
            [spec setProperty:[self localized:@"footer"] forKey:@"footerText"];
        }

        // Mode 这一行的标题 + 四个选项的标题字典
        if ([[spec propertyForKey:@"key"] isEqualToString:@"Mode"]) {
            [spec setName:[self localized:@"mode"]];
            [spec setTitleDictionary:@{
                @(FGModeRemove)  : [self localized:@"remove"],
                @(FGModeEdge)    : [self localized:@"edge"],
                @(FGModeArtwork) : [self localized:@"artwork"],
                @(FGModeOff)     : [self localized:@"off"],
            }];
        }
    }
    // 末尾追加一个只有页脚的分组，显示诊断信息。每次重新加载设置页都会刷新。
    static NSString *const kDiagID = @"FGDiagnostics";
    PSSpecifier *diag = nil;
    for (PSSpecifier *spec in _specifiers) {
        if ([spec.identifier isEqualToString:kDiagID]) { diag = spec; break; }
    }
    if (!diag) {
        diag = [PSSpecifier groupSpecifierWithID:kDiagID];
        [_specifiers addObject:diag];
    }
    [diag setProperty:[@"Diagnostics\n" stringByAppendingString:FGDiagnosticsText()] forKey:@"footerText"];
    return _specifiers;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadSpecifiers];
}

// 诊断：读取两个注入库通过 notify state 报告的状态，拼成一段给用户看的文字。
// 不需要终端或电脑，打开设置页就能判断卡在哪一步。
static uint64_t FGReadState(const char *name) {
    int token = -1;
    uint64_t state = 0;
    if (notify_register_check(name, &token) == NOTIFY_STATUS_OK) {
        notify_get_state(token, &state);
        notify_cancel(token);
    }
    return state;
}

static NSString *FGDiagnosticsText(void) {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    const uint64_t sb = FGReadState("local.lumid.flatglass.springboard-status");
    const uint64_t agent = FGReadState("local.lumid.flatglass.agent-status");
    const uint64_t mode = FGReadState(FGModeNotification);

    [lines addObject:[NSString stringWithFormat:@"SpringBoard: %@", sb ? @"injected ✓" : @"NOT injected ✗"]];
    [lines addObject:[NSString stringWithFormat:@"Mode state: %@",
        (mode >= 1 && mode <= 4) ? [NSString stringWithFormat:@"%llu (mode %llu) ✓", mode, mode - 1] : @"not published ✗"]];
    if (!(agent & 1)) {
        [lines addObject:@"iconservicesagent: NOT injected ✗ (or not started since boot; open an app and come back)"];
    } else {
        [lines addObject:[NSString stringWithFormat:@"iconservicesagent: injected ✓  hooks: resource %@ / compositor %@",
            (agent & 2) ? @"✓" : @"✗", (agent & 4) ? @"✓" : @"✗"]];
        [lines addObject:[NSString stringWithFormat:@"Icon cache dir: %@  cleared: %@",
            (agent & 8) ? @"found ✓" : @"NOT found ✗", (agent & 16) ? @"yes" : @"no"]];
        const uint64_t agentMode = (agent >> 8) & 0xF;
        [lines addObject:[NSString stringWithFormat:@"Agent sees mode: %@  composed: %llu  drawn: %llu",
            agentMode ? [NSString stringWithFormat:@"%llu", agentMode - 1] : @"none ✗",
            (agent >> 16) & 0xFFFF, (agent >> 32) & 0xFFFF]];
    }
    for (NSString *who in @[@"agent", @"springboard"]) {
        NSString *file = [NSString stringWithFormat:@"/var/mobile/Library/Preferences/local.lumid.flatglass.status-%@.plist", who];
        NSDictionary *st = [NSDictionary dictionaryWithContentsOfFile:FGJailPath(file)];
        if (!st) {
            [lines addObject:[NSString stringWithFormat:@"[%@ file] none", who]];
            continue;
        }
        NSDate *t = st[@"time"];
        long ago = [t isKindOfClass:[NSDate class]] ? (long)-[t timeIntervalSinceNow] : -1;
        [lines addObject:[NSString stringWithFormat:@"[%@ file] pid %@, %lds ago, flags %@, mode %@, composed %@, drawn %@",
            who, st[@"pid"], ago, st[@"flags"], st[@"mode"], st[@"composed"], st[@"drawn"]]];
        for (NSString *n in [st[@"note"] componentsSeparatedByString:@"\n"]) if (n.length) [lines addObject:[@"  " stringByAppendingString:n]];
    }
    return [lines componentsJoinedByString:@"\n"];
}

// 原 0x44e4：读 Mode，越界（<0 或 >3）当 0 处理。
- (id)readMode:(PSSpecifier *)spec {
    return @(FGReadMode());
}

// 原 0x456c：写 Mode 并广播。注意它写的是「只含 Mode 一个键」的新字典，
// 也就是整份 plist 被覆盖——目前 plist 里确实只有这一个键，维护时若要
// 加新键，这里必须改成「读出 → 改 → 写回」。
- (void)writeMode:(id)value specifier:(PSSpecifier *)spec {
    FGMode mode;
    if (!FGDecodePreferenceMode(value, &mode)) return;

    BOOL ok = [@{ FGModeKey: @(mode) } writeToFile:FGPreferencesPath() atomically:YES];
    if (ok) {
        notify_post(FGSettingsChangedNotification);
        // 守护进程不在时也要生效：设置面板自己发布 state。
        FGPublishModeState(mode);
        return;
    }

    // 写失败：回滚 UI 并弹窗
    [self reloadSpecifier:spec animated:NO];
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"FlatGlass"
                                            message:[self localized:@"save_failed"]
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
