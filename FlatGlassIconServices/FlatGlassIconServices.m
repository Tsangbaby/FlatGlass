//
//  FlatGlassIconServices.m
//  注入 iconservicesagent 的钩子层。
//
//  地址对照（原 dylib 基址 0）：
//     0x4000   StartFlatGlassIconServices
//     0x4224   IsImageRenderer
//     0x4308   notify block
//     0x4310   InvalidateCache
//     0x462c   ResourceImage
//     0x48e0   ComposedImage
//     0x4bec   WrapImage
//     0x4c88   ReadProperty
//

#import "FGInternal.h"
#import "FGPrivateCalls.h"
#include <dlfcn.h>
#include <unistd.h>
#include <sys/sysctl.h>
#include <stdlib.h>
#if defined(FG_ROOTHIDE) && FG_ROOTHIDE
#include <roothide.h>
#endif

int  FGModeToken = -1;
Class FGImageClass = Nil;
Class FGAppRecipeClass = Nil;
Class FGResourceClass = Nil;
IMP  FGOriginalResourceImage = NULL;
IMP  FGOriginalComposedImage = NULL;

void (*FGLog)(NSString *message) = NULL;

static NSString *const kICSCacheDir =
    @"/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.lsd.iconscache/Library/Caches/com.apple.IconsCache";
static NSString *const kModeMarkerName  = @".flatglass-mode";
static NSString *const kModeNotifyName  = @"local.lumid.flatglass.iconservices-mode";
static NSString *const kIconsCacheGroup = @"systemgroup.com.apple.lsd.iconscache";

// 实际使用的图标缓存目录。iOS 15 上 SystemGroup 容器可能以 UUID 命名，
// 写死的 systemgroup.com.apple.lsd.iconscache 路径不存在时缓存永远清不掉，
// 系统一直返回旧图标——表现为"切换模式、注销都不生效"。启动时解析一次。
static NSString *FGIconsCacheDir = nil;

#pragma mark - 状态（供设置面板显示诊断）

// local.lumid.flatglass.agent-status 的 64 位 state：
//   bit0 已注入  bit1 资源钩子  bit2 合成钩子  bit3 找到缓存目录  bit4 已清过缓存
//   bit8..11 当前模式+1   bit16..31 合成调用次数   bit32..47 实际绘制次数
enum {
    FGStatusLoaded      = 1u << 0,
    FGStatusResource    = 1u << 1,
    FGStatusCompositor  = 1u << 2,
    FGStatusCacheFound  = 1u << 3,
    FGStatusInvalidated = 1u << 4,
};
static int FGStatusToken = -1;
static uint32_t FGStatusFlags = 0;
static uint32_t FGComposedCalls = 0;
static uint32_t FGRenderedIcons = 0;

// 运行在哪个进程：iconservicesagent（正常路径）或 SpringBoard（iOS 15 上图标
// 可能在 SpringBoard 进程内合成，这里也挂同样的钩子，但不清缓存、不退出）。
static BOOL FGIsAgent = NO;
static NSMutableDictionary *FGFileStatus = nil;
static NSString *FGLastNote = @"";

// 诊断文件：越狱为注入进程开放了 jbroot/var/mobile 的读写，
// 不依赖 notify（沙盒可能拦截 notify_set_state），设置页直接读这个文件。
static NSString *FGStatusFilePath(void) {
    NSString *name = FGIsAgent ? @"local.lumid.flatglass.status-agent.plist"
                               : @"local.lumid.flatglass.status-springboard.plist";
    NSString *path = [@"/var/mobile/Library/Preferences" stringByAppendingPathComponent:name];
#if defined(FG_ROOTHIDE) && FG_ROOTHIDE
    return jbroot(path);
#else
    return [@"/var/jb" stringByAppendingString:path];
#endif
}

static void FGWriteStatusFile(void) {
    @synchronized ([NSProcessInfo class]) {
        if (!FGFileStatus) FGFileStatus = [NSMutableDictionary dictionary];
        FGFileStatus[@"pid"] = @(getpid());
        FGFileStatus[@"time"] = [NSDate date];
        FGFileStatus[@"flags"] = @(__atomic_load_n(&FGStatusFlags, __ATOMIC_RELAXED));
        FGFileStatus[@"mode"] = @(FGCurrentMode());
        FGFileStatus[@"composed"] = @(__atomic_load_n(&FGComposedCalls, __ATOMIC_RELAXED));
        FGFileStatus[@"drawn"] = @(__atomic_load_n(&FGRenderedIcons, __ATOMIC_RELAXED));
        FGFileStatus[@"note"] = FGLastNote ?: @"";
        BOOL ok = [FGFileStatus writeToFile:FGStatusFilePath() atomically:YES];
        if (FGIsAgent && FGIconsCacheDir) {
            // agent 不一定能写 jbroot：再写一份到它自己拥有的缓存目录，SpringBoard 会转抄。
            [FGFileStatus writeToFile:[FGIconsCacheDir stringByAppendingPathComponent:@".flatglass-status.plist"] atomically:YES];
        }
        (void)ok;
    }
}

