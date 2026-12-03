#ifndef FG_PREFERENCES_H
#define FG_PREFERENCES_H

#include <stdbool.h>
#include <stdint.h>

// Root.plist 的显示顺序是 0、3、1、2；notify state 则是 Mode + 1。
typedef enum {
    FGModeRemove = 0,
    FGModeArtwork = 1,
    FGModeOff = 2,
    FGModeEdge = 3,
} FGMode;

static inline bool FGDecodeMode(double value, FGMode *mode) {
    // 先检查范围，再转换；避免宽整数回绕、NaN 或小数截断为有效档位。
    if (!(value >= FGModeRemove && value <= FGModeEdge) || value != (int)value) return false;
    *mode = (FGMode)value;
    return true;
}

static inline uint64_t FGStateForMode(FGMode mode) {
    return (uint64_t)mode + 1;
}

#ifdef __OBJC__
#import <Foundation/Foundation.h>
#include <notify.h>

#if defined(FG_ROOTHIDE) && FG_ROOTHIDE
#include <roothide.h>
#endif

static NSString *const FGModeKey = @"Mode";
static const char FGSettingsChangedNotification[] = "local.lumid.flatglass.settings-changed";
static const char FGModeNotification[] = "local.lumid.flatglass.iconservices-mode";

static inline NSString *FGJailPath(NSString *path) {
#if defined(FG_ROOTHIDE) && FG_ROOTHIDE
    return jbroot(path);
#else
    return [@"/var/jb" stringByAppendingString:path];
#endif
}

static inline NSString *FGPreferencesPath(void) {
    // 首轮不回读、复制或删除旧偏好；Prefs 与 daemon 只用当前方案的路径。
#if defined(FG_ROOTHIDE) && FG_ROOTHIDE
    return jbroot(@"/var/mobile/Library/Preferences/local.lumid.flatglass.plist");
#else
    return @"/var/mobile/Library/Preferences/local.lumid.flatglass.plist";
#endif
}

static inline bool FGDecodePreferenceMode(id value, FGMode *mode) {
    return [value isKindOfClass:[NSNumber class]] && FGDecodeMode([value doubleValue], mode);
}

static inline FGMode FGReadMode(void) {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:FGPreferencesPath()];
    FGMode mode = FGModeRemove;
    FGDecodePreferenceMode(prefs[FGModeKey], &mode);
    return mode;
}

// 直接把模式写进 notify state 并广播，不经过 flatglass 守护进程。
// iOS 15–17 的 RootHide Bootstrap 等半越狱环境里，launchd 守护进程经常
// 起不来（或根本不支持），此时 state 永远是 0，两个注入库都会把模式当作
// 无效（-1）而完全透传——表现就是“装了没任何效果”。设置面板和 SpringBoard
// 都调用这里作为兜底；守护进程在时它看到 state 已一致，不会重复广播。
static inline bool FGPublishModeState(FGMode mode) {
    int token = -1;
    if (notify_register_check(FGModeNotification, &token) != NOTIFY_STATUS_OK) return false;
    const uint64_t want = FGStateForMode(mode);
    uint64_t have = 0;
    bool ok = notify_get_state(token, &have) == NOTIFY_STATUS_OK;
    if (ok && have != want) {
        ok = notify_set_state(token, want) == NOTIFY_STATUS_OK &&
             notify_post(FGModeNotification) == NOTIFY_STATUS_OK;
    }
    notify_cancel(token);
    return ok;
}

// 当前 notify state 是否已被任何一方发布过（0 表示开机后从未发布）。
static inline bool FGModeStatePublished(void) {
    int token = -1;
    if (notify_register_check(FGModeNotification, &token) != NOTIFY_STATUS_OK) return false;
    uint64_t state = 0;
    bool published = notify_get_state(token, &state) == NOTIFY_STATUS_OK && state != 0;
    notify_cancel(token);
    return published;
}
#endif // __OBJC__

#endif // FG_PREFERENCES_H