static void FGNote(NSString *note) {
    // 保留最近 4 条，便于在设置页看到整个过程。
    @synchronized ([NSProcessInfo class]) {
        NSMutableArray *parts = [[FGLastNote componentsSeparatedByString:@"\n"] mutableCopy];
        [parts removeObject:@""];
        [parts addObject:note];
        while (parts.count > 6) [parts removeObjectAtIndex:0];
        FGLastNote = [parts componentsJoinedByString:@"\n"];
    }
    NSLog(@"FlatGlass: %@", note);
    FGWriteStatusFile();
}

static void FGPublishStatus(void) {
    if (FGStatusToken == -1 &&
        notify_register_check("local.lumid.flatglass.agent-status", &FGStatusToken) != NOTIFY_STATUS_OK) {
        FGStatusToken = -1;
    }
    uint64_t calls = __atomic_load_n(&FGComposedCalls, __ATOMIC_RELAXED);
    uint64_t drawn = __atomic_load_n(&FGRenderedIcons, __ATOMIC_RELAXED);
    if (calls > 0xFFFF) calls = 0xFFFF;
    if (drawn > 0xFFFF) drawn = 0xFFFF;
    uint64_t state = (uint64_t)__atomic_load_n(&FGStatusFlags, __ATOMIC_RELAXED)
                   | ((uint64_t)((FGCurrentMode() + 1) & 0xF) << 8)
                   | (calls << 16) | (drawn << 32);
    if (FGIsAgent) notify_set_state(FGStatusToken, state);
    FGWriteStatusFile();
}

static void FGCount(uint32_t *counter) {
    uint32_t n = __atomic_add_fetch(counter, 1, __ATOMIC_RELAXED);
    if (n <= 32 || (n & 15) == 0) FGPublishStatus();   // 别每次都走 IPC
}

// IconServices 自己的持久缓存对象（iOS 15 上 SpringBoard 进程内就有一份）。
static id FGSystemIconCache(void) {
    @try {
        id manager = FGPrivateObject(objc_getClass("ISIconManager"), @selector(sharedInstance));
        id cache = FGPrivateObject(manager, @selector(iconCache));
        if (!cache) cache = FGPrivateObject(objc_getClass("ISIconCache"), @selector(defaultIconCache));
        return cache;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static NSString *FGResolveIconsCacheDir(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];

    // 0. 直接问 IconServices：缓存对象的 cachePath，或 ISDefaults 的 cacheURL。
    @try {
        id cache = FGSystemIconCache();
        NSString *p = FGPrivateObject(cache, @selector(cachePath));
        if (![p isKindOfClass:[NSString class]]) {
            NSURL *u = FGPrivateObject(cache, @selector(cacheURL));
            p = [u isKindOfClass:[NSURL class]] ? u.path : nil;
        }
        if (![p isKindOfClass:[NSString class]]) {
            id defaults = FGPrivateObject(objc_getClass("ISDefaults"), @selector(sharedInstance));
            NSURL *u = FGPrivateObject(defaults, @selector(cacheURL));
            p = [u isKindOfClass:[NSURL class]] ? u.path : nil;
        }
        if ([p isKindOfClass:[NSString class]] && p.length) [candidates addObject:p];
    } @catch (__unused NSException *e) {}

    // 1. libcontainermanager：按 system group 标识解析真实路径（UUID 命名时必需）。
    // 返回值所有权未公开，只调用一次，不 free（避免对非堆指针 free 导致进程崩溃）。
    typedef const char *(*FGGroupPathFn)(int, const char *, uint64_t *);
    FGGroupPathFn groupPath = (FGGroupPathFn)dlsym(RTLD_DEFAULT, "container_system_group_path_for_identifier");
    if (groupPath) {
        uint64_t err = 0;
        const char *root = groupPath(0, kIconsCacheGroup.UTF8String, &err);
        if (root && root[0]) {
            [candidates addObject:[[NSString stringWithUTF8String:root]
                                   stringByAppendingPathComponent:@"Library/Caches/com.apple.IconsCache"]];
        }
    }
    // 2. 新系统上的具名路径。
    [candidates addObject:kICSCacheDir];
    // 3. 老位置（进程 home 下）。
    [candidates addObject:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/com.apple.IconsCache"]];
    [candidates addObject:@"/var/mobile/Library/Caches/com.apple.IconsCache"];

    for (NSString *path in candidates) {
        BOOL dir = NO;
        if ([fm fileExistsAtPath:path isDirectory:&dir] && dir) return path;
    }

    // 4. 最后手段：扫描 SystemGroup 容器的元数据。
    NSString *base = @"/private/var/containers/Shared/SystemGroup";
    for (NSString *entry in [fm contentsOfDirectoryAtPath:base error:NULL]) {
        NSString *root = [base stringByAppendingPathComponent:entry];
        NSDictionary *meta = [NSDictionary dictionaryWithContentsOfFile:
            [root stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"]];
        if (![meta[@"MCMMetadataIdentifier"] isEqual:kIconsCacheGroup]) continue;
        NSString *path = [root stringByAppendingPathComponent:@"Library/Caches/com.apple.IconsCache"];
        BOOL dir = NO;
        if ([fm fileExistsAtPath:path isDirectory:&dir] && dir) return path;
    }
    return nil;
}

#pragma mark - 工具

// 原 0x4c88 ReadProperty：KVC 取值，抛异常就当没有。
static id ReadProperty(id object, NSString *key) {
    if (!object) return nil;
    @try {
        return [object valueForKey:key];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

// 原 0x4bec WrapImage
id FGWrapImage(CGImageRef img, double scale) {
    if (!img) return nil;
    @try {
        Method init = class_getInstanceMethod(FGImageClass, @selector(initWithCGImage:scale:));
        if (!FGMethodIs(init, 2, "@", @encode(CGImageRef), @encode(CGFloat))) return nil;
        return [(id<FGPrivateImage>)[FGImageClass alloc] initWithCGImage:img scale:scale];
    } @finally {
        CGImageRelease(img);
    }
}

// 原 0x4224 IsImageRenderer：签名必须严格匹配
static BOOL IsImageRenderer(Method m) {
    return FGMethodIs(m, 2, "@", @encode(CGSize), @encode(CGFloat));
}

// 当前模式：notify state 1..4 -> Mode 0..3；其它一律 -1
int FGCurrentMode(void) {
    if (FGModeToken == -1) return -1;
    uint64_t state = 0;
    if (notify_get_state(FGModeToken, &state) != 0) return -1;
    if (state - 1 > 3) return -1;
    return (int)(state - 1);
}

#pragma mark - 缓存失效

// 原 0x4310 InvalidateCache
//
// force = YES 时，一旦标记文件被成功改写就 exit(0) 主动结束 iconservicesagent，
// 让 launchd 拉起一个干净的进程 —— 这是"图标真的会变"的关键一步。
static void InvalidateCache(BOOL force) {
    const int mode = FGCurrentMode();
    if (mode < 0) return;

    NSString *cacheDir = FGIconsCacheDir;
    if (!cacheDir && FGIsAgent) {
        NSLog(@"FlatGlass: icon cache directory not found; cannot invalidate cached icons.");
        return;
    }
    // SpringBoard 找不到缓存目录时，标记文件放 jbroot 偏好目录，仍可调用 ISIconCache clear。
    NSString *markerPath = (cacheDir && FGIsAgent)
        ? [cacheDir stringByAppendingPathComponent:kModeMarkerName]
        : [[FGStatusFilePath() stringByDeletingLastPathComponent]
              stringByAppendingPathComponent:@"local.lumid.flatglass.springboard-cache-mode"];
    NSString *content    = [NSString stringWithFormat:@"1:%ld", (long)mode];
    NSString *existing   = [NSString stringWithContentsOfFile:markerPath
                                                     encoding:NSUTF8StringEncoding
                                                        error:NULL];

    if ([existing isEqualToString:content]) return;   // 已经完全一致，什么都不用做

    if (!existing) {
        // 没有标记文件：只有当"本来就不该有"（Off）或 state 非法时才跳过
        uint64_t state = 0;
        if (notify_get_state(FGModeToken, &state) != 0) return;
        if (state == 3) return;                       // state 3 == Mode 2 == Off
        if (state - 5 < (uint64_t)-4) return;         // state < 1
    }

    NSFileManager *fm = [NSFileManager defaultManager];

    // 先走 IconServices 自己的 -[ISIconCache clear]（SpringBoard 里可用，不需要文件权限）。
    @try {
        id cache = FGSystemIconCache();
        if ([cache respondsToSelector:@selector(clear)]) {
            ((void (*)(id, SEL))objc_msgSend)(cache, @selector(clear));
            FGNote([NSString stringWithFormat:@"ISIconCache clear called (mode %d)", mode]);
        }
    } @catch (__unused NSException *e) {}

    NSArray *entries  = (cacheDir && FGIsAgent) ? [fm contentsOfDirectoryAtPath:cacheDir error:NULL] : @[];
    if (FGIsAgent && cacheDir && !entries && ![fm fileExistsAtPath:cacheDir]) return;

    for (NSString *entry in entries) {
        if ([entry isEqualToString:kModeMarkerName]) continue;
        NSString *path = [cacheDir stringByAppendingPathComponent:entry];
        if (![fm removeItemAtPath:path error:NULL]) break;
    }

    BOOL wrote = [content writeToFile:markerPath
                           atomically:YES
                             encoding:NSUTF8StringEncoding
                                error:NULL];
    NSLog(@"FlatGlass: icon cache cleared for mode %d at %@ (marker %@).", mode, cacheDir, wrote ? @"written" : @"FAILED");
    if (wrote) {
        __atomic_or_fetch(&FGStatusFlags, FGStatusInvalidated, __ATOMIC_RELAXED);
        FGPublishStatus();
    }
    if (!wrote) FGNote([NSString stringWithFormat:@"cache marker write FAILED at %@", cacheDir]);
    if (wrote && !FGIsAgent) {
        // SpringBoard 绝不退出：让刷新模块重新加载主屏图标（marker 已一致，不会循环）。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ notify_post(kModeNotifyName.UTF8String); });
        return;
    }
    if (force && wrote) {
        exit(0);       // 主动退出，让系统重新拉起 agent 并重建图标缓存
    }
}

#pragma mark - 两个替换实现

// 原 0x462c ResourceImage —— ISAssetCatalogResource 的 -imageForSize:scale:
static id ResourceImage(id self, SEL _cmd, CGSize size, double scale) {
    const int mode = FGCurrentMode();
    FGRenderDimensions dims;
    if (mode >= 0 && mode != 2 && FGResolveRenderDimensions(size.width, size.height, scale, &dims)) {
        @try {
            id catalog = FGPrivateObject(self, @selector(catalog));
            NSString *name = FGPrivateObject(self, @selector(imageName));
            if (catalog && [name isKindOfClass:[NSString class]] && name.length) {
                SEL sel = @selector(catalogAppearance);
                Method appearanceMethod = FGGetMethod(self, sel);
                uint64_t appearance = 0;
                if (appearanceMethod) {
                    if (FGMethodIs(appearanceMethod, 0, "Q", NULL, NULL) ||
                        FGMethodIs(appearanceMethod, 0, "q", NULL, NULL)) {
                        appearance = ((uint64_t (*)(id, SEL))objc_msgSend)(self, sel);
                    } else {
                        appearance = UINT64_MAX;    // 未知 ABI：交回系统
                    }
                }
                if (appearance <= 2 && FGHasStack(catalog, name)) {
                    CGImageRef img = mode == 1
                        ? NGCreateGlassIconContent(catalog, name, (uint32_t)appearance, dims.pixelSide)
                        : NGCreateFlatIcon(catalog, name, (uint32_t)appearance, dims.pixelSide);
                    id wrapped = FGWrapImage(img, dims.imageScale);
                    if (wrapped) {
                        FGCount(&FGRenderedIcons);
                        return wrapped;
                    }
                }
            }
        } @catch (__unused NSException *e) {
            // 私有实现变更时仍走原渲染路径。
        }
    }
    if (!FGOriginalResourceImage) return nil;
    return ((id (*)(id, SEL, CGSize, double))FGOriginalResourceImage)(self, _cmd, size, scale);
}

// 原 0x48e0 ComposedImage —— ISCompositor 的 -imageForSize:scale:
static id ComposedImage(id self, SEL _cmd, CGSize size, double scale) {
    if (!FGOriginalComposedImage) return nil;
    id<FGPrivateImage> original =
        ((id (*)(id, SEL, CGSize, double))FGOriginalComposedImage)(self, _cmd, size, scale);
    FGCount(&FGComposedCalls);
    const int mode = FGCurrentMode();
    if (mode != 1 && mode != 3) return original;
    @try {
        if (!FGMethodIs(FGGetMethod(original, @selector(CGImage)), 0, @encode(CGImageRef), NULL, NULL) ||
            !FGMethodIs(FGGetMethod(original, @selector(scale)), 0, @encode(CGFloat), NULL, NULL)) return original;

        id elements = ReadProperty(self, @"elements");
        id first = FGPrivateObject(elements, @selector(firstObject));
        id recipe = ReadProperty(first, @"recipe") ?: ReadProperty(self, @"recipe");
        if (!FGAppRecipeClass || ![recipe isKindOfClass:FGAppRecipeClass]) return original;

        CGImageRef cg = [original CGImage];
        if (!cg) return original;
        size_t side = CGImageGetWidth(cg);
        if (side != CGImageGetHeight(cg) || side > FG_MAX_PIXELS) return original;
        const CGFloat srcScale = [original scale];
        if (!isnormal(srcScale) || srcScale <= 0) return original;
        FGComposedStyle style = FGComposedStyleForMode(mode, mode == 1 && FGHasLayeredPrimaryResource(self));
        CGImageRef out = style == FGRenderGlassed ? NGCreateGlassedImage(cg) : NGCreateRimmedImage(cg);
        id wrapped = FGWrapImage(out, srcScale);
        if (!wrapped) return original;
        FGCount(&FGRenderedIcons);
        return wrapped;
    } @catch (__unused NSException *e) {
        return original;
    }
}

#pragma mark - SpringBoard：绕过持久图标缓存

// iOS 15 上 SpringBoard 在进程内合成图标，但先查 lsd 的持久缓存；那个目录对
// SpringBoard 只读，清不掉，命中的都是旧图标。效果开启时：查缓存一律当未命中
// （强制重新合成，走我们的钩子），并且不把加工过的图标写回缓存，
// 这样关闭效果后缓存里仍然是原版图标。
static IMP FGOriginalFindUnit = NULL;
static IMP FGOriginalAddUnit = NULL;
static IMP FGOriginalWriteUnit = NULL;
static uint32_t FGBypassedLookups = 0;

static BOOL FGEffectActive(void) {
    const int mode = FGCurrentMode();
    return mode >= 0 && mode != 2;
}

static BOOL FGBypassEnabled = NO;   // test6 证明：未命中会转给图标服务进程重试，不会在 SpringBoard 合成

static BOOL FindUnit(id self, SEL _cmd, id icon, id descriptor, id *uuid, id *token) {
    if (FGBypassEnabled && FGEffectActive()) {
        uint32_t n = __atomic_add_fetch(&FGBypassedLookups, 1, __ATOMIC_RELAXED);
        if (n == 1 || (n & 63) == 0) FGNote([NSString stringWithFormat:@"cache lookups bypassed: %u", n]);
        return NO;
    }
    return ((BOOL (*)(id, SEL, id, id, id *, id *))FGOriginalFindUnit)(self, _cmd, icon, descriptor, uuid, token);
}

static id AddUnit(id self, SEL _cmd, id data) {
    if (FGBypassEnabled && FGEffectActive()) return nil;
    return ((id (*)(id, SEL, id))FGOriginalAddUnit)(self, _cmd, data);
}

static BOOL WriteUnit(id self, SEL _cmd, id unit) {
    if (FGBypassEnabled && FGEffectActive()) return NO;
    return ((BOOL (*)(id, SEL, id))FGOriginalWriteUnit)(self, _cmd, unit);
}

__attribute__((unused)) static void FGInstallCacheBypass(void) {
    Class cacheClass = objc_getClass("ISIconCache");
    Class storeClass = objc_getClass("ISStore");
    SEL findSel = @selector(findStoreUnitForIcon:descriptor:UUID:validationToken:);
    Method mFind = cacheClass ? class_getInstanceMethod(cacheClass, findSel) : NULL;
    Method mAdd = storeClass ? class_getInstanceMethod(storeClass, @selector(addUnitWithData:)) : NULL;
    Method mWrite = storeClass ? class_getInstanceMethod(storeClass, @selector(writeStoreUnit:)) : NULL;
    const char *findType = mFind ? method_getTypeEncoding(mFind) : NULL;
    BOOL okFind = findType && (findType[0] == 'B' || findType[0] == 'c') && method_getNumberOfArguments(mFind) == 6;
    if (okFind) {
        FGOriginalFindUnit = method_getImplementation(mFind);
        class_replaceMethod(cacheClass, findSel, (IMP)FindUnit, findType);
    }
    if (mAdd && method_getNumberOfArguments(mAdd) == 3 && method_getTypeEncoding(mAdd)[0] == '@') {
        FGOriginalAddUnit = method_getImplementation(mAdd);
        class_replaceMethod(storeClass, @selector(addUnitWithData:), (IMP)AddUnit, method_getTypeEncoding(mAdd));
    }
    const char *writeType = mWrite ? method_getTypeEncoding(mWrite) : NULL;
    if (writeType && (writeType[0] == 'B' || writeType[0] == 'c') && method_getNumberOfArguments(mWrite) == 3) {
        FGOriginalWriteUnit = method_getImplementation(mWrite);
        class_replaceMethod(storeClass, @selector(writeStoreUnit:), (IMP)WriteUnit, writeType);
    }
    FGNote([NSString stringWithFormat:@"cache bypass find=%d add=%d write=%d",
            FGOriginalFindUnit != NULL, FGOriginalAddUnit != NULL, FGOriginalWriteUnit != NULL]);
}

#pragma mark - SpringBoard：直接加工主屏图标图片

// test7 证实：iOS 15.4.1 + Dopamine-roothide 下图标由 iconservicesagent 生成，
// 但它没有被注入（进程在、我们的状态文件不在）。于是改在 SpringBoard 里，
// 对 -[SBLeafIcon generateIconImageWithInfo:] / -[SBIcon unmaskedIconImageWithInfo:]
// 返回的 UIImage 做同样的玻璃边缘处理。agent 能注入的设备上（agent-status bit0）
// 这条路自动让位，避免处理两次。
typedef struct { CGSize size; double scale; double continuousCornerRadius; } FGSBIconImageInfo;
static IMP FGOrigGenerate = NULL, FGOrigUnmasked = NULL;
static int FGAgentStatusToken = -1;

static BOOL FGAgentDoesTheWork(void) {
    if (FGAgentStatusToken == -1 &&
        notify_register_check("local.lumid.flatglass.agent-status", &FGAgentStatusToken) != NOTIFY_STATUS_OK) {
        FGAgentStatusToken = -1;
        return NO;
    }
    uint64_t st = 0;
    notify_get_state(FGAgentStatusToken, &st);
    return (st & 1) != 0;
}

// 原插件在 iOS 16 上加工的是 IconServices 给出的方形原图，再由 SpringBoard 套圆角。
// 所以这里也先拿方形原图渲染，再用 SpringBoard 已遮罩图的 alpha 裁成圆角。
static CGImageRef FGCreateClipped(CGImageRef rendered, CGImageRef masked) {
    size_t w = CGImageGetWidth(masked), h = CGImageGetHeight(masked);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, cs,
        kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    if (!ctx) return NULL;
    CGRect r = CGRectMake(0, 0, w, h);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, r, rendered);
    CGContextSetBlendMode(ctx, kCGBlendModeDestinationIn);
    CGContextDrawImage(ctx, r, masked);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return out;
}

static id FGProcessSBImage(id self, id image) {
    const int mode = FGCurrentMode();
    if (mode != 1 && mode != 3) return image;
    Class appIcon = objc_getClass("SBApplicationIcon");
    if (!appIcon || ![self isKindOfClass:appIcon]) return image;
    if (FGAgentDoesTheWork()) return image;
    Class uiImage = objc_getClass("UIImage");
    if (!uiImage || ![image isKindOfClass:uiImage]) return image;
    @try {
        CGImageRef cg = ((CGImageRef (*)(id, SEL))objc_msgSend)(image, @selector(CGImage));
        if (!cg) return image;
        size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
        if (w != h || w < 16 || w > FG_MAX_PIXELS) return image;
        CGFloat scale = ((CGFloat (*)(id, SEL))objc_msgSend)(image, @selector(scale));
        if (!isnormal(scale) || scale <= 0) scale = 1;
        FGCount(&FGComposedCalls);
        CGImageRef out = mode == 1 ? NGCreateGlassedImage(cg) : NGCreateRimmedImage(cg);
        if (!out) return image;
        id result = ((id (*)(Class, SEL, CGImageRef, CGFloat, NSInteger))objc_msgSend)(
            uiImage, @selector(imageWithCGImage:scale:orientation:), out, scale, 0);
        CGImageRelease(out);
        if (!result) return image;
        FGCount(&FGRenderedIcons);
        return result;
    } @catch (__unused NSException *e) {
        return image;
    }
}

static id SBGenerate(id self, SEL _cmd, FGSBIconImageInfo info) {
    id image = ((id (*)(id, SEL, FGSBIconImageInfo))FGOrigGenerate)(self, _cmd, info);
    const int mode = FGCurrentMode();
    Class appIcon = objc_getClass("SBApplicationIcon");
    Class uiImage = objc_getClass("UIImage");
    if ((mode != 1 && mode != 3) || !FGOrigUnmasked || !appIcon || ![self isKindOfClass:appIcon] ||
        !uiImage || ![image isKindOfClass:uiImage] || FGAgentDoesTheWork()) return image;
    @try {
        id square = ((id (*)(id, SEL, FGSBIconImageInfo))FGOrigUnmasked)(self, @selector(unmaskedIconImageWithInfo:), info);
        id glassed = FGProcessSBImage(self, square);
        if (!glassed || glassed == square) return image;
        CGImageRef masked = ((CGImageRef (*)(id, SEL))objc_msgSend)(image, @selector(CGImage));
        CGImageRef g = ((CGImageRef (*)(id, SEL))objc_msgSend)(glassed, @selector(CGImage));
        if (!masked || !g) return image;
        CGImageRef out = FGCreateClipped(g, masked);
        if (!out) return image;
        CGFloat scale = ((CGFloat (*)(id, SEL))objc_msgSend)(image, @selector(scale));
        if (!isnormal(scale) || scale <= 0) scale = 1;
        id result = ((id (*)(Class, SEL, CGImageRef, CGFloat, NSInteger))objc_msgSend)(
            uiImage, @selector(imageWithCGImage:scale:orientation:), out, scale, 0);
        CGImageRelease(out);
        return result ?: image;
    } @catch (__unused NSException *e) {
        return image;
    }
}

static id SBUnmasked(id self, SEL _cmd, FGSBIconImageInfo info) {
    id image = ((id (*)(id, SEL, FGSBIconImageInfo))FGOrigUnmasked)(self, _cmd, info);
    return FGProcessSBImage(self, image);
}

static BOOL FGIsIconInfoMethod(Method m) {
    if (!m || method_getNumberOfArguments(m) != 3) return NO;
    char ret[8] = {0}, arg[64] = {0};
    method_getReturnType(m, ret, sizeof(ret));
    method_getArgumentType(m, 2, arg, sizeof(arg));
    // {SBIconImageInfo={CGSize=dd}dd}
    return ret[0] == '@' && arg[0] == '{' && strstr(arg, "{CGSize=dd}dd}") != NULL;
}

static void FGInstallSpringBoardIconHooks(void) {
    Class leaf = objc_getClass("SBLeafIcon");
    Class icon = objc_getClass("SBIcon");
    SEL gen = @selector(generateIconImageWithInfo:);
    SEL unm = @selector(unmaskedIconImageWithInfo:);
    Method mGen = leaf ? class_getInstanceMethod(leaf, gen) : NULL;
    Method mUnm = icon ? class_getInstanceMethod(icon, unm) : NULL;
    if (FGIsIconInfoMethod(mGen)) {
        FGOrigGenerate = method_getImplementation(mGen);
        class_replaceMethod(leaf, gen, (IMP)SBGenerate, method_getTypeEncoding(mGen));
    }
    if (FGIsIconInfoMethod(mUnm)) {
        FGOrigUnmasked = method_getImplementation(mUnm);
        class_replaceMethod(icon, unm, (IMP)SBUnmasked, method_getTypeEncoding(mUnm));
    }
    char arg[64] = {0};
    if (mGen) method_getArgumentType(mGen, 2, arg, sizeof(arg));
    FGNote([NSString stringWithFormat:@"SB icon hooks generate=%d unmasked=%d (%s)",
            FGOrigGenerate != NULL, FGOrigUnmasked != NULL, arg]);
}

#pragma mark - SpringBoard：找出到底是谁在生成图标

static NSString *FGIconProcesses(void) {
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || !size) return @"?";
    size += size / 4;
    struct kinfo_proc *procs = malloc(size);
    if (!procs) return @"?";
    NSMutableArray *found = [NSMutableArray array];
    if (sysctl(mib, 4, procs, &size, NULL, 0) == 0) {
        for (size_t i = 0; i < size / sizeof(struct kinfo_proc); i++) {
            NSString *n = [NSString stringWithUTF8String:procs[i].kp_proc.p_comm] ?: @"";
            NSString *l = n.lowercaseString;
            if ([l containsString:@"icon"] || [l isEqualToString:@"lsd"])
                [found addObject:[NSString stringWithFormat:@"%@(%d)", n, procs[i].kp_proc.p_pid]];
        }
    }
    free(procs);
    return found.count ? [found componentsJoinedByString:@" "] : @"(none)";
}

static void FGSurveyIconPipeline(void) {
    @try {
        id manager = FGPrivateObject(objc_getClass("ISIconManager"), @selector(sharedInstance));
        NSString *svc = FGPrivateObject(objc_getClass("ISIconManager"), @selector(serviceName));
        NSXPCConnection *conn = FGPrivateObject(manager, @selector(connection));
        NSString *connName = [conn isKindOfClass:[NSXPCConnection class]] ? conn.serviceName : nil;
        int connPid = [conn isKindOfClass:[NSXPCConnection class]] ? conn.processIdentifier : 0;
        FGNote([NSString stringWithFormat:@"svc=%@ conn=%@ pid=%d", svc ?: @"?", connName ?: @"-", connPid]);
    } @catch (__unused NSException *e) {}
    FGNote([NSString stringWithFormat:@"procs: %@", FGIconProcesses()]);
    // 转抄 agent 写在缓存目录里的状态（SpringBoard 能读那个目录）。
    if (FGIconsCacheDir) {
        NSDictionary *agent = [NSDictionary dictionaryWithContentsOfFile:
            [FGIconsCacheDir stringByAppendingPathComponent:@".flatglass-status.plist"]];
        FGNote(agent ? [NSString stringWithFormat:@"agent(cache) pid %@ composed %@ drawn %@ %@",
                        agent[@"pid"], agent[@"composed"], agent[@"drawn"],
                        [[agent[@"note"] componentsSeparatedByString:@"\n"] lastObject] ?: @""]
                     : @"agent(cache) none");
    }
}

#pragma mark - 入口

__attribute__((constructor))
static void StartFlatGlassIconServices(void) {
    @autoreleasepool {
        NSString *proc = [[NSProcessInfo processInfo] processName];
        FGIsAgent = [proc isEqualToString:@"iconservicesagent"];
        if (!FGIsAgent && ![proc isEqualToString:@"SpringBoard"]) return;
        FGNote([NSString stringWithFormat:@"loaded into %@", proc]);

        FGImageClass      = objc_getClass("IFImage");
        FGAppRecipeClass  = objc_getClass("ISiOSAppRecipe");
        FGResourceClass   = objc_getClass("ISAssetCatalogResource");
        Class compositor  = objc_getClass("ISCompositor");

        Method mRes = FGResourceClass
            ? class_getInstanceMethod(FGResourceClass, @selector(imageForSize:scale:)) : NULL;
        Method mCmp = compositor
            ? class_getInstanceMethod(compositor, @selector(imageForSize:scale:)) : NULL;

        Method imageInit = class_getInstanceMethod(FGImageClass, @selector(initWithCGImage:scale:));
        BOOL canWrap = FGMethodIs(imageInit, 2, "@", @encode(CGImageRef), @encode(CGFloat));
        BOOL okRes = canWrap && IsImageRenderer(mRes)
                  && FGMethodIs(class_getInstanceMethod(FGResourceClass, @selector(catalog)), 0, "@", NULL, NULL)
                  && FGMethodIs(class_getInstanceMethod(FGResourceClass, @selector(imageName)), 0, "@", NULL, NULL);
        BOOL okCmp = canWrap && FGAppRecipeClass && IsImageRenderer(mCmp);

        // SpringBoard 里别在 dylib 加载时就碰 IconServices 单例，等主线程跑起来再解析。
        if (FGIsAgent) FGIconsCacheDir = FGResolveIconsCacheDir();
        FGStatusFlags = FGStatusLoaded
                      | (okRes ? FGStatusResource : 0)
                      | (okCmp ? FGStatusCompositor : 0)
                      | (FGIconsCacheDir ? FGStatusCacheFound : 0);
        FGPublishStatus();

        if (!okRes && !okCmp) {
            FGNote([NSString stringWithFormat:@"no compatible methods: IFImage=%d recipe=%d resource=%d compositor=%d",
                    FGImageClass != Nil, FGAppRecipeClass != Nil, FGResourceClass != Nil, compositor != Nil]);
            NSLog(@"FlatGlass: compatible IconServices methods were not found (IFImage=%d ISiOSAppRecipe=%d ISAssetCatalogResource=%d ISCompositor=%d).",
                  FGImageClass != Nil, FGAppRecipeClass != Nil, FGResourceClass != Nil, compositor != Nil);
            return;
        }

        if (notify_register_dispatch(kModeNotifyName.UTF8String, &FGModeToken,
                                     dispatch_get_main_queue(), ^(__unused int token) {
            FGPublishStatus();
            InvalidateCache(YES);
            if (!FGIsAgent) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ FGSurveyIconPipeline(); });
            }
        }) != NOTIFY_STATUS_OK) {
            FGModeToken = -1;
            FGNote(@"mode notification registration failed");
            return;
        }

        if (!FGIsAgent) {
            // SpringBoard：不动 IconServices，直接加工 SpringBoard 最终拿到的图标图片。
            FGInstallSpringBoardIconHooks();
            okRes = okCmp = NO;
        }
        if (okRes) {
            FGOriginalResourceImage = method_getImplementation(mRes);
            class_replaceMethod(FGResourceClass, @selector(imageForSize:scale:),
                                (IMP)ResourceImage, method_getTypeEncoding(mRes));
        }
        if (okCmp) {
            FGOriginalComposedImage = method_getImplementation(mCmp);
            class_replaceMethod(compositor, @selector(imageForSize:scale:),
                                (IMP)ComposedImage, method_getTypeEncoding(mCmp));
        }

        NSLog(@"FlatGlass: IconServices hooks installed (resource=%d compositor=%d) on iOS %@; mode=%d; cache=%@.",
              okRes, okCmp, [[NSProcessInfo processInfo] operatingSystemVersionString], FGCurrentMode(),
              FGIconsCacheDir ?: @"(not found)");
        FGNote([NSString stringWithFormat:@"hooks resource=%d compositor=%d cache=%@",
                okRes, okCmp, FGIconsCacheDir ?: @"(none)"]);
        FGPublishStatus();

        if (FGIsAgent) {
            InvalidateCache(NO);
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                FGIconsCacheDir = FGResolveIconsCacheDir();
                if (FGIconsCacheDir) __atomic_or_fetch(&FGStatusFlags, FGStatusCacheFound, __ATOMIC_RELAXED);
                FGNote([NSString stringWithFormat:@"SpringBoard cache=%@", FGIconsCacheDir ?: @"(none)"]);
                InvalidateCache(NO);
            });
            // 启动 20 秒后（图标都加载过了）做一次全链路普查，设置页可见。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                FGSurveyIconPipeline();
            });
        }
    }
}
