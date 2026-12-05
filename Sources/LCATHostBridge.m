#import "LCATHostBridge.h"
#import "LCATCommon.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <sys/stat.h>

@implementation LCATAppEntry
@end

@implementation LCATScanStats
@end

@implementation LCATUnusedContainer
@end

static NSString *LCATCachedLCVersion = nil;
static NSCache<NSString *, UIImage *> *LCATNativeIconCache = nil;
static dispatch_queue_t LCATIconWorkQueue = nil;
static NSLock *LCATAppInfoLock = nil;
static NSHashTable<id> *LCATLiveAppInfos = nil;
static NSInteger LCATNativeStaleUninstalls = 0;
static NSInteger LCATNativeStaleVisibilityChanges = 0;

typedef void * (*LCATRawInitIMP)(void *, SEL, __unsafe_unretained NSString *);
static LCATRawInitIMP LCATOrigAppInfoInitIMP = NULL;

// Error codes of +attachUnusedContainers:toEntry:addedCount:error: (NSError domain "LCATHostBridge").
typedef NS_ENUM(NSInteger, LCATUnusedContainerError) {
    LCATUnusedContainerErrorInvalidRequest = 2101,
    LCATUnusedContainerErrorSharedApp = 2102,
    LCATUnusedContainerErrorFolderGone = 2103,
    LCATUnusedContainerErrorAlreadyBound = 2104,
    LCATUnusedContainerErrorTooMany = 2105,
    LCATUnusedContainerErrorNoKeychainGroup = 2106,
    LCATUnusedContainerErrorWriteInfoPlist = 2107,
    LCATUnusedContainerErrorWriteMeta = 2108,
};

// SharedModel.keychainAccessGroupCount: both the per-app container limit and the number of assignable keychain groups.
static const NSUInteger LCATKeychainAccessGroupCount = 128;

static const void *kLCATBundleFolderInodeKey = &kLCATBundleFolderInodeKey;

// Identity of the bundle folder that is at this path right now; 0 when there is no readable directory there.
static unsigned long long LCATBundleFolderInode(NSString *bundlePath) {
    if (![bundlePath isKindOfClass:NSString.class] || bundlePath.length == 0) return 0;
    struct stat st;
    if (stat(bundlePath.fileSystemRepresentation, &st) != 0 || !S_ISDIR(st.st_mode)) return 0;
    return (unsigned long long)st.st_ino;
}

// Raw void* trampoline preserves exact ARC +1 consumed/retained semantics of -initWithBundlePath:
static void *LCATTrackedAppInfoInit(void *selfPtr, SEL _cmd, __unsafe_unretained NSString *bundlePath) {
    void *result = LCATOrigAppInfoInitIMP ? LCATOrigAppInfoInitIMP(selfPtr, _cmd, bundlePath) : selfPtr;
    if (result && LCATAppInfoLock && LCATLiveAppInfos) {
        __unsafe_unretained id obj = (__bridge id)result;
        unsigned long long inode = LCATBundleFolderInode(bundlePath);
        [LCATAppInfoLock lock];
        [LCATLiveAppInfos addObject:obj];
        [LCATAppInfoLock unlock];
        if (inode > 0) {
            // Which physical bundle folder this object was made for. An app that is uninstalled and installed
            // again lands at the same path as a *different* folder, so an object that outlives its install is
            // told apart by this in +liveAppInfosMatchingEntry:. A folder that is only moved or renamed keeps it.
            objc_setAssociatedObject(obj, kLCATBundleFolderInodeKey, @(inode), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    return result;
}

static NSString *LCATCanonicalPath(NSString *path) {
    if (path.length == 0) return @"";
    NSURL *u = [NSURL fileURLWithPath:path];
    return u.URLByResolvingSymlinksInPath.path ?: path.stringByStandardizingPath;
}

static id LCATSendId(id target, NSString *selectorName) {
    if (!target) return nil;
    SEL sel = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}

static BOOL LCATSendBool(id target, NSString *selectorName, BOOL fallback) {
    if (!target) return fallback;
    SEL sel = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:sel]) return fallback;
    return ((BOOL (*)(id, SEL))objc_msgSend)(target, sel);
}

static NSDictionary *LCATReadPlist(NSURL *url) {
    if (!url) return nil;
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfURL:url];
    return [dict isKindOfClass:NSDictionary.class] ? dict : nil;
}

static NSString *LCATSafeString(id val) {
    return [val isKindOfClass:NSString.class] ? (NSString *)val : nil;
}

@implementation LCATHostBridge

+ (void)initialize {
    if (self == [LCATHostBridge class]) {
        LCATNativeIconCache = [NSCache new];
        LCATNativeIconCache.countLimit = 120;
        LCATNativeIconCache.totalCostLimit = 24 * 1024 * 1024;
        LCATIconWorkQueue = dispatch_queue_create("com.lcanimetheme.icons", DISPATCH_QUEUE_SERIAL);
    }
}

+ (BOOL)isLiveContainerHostUI {
    Class defaultsClass = NSUserDefaults.class;
    SEL liveProcSel = NSSelectorFromString(@"isLiveProcess");
    SEL guestIdSel = NSSelectorFromString(@"lcGuestAppId");
    if (![defaultsClass respondsToSelector:liveProcSel] || ![defaultsClass respondsToSelector:guestIdSel]) {
        return NO;
    }
    // Never run in LiveProcess multitask extension
    if (LCATSendBool(defaultsClass, @"isLiveProcess", YES)) return NO;
    // Never run in any Guest application
    if (LCATSendId(defaultsClass, @"lcGuestAppId") != nil) return NO;
    if (LCATSendId(defaultsClass, @"guestAppInfo") != nil) return NO;
    // Never run inside built-in SideStore runtime
    if (LCATSendBool(defaultsClass, @"isSideStore", NO)) return NO;

    NSBundle *hostBundle = LCATSendId(defaultsClass, @"lcMainBundle");
    if (![hostBundle isKindOfClass:NSBundle.class]) return NO;
    if (![hostBundle.bundlePath isEqualToString:NSBundle.mainBundle.bundlePath]) return NO;

    // LiveContainerSwiftUI must be loaded (LCUtils exists)
    if (NSClassFromString(@"LCUtils") == Nil) return NO;

    NSString *ver = LCATSafeString(hostBundle.infoDictionary[@"CFBundleShortVersionString"]);
    LCATCachedLCVersion = ver ?: @"unknown";
    if (ver.length > 0 && LCATCompareVersions(ver, @"3.6.0") == NSOrderedAscending) {
        return NO;
    }
    return YES;
}

+ (void)installLiveAppInfoTrackerIfAvailable {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        LCATAppInfoLock = [NSLock new];
        LCATLiveAppInfos = [NSHashTable weakObjectsHashTable];
        Class cls = NSClassFromString(@"LCAppInfo");
        if (!cls) return;
        SEL initSel = NSSelectorFromString(@"initWithBundlePath:");
        Method m = class_getInstanceMethod(cls, initSel);
        if (!m) return;
        IMP cur = method_getImplementation(m);
        if (!cur || cur == (IMP)LCATTrackedAppInfoInit) return;
        LCATOrigAppInfoInitIMP = (LCATRawInitIMP)cur;
        method_setImplementation(m, (IMP)LCATTrackedAppInfoInit);
        LCATLog(@"Installed lightweight LCAppInfo weak instance tracker for instant JIT/Tweak sync");
    });
}

+ (NSArray<id> *)liveAppInfosMatchingEntry:(LCATAppEntry *)entry {
    if (!entry.bundleURL.path.length || !LCATAppInfoLock || !LCATLiveAppInfos) return @[];
    NSString *targetRaw = entry.bundleURL.path.stringByStandardizingPath;
    NSString *targetCanon = LCATCanonicalPath(entry.bundleURL.path);
    NSMutableArray<id> *matches = [NSMutableArray array];
    [LCATAppInfoLock lock];
    NSArray<id> *snapshot = LCATLiveAppInfos.allObjects;
    [LCATAppInfoLock unlock];
    unsigned long long folderInode = 0;   // the folder at this path now; looked up on first use
    NSUInteger leftovers = 0;
    for (id obj in snapshot) {
        NSString *bp = LCATSafeString(LCATSendId(obj, @"bundlePath"));
        if (bp.length == 0) continue;
        if ([bp.stringByStandardizingPath isEqualToString:targetRaw] ||
            [LCATCanonicalPath(bp) isEqualToString:targetCanon]) {
            NSNumber *createdForInode = objc_getAssociatedObject(obj, kLCATBundleFolderInodeKey);
            if ([createdForInode isKindOfClass:NSNumber.class]) {
                if (folderInode == 0) folderInode = LCATBundleFolderInode(targetCanon);
                // The app was uninstalled and installed again at the same path, but something (a view, a cache) still
                // holds the LCAppInfo of its previous install. That object describes a bundle folder that no longer
                // exists: read, it reports the previous install's data containers; written, one of its setters saves
                // its old settings into the new app's LCAppInfo.plist. It is left alone.
                if (folderInode > 0 && createdForInode.unsignedLongLongValue != folderInode) {
                    leftovers++;
                    continue;
                }
            }
            [matches addObject:obj];
        }
    }
    if (leftovers > 0) {
        LCATLog(@"Skipped %lu LCAppInfo object(s) of a previous install of %@ (same bundle path, another folder)",
                (unsigned long)leftovers, entry.folderName);
    }
    return matches;
}

+ (NSString *)detectedLiveContainerVersion {
    return LCATCachedLCVersion ?: @"unknown";
}

+ (NSString *)currentJITEnablerDisplayName {
    NSUserDefaults *group = [self appGroupDefaults];
    id rawObj = [group objectForKey:@"LCJITEnablerType"];
    if (!rawObj) {
        NSString *stikFw = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/StikJIT.framework"];
        if ([NSFileManager.defaultManager fileExistsAtPath:stikFw]) {
            return @"内置 StikJIT";
        }
        return @"StikDebug / 默认";
    }
    NSInteger raw = [group integerForKey:@"LCJITEnablerType"];
    switch (raw) {
        case 0: return @"SideJITServer / JITStreamer 2.0";
        case 1: return @"StikDebug (外置)";
        case 2: return @"JITStreamer-EB";
        case 3: return @"StikDebug (LiveContainer 内)";
        case 4: return @"SideStore";
        case 5: return @"StosDebug";
        case 6: return @"StosDebug (LiveContainer 内)";
        case 7: return @"内置 StikJIT (免跳转)";
        default: return [NSString stringWithFormat:@"JIT 引擎 #%ld", (long)raw];
    }
}

+ (NSString *)displayLabelForJITScript:(nullable NSString *)scriptJs {
    if (scriptJs.length == 0) return @"默认 (universal.js)";
    if ([scriptJs isEqualToString:@"/Frameworks/StikJIT.framework/universal.js"]) return @"universal.js";
    if ([scriptJs isEqualToString:@"/Frameworks/StikJIT.framework/legacy.js"]) return @"legacy.js";
    return @"自定义脚本 (.js)";
}

+ (nullable NSString *)appUrlScheme {
    NSString *scheme = LCATSafeString(LCATSendId(NSClassFromString(@"LCUtils"), @"appUrlScheme"));
    if (scheme.length > 0) return scheme;
    scheme = LCATSafeString(LCATSendId(NSUserDefaults.class, @"lcAppUrlScheme"));
    if (scheme.length > 0) return scheme;
    NSArray *urlTypes = NSBundle.mainBundle.infoDictionary[@"CFBundleURLTypes"];
    if ([urlTypes isKindOfClass:NSArray.class] && urlTypes.count > 0) {
        NSDictionary *first = urlTypes.firstObject;
        NSArray *schemes = [first isKindOfClass:NSDictionary.class] ? first[@"CFBundleURLSchemes"] : nil;
        if ([schemes isKindOfClass:NSArray.class] && schemes.count > 0) {
            return LCATSafeString(schemes.firstObject);
        }
    }
    return nil;
}

+ (BOOL)isSecondaryLiveContainer {
    NSString *scheme = [self appUrlScheme];
    if (scheme.length == 0) return NO;
    return ![scheme.lowercaseString isEqualToString:@"livecontainer"];
}

+ (BOOL)isBuiltInSideStoreAvailable {
    if (LCATSendBool(NSUserDefaults.class, @"sideStoreExist", NO)) return YES;
    NSString *fwPath = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"];
    return [NSFileManager.defaultManager fileExistsAtPath:fwPath];
}

+ (nullable NSUserDefaults *)appGroupDefaults {
    id direct = LCATSendId(NSClassFromString(@"LCUtils"), @"appGroupUserDefault");
    if ([direct isKindOfClass:NSUserDefaults.class]) return (NSUserDefaults *)direct;
    NSString *groupID = LCATSafeString(LCATSendId(NSClassFromString(@"LCSharedUtils"), @"appGroupID"));
    if (groupID.length == 0) return NSUserDefaults.standardUserDefaults;
    return [[NSUserDefaults alloc] initWithSuiteName:groupID] ?: NSUserDefaults.standardUserDefaults;
}

+ (NSString *)localizedMyAppsTitle {
    NSBundle *bundle = LCATSendId(NSUserDefaults.class, @"lcMainBundle") ?: NSBundle.mainBundle;
    NSString *title = [bundle localizedStringForKey:@"lc.appList.myApps" value:@"My Apps" table:nil];
    return title.length > 0 ? title : @"My Apps";
}

+ (NSString *)localizedAppCounterForCount:(NSUInteger)count {
    NSBundle *bundle = LCATSendId(NSUserDefaults.class, @"lcMainBundle") ?: NSBundle.mainBundle;
    NSString *fmt = [bundle localizedStringForKey:@"lc.appList.appCounter %lld" value:@"" table:nil];
    if (fmt.length == 0 || [fmt isEqualToString:@"lc.appList.appCounter %lld"]) {
        fmt = [bundle localizedStringForKey:@"lc.appList.appCounter" value:@"共 %lld 个应用" table:nil];
    }
    if (fmt.length == 0 || ![fmt containsString:@"%"]) {
        return [NSString stringWithFormat:@"共 %lu 个应用", (unsigned long)count];
    }
    return [NSString localizedStringWithFormat:fmt, (long long)count];
}

// Private (Documents/Applications) + shared (app group LiveContainer/Applications) roots: the exact set scanInstalledApps walks.
static NSArray<NSDictionary *> *LCATApplicationRoots(BOOL secondaryLC) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSDictionary *> *roots = [NSMutableArray array];
    NSURL *docs = [fm URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
    if (!secondaryLC && docs) {
        [roots addObject:@{@"url": [docs URLByAppendingPathComponent:@"Applications"], @"shared": @NO}];
    }
    NSURL *groupURL = LCATSendId(NSClassFromString(@"LCSharedUtils"), @"appGroupPath");
    if (![groupURL isKindOfClass:NSURL.class]) {
        NSString *groupStr = LCATSafeString(LCATSendId(NSUserDefaults.class, @"lcAppGroupPath"));
        if (groupStr.length > 0) groupURL = [NSURL fileURLWithPath:groupStr];
    }
    if (!groupURL) {
        groupURL = [fm containerURLForSecurityApplicationGroupIdentifier:@"group.com.SideStore.SideStore"];
    }
    if (groupURL) {
        [roots addObject:@{@"url": [groupURL URLByAppendingPathComponent:@"LiveContainer/Applications"], @"shared": @YES}];
    }
    return roots;
}

+ (NSString *)applicationsFingerprint {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableString *sig = [NSMutableString string];
    for (NSDictionary *rootInfo in LCATApplicationRoots([self isSecondaryLiveContainer])) {
        NSURL *root = rootInfo[@"url"];
        NSDate *mtime = nil;
        [root getResourceValue:&mtime forKey:NSFileModificationDate error:nil];
        NSArray<NSURL *> *items = [fm contentsOfDirectoryAtURL:root
                                                    includingPropertiesForKeys:nil
                                                       options:NSDirectoryEnumerationSkipsHiddenFiles
                                                         error:nil];
        NSMutableArray<NSURL *> *apps = [NSMutableArray array];
        for (NSURL *url in items) {
            if ([url.pathExtension.lowercaseString isEqualToString:@"app"]) [apps addObject:url];
        }
        [apps sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
            return [a.path compare:b.path];
        }];
        [sig appendFormat:@"[%@:%lld:%lu]", [rootInfo[@"shared"] boolValue] ? @"S" : @"P",
         (long long)(mtime.timeIntervalSince1970 * 10), (unsigned long)items.count];
        for (NSURL *app in apps) {
            // LCAppInfo.plist is (re)written only when an install finishes or metadata changes: the "install done" signal.
            NSDate *metaDate = nil;
            [[app URLByAppendingPathComponent:@"LCAppInfo.plist"] getResourceValue:&metaDate forKey:NSFileModificationDate error:nil];
            [sig appendFormat:@"%lld,", metaDate ? (long long)(metaDate.timeIntervalSince1970 * 10) : 0LL];
        }
    }
    return sig;
}

+ (NSArray<LCATAppEntry *> *)scanInstalledAppsIncludingHidden:(BOOL)includeHidden
                                                   savedOrder:(nullable NSArray<NSString *> *)savedOrder
                                                     statsOut:(LCATScanStats **)statsOut {
    NSFileManager *fm = NSFileManager.defaultManager;
    LCATScanStats *stats = [LCATScanStats new];
    BOOL secondaryLC = [self isSecondaryLiveContainer];

    NSArray<NSDictionary *> *roots = LCATApplicationRoots(secondaryLC);

    NSMutableArray<LCATAppEntry *> *entries = [NSMutableArray array];
    NSMutableSet<NSString *> *seenPaths = [NSMutableSet set];
    NSMutableSet<NSString *> *seenFolders = [NSMutableSet set];
    NSMutableSet<NSString *> *ambiguousFolders = [NSMutableSet set];

    for (NSDictionary *rootInfo in roots) {
        NSURL *root = rootInfo[@"url"];
        BOOL isShared = [rootInfo[@"shared"] boolValue];
        NSArray<NSURL *> *items = [fm contentsOfDirectoryAtURL:root
                                    includingPropertiesForKeys:nil
                                                       options:NSDirectoryEnumerationSkipsHiddenFiles
                                                         error:nil];
        for (NSURL *url in items) {
            if (![url.pathExtension.lowercaseString isEqualToString:@"app"]) continue;
            NSString *canonical = url.URLByResolvingSymlinksInPath.path ?: url.path;
            if ([seenPaths containsObject:canonical]) continue;
            [seenPaths addObject:canonical];

            NSString *folder = url.lastPathComponent;
            if ([seenFolders containsObject:folder]) {
                [ambiguousFolders addObject:folder];
            }
            [seenFolders addObject:folder];

            NSURL *infoURL = [url URLByAppendingPathComponent:@"Info.plist"];
            NSURL *metaURL = [url URLByAppendingPathComponent:@"LCAppInfo.plist"];
            NSDictionary *info = LCATReadPlist(infoURL);
            BOOL metaExists = [fm fileExistsAtPath:metaURL.path];
            NSDictionary *meta = metaExists ? LCATReadPlist(metaURL) : nil;
            if (!info || (metaExists && !meta)) {
                stats.damagedCount++;
                continue;
            }
            // Skip 32-bit emulator runtime helper entries
            if ([info[@"LC32BitTranslationLayer"] boolValue]) continue;

            BOOL hidden = [info[@"isHidden"] boolValue] || [meta[@"isHidden"] boolValue];
            if (hidden) {
                stats.hiddenCount++;
                if (!includeHidden) continue;
            }

            LCATAppEntry *entry = [LCATAppEntry new];
            entry.bundleURL = url;
            entry.folderName = folder;
            entry.storageKey = [NSString stringWithFormat:@"%@_%@", isShared ? @"shared" : @"private", LCATSanitizeFolderKey(folder)];
            entry.isShared = isShared;
            entry.isHidden = hidden;
            entry.isLocked = [meta[@"isLocked"] boolValue];
            entry.isJITNeeded = [meta[@"isJITNeeded"] boolValue] || [meta[@"is32bit"] boolValue];
            entry.is32Bit = [meta[@"is32bit"] boolValue];

            NSString *bid = [meta[@"doUseLCBundleId"] boolValue] ? LCATSafeString(meta[@"LCOrignalBundleIdentifier"]) : nil;
            if (bid.length == 0) bid = LCATSafeString(info[@"CFBundleIdentifier"]);
            entry.bundleId = bid ?: folder;

            NSString *disp = LCATSafeString(info[@"CFBundleDisplayName"]);
            if (disp.length == 0) disp = LCATSafeString(info[@"CFBundleName"]);
            if (disp.length == 0) disp = LCATSafeString(info[@"CFBundleExecutable"]);
            if (disp.length == 0) disp = folder.stringByDeletingPathExtension;
            entry.originalName = disp;

            entry.version = LCATSafeString(info[@"CFBundleShortVersionString"]) ?: LCATSafeString(info[@"CFBundleVersion"]);
            entry.dataUUID = LCATSafeString(meta[@"LCDataUUID"]);
            entry.tweakFolder = LCATSafeString(meta[@"LCTweakFolder"]);
            entry.jitLaunchScriptJs = LCATSafeString(meta[@"jitLaunchScriptJs"]);
            entry.remark = LCATSafeString(meta[@"remark"]);
            if ([meta[@"lastLaunched"] isKindOfClass:NSDate.class]) {
                entry.lastLaunched = meta[@"lastLaunched"];
            }
            if ([meta[@"LCContainers"] isKindOfClass:NSArray.class]) {
                entry.containers = meta[@"LCContainers"];
            } else {
                entry.containers = @[];
            }
            [entries addObject:entry];
        }
    }

    // Disambiguate private vs shared collisions cleanly (native livecontainer-launch resolves private-first)
    if (ambiguousFolders.count > 0) {
        NSUInteger before = entries.count;
        [entries filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(LCATAppEntry *e, NSDictionary *b) {
            if ([ambiguousFolders containsObject:e.folderName] && e.isShared) return NO;
            return YES;
        }]];
        stats.ambiguousCount = before - entries.count;
    }

    NSMutableDictionary<NSString *, NSNumber *> *rank = [NSMutableDictionary dictionary];
    for (id key in savedOrder) {
        if ([key isKindOfClass:NSString.class]) {
            rank[(NSString *)key] = @(rank.count);
        }
    }
    [entries sortUsingComparator:^NSComparisonResult(LCATAppEntry *a, LCATAppEntry *b) {
        if (a.isHidden != b.isHidden) return a.isHidden ? NSOrderedDescending : NSOrderedAscending;
        NSNumber *ra = rank[a.folderName] ?: rank[a.storageKey];
        NSNumber *rb = rank[b.folderName] ?: rank[b.storageKey];
        if (ra && rb) return [ra compare:rb];
        if (ra) return NSOrderedAscending;
        if (rb) return NSOrderedDescending;
        return [a.originalName localizedStandardCompare:b.originalName];
    }];

    stats.visibleCount = entries.count;
    if (statsOut) *statsOut = stats;
    return entries;
}

+ (BOOL)isDarkModeIconEnabled {
    NSUserDefaults *group = [self appGroupDefaults];
    if (group && [group objectForKey:@"darkModeIcon"] != nil) {
        return [group boolForKey:@"darkModeIcon"];
    }
    return [NSUserDefaults.standardUserDefaults boolForKey:@"darkModeIcon"];
}

+ (nullable UIImage *)cachedNativeIconForEntry:(LCATAppEntry *)entry darkMode:(BOOL)darkMode {
    if (!entry.bundleURL.path.length) return nil;
    NSString *cacheKey = [NSString stringWithFormat:@"%@:%d", entry.bundleURL.path, darkMode ? 1 : 0];
    return [LCATNativeIconCache objectForKey:cacheKey];
}

+ (nullable UIImage *)fastBundleIconForEntry:(LCATAppEntry *)entry {
    return [self fastBundleIconForEntry:entry darkMode:[self isDarkModeIconEnabled]];
}

+ (nullable UIImage *)fastBundleIconForEntry:(LCATAppEntry *)entry darkMode:(BOOL)darkMode {
    if (!entry.bundleURL) return nil;
    NSArray<NSString *> *candidates = darkMode
        ? @[
            @"LCAppIconDark.png", @"LCAppIconLight.png",
            @"AppIcon60x60@3x.png", @"AppIcon60x60@2x.png",
            @"AppIcon76x76@2x~ipad.png", @"Icon-60@3x.png", @"Icon-60@2x.png"
          ]
        : @[
            @"LCAppIconLight.png",
            @"AppIcon60x60@3x.png", @"AppIcon60x60@2x.png",
            @"AppIcon76x76@2x~ipad.png", @"Icon-60@3x.png", @"Icon-60@2x.png",
            @"LCAppIconDark.png"
          ];
    for (NSString *name in candidates) {
        NSString *p = [entry.bundleURL URLByAppendingPathComponent:name].path;
        UIImage *img = [UIImage imageWithContentsOfFile:p];
        if (img) return img;
    }
    // Check CFBundleIcons primary icon files
    NSDictionary *info = LCATReadPlist([entry.bundleURL URLByAppendingPathComponent:@"Info.plist"]);
    NSArray *files = info[@"CFBundleIcons"][@"CFBundlePrimaryIcon"][@"CFBundleIconFiles"];
    if ([files isKindOfClass:NSArray.class]) {
        for (NSString *base in files.reverseObjectEnumerator) {
            if (![base isKindOfClass:NSString.class]) continue;
            for (NSString *suffix in @[@"@3x.png", @"@2x.png", @".png", @""]) {
                NSString *p = [entry.bundleURL URLByAppendingPathComponent:[base stringByAppendingString:suffix]].path;
                UIImage *img = [UIImage imageWithContentsOfFile:p];
                if (img) return img;
            }
        }
    }
    return nil;
}

+ (void)loadNativeIconForEntry:(LCATAppEntry *)entry
                      darkMode:(BOOL)darkMode
                    completion:(void (^)(UIImage * _Nullable image))completion {
    if (!entry || !completion) return;
    NSString *cacheKey = [NSString stringWithFormat:@"%@:%d", entry.bundleURL.path, darkMode ? 1 : 0];
    UIImage *cached = [LCATNativeIconCache objectForKey:cacheKey];
    if (cached) {
        completion(cached);
        return;
    }
    dispatch_async(LCATIconWorkQueue, ^{
        UIImage *img = nil;
        NSString *diskName = darkMode ? @"LCAppIconDark.png" : @"LCAppIconLight.png";
        NSString *diskPath = [entry.bundleURL URLByAppendingPathComponent:diskName].path;
        if ([NSFileManager.defaultManager fileExistsAtPath:diskPath]) {
            img = [UIImage imageWithContentsOfFile:diskPath];
        }
        if (!img) {
            SEL sel = NSSelectorFromString(@"generateIconForBundleURL:style:hasBorder:");
            if ([UIImage.class respondsToSelector:sel]) {
                @try {
                    NSInteger style = darkMode ? 1 : 0;
                    img = ((id (*)(id, SEL, id, NSInteger, BOOL))objc_msgSend)(UIImage.class, sel, entry.bundleURL, style, NO);
                } @catch (__unused NSException *ex) {
                    img = nil;
                }
            }
        }
        if (!img) img = [self fastBundleIconForEntry:entry darkMode:darkMode];
        if (img) {
            NSUInteger cost = (NSUInteger)(img.size.width * img.size.height * img.scale * img.scale * 4.0);
            [LCATNativeIconCache setObject:img forKey:cacheKey cost:cost];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(img);
        });
    });
}

+ (void)purgeIconCache {
    [LCATNativeIconCache removeAllObjects];
}

+ (void)launchEntry:(LCATAppEntry *)entry
      containerUUID:(nullable NSString *)containerUUID
           forceJIT:(nullable NSNumber *)forceJIT
         completion:(nullable void (^)(BOOL accepted, NSString * _Nullable errorMessage))completion {
    if (!entry || entry.folderName.length == 0) {
        if (completion) completion(NO, @"无效的应用条目");
        return;
    }
    NSString *scheme = [self appUrlScheme];
    if (scheme.length == 0) {
        if (completion) completion(NO, @"LiveContainer 未暴露 URL Scheme，请切换至原版列表启动。");
        return;
    }

    // Notify all visual/audio engines to release memory & stop audio BEFORE launch!
    [NSNotificationCenter.defaultCenter postNotificationName:LCATPrepareForGameLaunchNotification object:entry];

    NSURLComponents *comp = [NSURLComponents new];
    comp.scheme = scheme;
    comp.host = @"livecontainer-launch";
    NSMutableArray<NSURLQueryItem *> *items = [NSMutableArray arrayWithObject:[NSURLQueryItem queryItemWithName:@"bundle-name" value:entry.folderName]];
    if (containerUUID.length > 0) {
        [items addObject:[NSURLQueryItem queryItemWithName:@"container-folder-name" value:containerUUID]];
    }
    NSNumber *effectiveForceJIT = forceJIT;
    if (effectiveForceJIT == nil && !entry.is32Bit) {
        // Belt-and-suspenders: if live LCAppInfo wasn't captured for this entry, pass &jit=true/false
        // so LiveContainer's launchAppWithBundleId still obeys the user's toggled JIT preference.
        if ([self liveAppInfosMatchingEntry:entry].count == 0) {
            effectiveForceJIT = @(entry.isJITNeeded);
        }
    }
    if (effectiveForceJIT != nil) {
        [items addObject:[NSURLQueryItem queryItemWithName:@"jit" value:effectiveForceJIT.boolValue ? @"true" : @"false"]];
    }
    comp.queryItems = items;
    NSURL *launchURL = comp.URL;
    if (!launchURL) {
        if (completion) completion(NO, @"无法构造启动链接");
        return;
    }

    LCATLog(@"Launching via native URL scheme (jit=%@, customContainer=%@)", forceJIT ?: @"default", containerUUID.length ? @"yes" : @"no");
    [UIApplication.sharedApplication openURL:launchURL options:@{} completionHandler:^(BOOL success) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(success, success ? nil : @"系统拒绝了启动请求，请切回原版列表尝试。");
            }
        });
    }];
}

+ (void)launchBuiltInSideStoreWithCompletion:(nullable void (^)(BOOL accepted, NSString * _Nullable errorMessage))completion {
    if (![self isBuiltInSideStoreAvailable]) {
        if (completion) completion(NO, @"当前 LiveContainer 未内置 SideStore");
        return;
    }
    [NSNotificationCenter.defaultCenter postNotificationName:LCATPrepareForGameLaunchNotification object:nil];
    NSString *scheme = [self appUrlScheme];
    if (scheme.length == 0) {
        if (completion) completion(NO, @"未找到 LiveContainer URL Scheme");
        return;
    }
    NSURLComponents *comp = [NSURLComponents new];
    comp.scheme = scheme;
    comp.host = @"livecontainer-launch";
    comp.queryItems = @[[NSURLQueryItem queryItemWithName:@"bundle-name" value:@"builtinSideStore"]];
    [UIApplication.sharedApplication openURL:comp.URL options:@{} completionHandler:^(BOOL success) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(success, success ? nil : @"无法启动内置 SideStore");
        });
    }];
}

+ (BOOL)setEntry:(LCATAppEntry *)entry hidden:(BOOL)hidden error:(NSError **)error {
    if (!entry.bundleURL) return NO;
    BOOL syncedLive = NO;
    SEL sel = NSSelectorFromString(@"setIsHidden:");
    for (id infoObj in [self liveAppInfosMatchingEntry:entry]) {
        if ([infoObj respondsToSelector:sel]) {
            @try {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(infoObj, sel, hidden);
                syncedLive = YES;
            } @catch (__unused NSException *ex) {}
        }
    }
    NSURL *metaURL = [entry.bundleURL URLByAppendingPathComponent:@"LCAppInfo.plist"];
    NSMutableDictionary *meta = [[NSDictionary dictionaryWithContentsOfURL:metaURL] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (!syncedLive || [meta[@"isHidden"] boolValue] != hidden) {
        meta[@"isHidden"] = @(hidden);
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:meta format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
        if (!data) return NO;
        if (![data writeToURL:metaURL options:NSDataWritingAtomic error:error]) return NO;
    }
    entry.isHidden = hidden;
    // Native changeAppVisibility moves the app between SharedModel.apps / hiddenApps; we only flipped the flag.
    [self noteNativeListStaleForVisibilityChange];
    LCATNotifyNativeAppListChanged();
    return YES;
}

+ (BOOL)setEntry:(LCATAppEntry *)entry tweakFolder:(nullable NSString *)tweakFolder error:(NSError **)error {
    if (!entry.bundleURL) return NO;
    NSString *normalized = tweakFolder.length > 0 ? tweakFolder : nil;
    BOOL syncedLive = NO;
    SEL sel = NSSelectorFromString(@"setTweakFolder:");
    for (id infoObj in [self liveAppInfosMatchingEntry:entry]) {
        if ([infoObj respondsToSelector:sel]) {
            @try {
                ((void (*)(id, SEL, id))objc_msgSend)(infoObj, sel, normalized);
                syncedLive = YES;
            } @catch (__unused NSException *ex) {}
        }
    }
    NSURL *metaURL = [entry.bundleURL URLByAppendingPathComponent:@"LCAppInfo.plist"];
    NSMutableDictionary *meta = [[NSDictionary dictionaryWithContentsOfURL:metaURL] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSString *diskVal = LCATSafeString(meta[@"LCTweakFolder"]);
    BOOL matchesDisk = (normalized == nil && diskVal.length == 0) || (normalized != nil && [diskVal isEqualToString:normalized]);
    if (!syncedLive || !matchesDisk) {
        if (normalized.length > 0) {
            meta[@"LCTweakFolder"] = normalized;
        } else {
            [meta removeObjectForKey:@"LCTweakFolder"];
        }
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:meta format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
        if (!data) return NO;
        if (![data writeToURL:metaURL options:NSDataWritingAtomic error:error]) return NO;
    }
    entry.tweakFolder = normalized;
    LCATLog(@"Updated tweakFolder=%@ for %@ (liveSync=%d)", normalized ?: @"None", entry.folderName, syncedLive);
    LCATNotifyNativeAppListChanged();
    return YES;
}

+ (BOOL)setEntry:(LCATAppEntry *)entry jitNeeded:(BOOL)jitNeeded error:(NSError **)error {
    if (!entry.bundleURL) return NO;
    if (entry.is32Bit && !jitNeeded) {
        if (error) {
            *error = [NSError errorWithDomain:@"LCATHostBridge"
                                         code:1001
                                     userInfo:@{NSLocalizedDescriptionKey: @"32 位应用必须启用 JIT，无法关闭。"}];
        }
        return NO;
    }
    BOOL syncedLive = NO;
    SEL sel = NSSelectorFromString(@"setIsJITNeeded:");
    for (id infoObj in [self liveAppInfosMatchingEntry:entry]) {
        if ([infoObj respondsToSelector:sel]) {
            @try {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(infoObj, sel, jitNeeded);
                syncedLive = YES;
            } @catch (__unused NSException *ex) {}
        }
    }
    NSURL *metaURL = [entry.bundleURL URLByAppendingPathComponent:@"LCAppInfo.plist"];
    NSMutableDictionary *meta = [[NSDictionary dictionaryWithContentsOfURL:metaURL] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (!syncedLive || [meta[@"isJITNeeded"] boolValue] != jitNeeded) {
        meta[@"isJITNeeded"] = @(jitNeeded);
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:meta format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
        if (!data) return NO;
        if (![data writeToURL:metaURL options:NSDataWritingAtomic error:error]) return NO;
    }
    entry.isJITNeeded = jitNeeded || entry.is32Bit;
    LCATLog(@"Updated JIT=%d for %@ (liveSync=%d)", jitNeeded, entry.folderName, syncedLive);
    LCATNotifyNativeAppListChanged();
    return YES;
}

+ (BOOL)setEntry:(LCATAppEntry *)entry jitLaunchScriptJs:(nullable NSString *)scriptJs error:(NSError **)error {
    if (!entry.bundleURL) return NO;
    NSString *normalized = scriptJs.length > 0 ? scriptJs : nil;
    BOOL syncedLive = NO;
    SEL sel = NSSelectorFromString(@"setJitLaunchScriptJs:");
    for (id infoObj in [self liveAppInfosMatchingEntry:entry]) {
        if ([infoObj respondsToSelector:sel]) {
            @try {
                ((void (*)(id, SEL, id))objc_msgSend)(infoObj, sel, normalized);
                syncedLive = YES;
            } @catch (__unused NSException *ex) {}
        }
    }
    NSURL *metaURL = [entry.bundleURL URLByAppendingPathComponent:@"LCAppInfo.plist"];
    NSMutableDictionary *meta = [[NSDictionary dictionaryWithContentsOfURL:metaURL] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSString *diskVal = LCATSafeString(meta[@"jitLaunchScriptJs"]);
    BOOL matchesDisk = (normalized == nil && diskVal.length == 0) || (normalized != nil && [diskVal isEqualToString:normalized]);
    if (!syncedLive || !matchesDisk) {
        if (normalized.length > 0) {
            meta[@"jitLaunchScriptJs"] = normalized;
        } else {
            [meta removeObjectForKey:@"jitLaunchScriptJs"];
        }
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:meta format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
        if (!data) return NO;
        if (![data writeToURL:metaURL options:NSDataWritingAtomic error:error]) return NO;
    }
    entry.jitLaunchScriptJs = normalized;
    LCATLog(@"Updated jitLaunchScriptJs=%@ for %@ (liveSync=%d)", [self displayLabelForJITScript:normalized], entry.folderName, syncedLive);
    LCATNotifyNativeAppListChanged();
    return YES;
}

+ (NSArray<NSString *> *)availableTweakFolders {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableOrderedSet<NSString *> *folders = [NSMutableOrderedSet orderedSet];
    NSMutableArray<NSURL *> *tweakRoots = [NSMutableArray array];
    NSURL *docs = [fm URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
    if (docs) [tweakRoots addObject:[docs URLByAppendingPathComponent:@"Tweaks"]];
    NSURL *groupURL = LCATSendId(NSClassFromString(@"LCSharedUtils"), @"appGroupPath");
    if (![groupURL isKindOfClass:NSURL.class]) {
        NSString *groupStr = LCATSafeString(LCATSendId(NSUserDefaults.class, @"lcAppGroupPath"));
        if (groupStr.length > 0) groupURL = [NSURL fileURLWithPath:groupStr];
    }
    if (groupURL) [tweakRoots addObject:[groupURL URLByAppendingPathComponent:@"LiveContainer/Tweaks"]];

    for (NSURL *root in tweakRoots) {
        NSArray<NSURL *> *items = [fm contentsOfDirectoryAtURL:root
                                    includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                       options:NSDirectoryEnumerationSkipsHiddenFiles
                                                         error:nil];
        for (NSURL *u in items) {
            NSNumber *isDir = nil;
            [u getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
            if (isDir.boolValue && u.lastPathComponent.length > 0) {
                [folders addObject:u.lastPathComponent];
            }
        }
    }
    return [folders.array sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
}

+ (void)bindExternalFolderURL:(NSURL *)folderURL toEntry:(LCATAppEntry *)entry completion:(void (^)(BOOL ok, NSString * _Nullable message))completion {
    // Mirrors LCAppSettingsView.importDataStorage (native "Select External Data Folder"): same bookmark flag,
    // same LCContainerInfo.plist schema, same LCContainers meta write, same default-container rule. The tweak
    // runs inside LC's process, so the security-scoped bookmark is created with LC's own sandbox grants.
    if (!entry || !folderURL || entry.folderName.length == 0) {
        if (completion) completion(NO, @"无效的应用条目或文件夹");
        return;
    }
    BOOL scoped = [folderURL startAccessingSecurityScopedResource];
    @try {
        NSError *err = nil;
        NSArray *listing = [NSFileManager.defaultManager contentsOfDirectoryAtURL:folderURL includingPropertiesForKeys:nil options:0 error:&err];
        if (!listing) { if (completion) completion(NO, @"无法读取所选文件夹"); return; }   // any error means unreadable; NSCocoaErrorErrorCode is not a Foundation name

        NSString *folderName = folderURL.lastPathComponent;
        if (!LCATIsSafeRelativePath(folderName) || [folderName hasSuffix:@".app"]) {
            if (completion) completion(NO, @"文件夹名不适合作为容器（换一个纯名字的文件夹）");
            return;
        }

        // Base everything on what LCAppInfo.plist holds now, not on this entry's scan-time snapshot: containers made in
        // LC's own settings since the last scan have to survive the write (the file is what both sides read).
        NSURL *metaURL = [entry.bundleURL URLByAppendingPathComponent:@"LCAppInfo.plist"];
        NSMutableDictionary *meta = [[NSDictionary dictionaryWithContentsOfURL:metaURL] mutableCopy] ?: [NSMutableDictionary dictionary];
        NSArray<NSDictionary *> *diskContainers = [meta[@"LCContainers"] isKindOfClass:NSArray.class] ? meta[@"LCContainers"] : nil;
        NSArray<NSDictionary *> *currentContainers = diskContainers ?: entry.containers;
        for (NSDictionary *c in currentContainers) {
            if ([LCATSafeString(c[@"folderName"]) isEqualToString:folderName]) {
                if (completion) completion(NO, @"该文件夹已绑定过此应用");
                return;
            }
        }

        NSData *bookmark = [folderURL bookmarkDataWithOptions:(1 << 11) includingResourceValuesForKeys:nil relativeToURL:nil error:&err];
        if (!bookmark) {
            if (completion) completion(NO, @"无法生成持久书签（该位置可能不被允许）");
            return;
        }

        NSString *name = folderName;
        NSURL *plistURL = [folderURL URLByAppendingPathComponent:@"LCContainerInfo.plist"];
        NSDictionary *existing = [NSDictionary dictionaryWithContentsOfURL:plistURL];
        if (existing.count == 0) {
            // Fresh folder: assign a keychain group unused by this app's other containers (LC reads the same plists)
            NSMutableSet<NSNumber *> *used = [NSMutableSet set];
            NSURL *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
            NSURL *dataRoot = [docs URLByAppendingPathComponent:@"Data/Application"];
            for (NSDictionary *c in currentContainers) {
                NSString *f = LCATSafeString(c[@"folderName"]);
                if (!f.length || !LCATIsSafeRelativePath(f)) continue;
                NSDictionary *ci = [NSDictionary dictionaryWithContentsOfURL:[dataRoot URLByAppendingPathComponent:[NSString stringWithFormat:@"%@/LCContainerInfo.plist", f]]];
                NSNumber *gid = [ci objectForKey:@"keychainGroupId"];
                if ([gid isKindOfClass:NSNumber.class]) [used addObject:gid];
            }
            NSInteger gid = (NSInteger)arc4random_uniform(128);   // SharedModel.keychainAccessGroupCount == 128
            for (int guard = 0; guard < 128 && [used containsObject:@(gid)]; guard++) gid = (NSInteger)arc4random_uniform(128);
            NSDictionary *info = @{@"appIdentifier": entry.bundleId ?: @"",
                                   @"name": name,
                                   @"keychainGroupId": @(gid),
                                   @"isolateAppGroup": @NO,
                                   @"spoofIdentifierForVendor": @NO};
            NSData *pdata = [NSPropertyListSerialization dataWithPropertyList:info format:NSPropertyListBinaryFormat_v1_0 options:0 error:&err];
            if (!pdata || ![pdata writeToURL:plistURL options:NSDataWritingAtomic error:&err]) {
                if (completion) completion(NO, @"无法向所选文件夹写入 LCContainerInfo.plist");
                return;
            }
        } else {
            NSString *n = existing[@"name"];
            if ([n isKindOfClass:NSString.class] && n.length) name = n;
        }

        NSMutableArray<NSDictionary *> *containers = [currentContainers mutableCopy] ?: [NSMutableArray array];
        [containers addObject:@{@"folderName": folderName, @"name": name, @"bookmarkData": bookmark}];

        BOOL syncedLive = NO;
        SEL sel = NSSelectorFromString(@"setContainerInfo:");
        for (id infoObj in [self liveAppInfosMatchingEntry:entry]) {
            if ([infoObj respondsToSelector:sel]) {
                @try {
                    ((void (*)(id, SEL, id))objc_msgSend)(infoObj, sel, containers);
                    syncedLive = YES;
                } @catch (__unused NSException *ex) {}
            }
        }

        // The live sync above may have saved the live objects: take the file as it is now, so nothing in it is lost.
        NSMutableDictionary *latest = [[NSDictionary dictionaryWithContentsOfURL:metaURL] mutableCopy];
        if (latest.count > 0) meta = latest;
        meta[@"LCContainers"] = containers;
        BOOL setDefault = (LCATSafeString(meta[@"LCDataUUID"]).length == 0);
        if (setDefault) {
            meta[@"LCDataUUID"] = folderName;   // LC: only becomes default when the app has no data folder yet
        }
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:meta format:NSPropertyListBinaryFormat_v1_0 options:0 error:&err];
        if (!data || ![data writeToURL:metaURL options:NSDataWritingAtomic error:&err]) {
            if (completion) completion(NO, @"写入 LCAppInfo.plist 失败");
            return;
        }
        entry.containers = containers;
        if (setDefault) {
            // Keep the live LCAppInfo objects (when this module tracks them) on the same default container as the file.
            entry.dataUUID = folderName;
            SEL dataSel = NSSelectorFromString(@"setDataUUID:");
            for (id infoObj in [self liveAppInfosMatchingEntry:entry]) {
                if ([infoObj respondsToSelector:dataSel]) {
                    @try {
                        ((void (*)(id, SEL, id))objc_msgSend)(infoObj, dataSel, folderName);
                    } @catch (__unused NSException *ex) {}
                }
            }
        }
        LCATLog(@"Bound external container %@ for %@ (liveSync=%d, default=%d)", folderName, entry.folderName, syncedLive, setDefault);
        LCATNotifyNativeAppListChanged();
        if (completion) completion(YES, [NSString stringWithFormat:@"已绑定外部容器「%@」", name]);
    } @finally {
        if (scoped) [folderURL stopAccessingSecurityScopedResource];
    }
}

// ---- Unused data containers (native "选择未使用的容器") ----

static NSError *LCATContainerError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"LCATHostBridge" code:code userInfo:@{NSLocalizedDescriptionKey: message}];
}

// LCPath.dataPath: LiveContainer's private data root (Documents/Data/Application). Never the app group root.
static NSURL *LCATPrivateDataRootURL(void) {
    NSURL *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
    return [docs URLByAppendingPathComponent:@"Data/Application"];
}

static NSURL *LCATContainerInfoURL(NSURL *dataRoot, NSString *folderName) {
    return [dataRoot URLByAppendingPathComponent:[NSString stringWithFormat:@"%@/LCContainerInfo.plist", folderName]];
}

// LCContainer.init(name: folderName) + loadName(): a folder without a readable LCContainerInfo.plist keeps the folder
// name; a plist that has no "name" shows "ERROR".
static NSString *LCATContainerDisplayName(NSDictionary *info, NSString *folderName) {
    if (!info) return folderName;
    return LCATSafeString(info[@"name"]) ?: @"ERROR";
}

// LCContainer.keychainGroupId: -1 when the container folder has no readable LCContainerInfo.plist or no such key.
static NSInteger LCATBoundKeychainGroupId(NSDictionary *info) {
    NSNumber *gid = info[@"keychainGroupId"];
    return [gid isKindOfClass:NSNumber.class] ? gid.integerValue : -1;
}

// Swift "as? Bool ?? false" on a plist value.
static BOOL LCATPlistBool(id value) {
    return [value isKindOfClass:NSNumber.class] ? [(NSNumber *)value boolValue] : NO;
}

// The LCContainerInfo.plist LiveContainer reads for one bound container (LCContainer.infoDictUrl): external containers
// keep theirs at the bookmarked location, which falls back to the private data root while a bookmark cannot be resolved.
static NSDictionary *LCATBoundContainerInfo(NSDictionary *container, NSURL *dataRoot) {
    NSData *bookmark = [container[@"bookmarkData"] isKindOfClass:NSData.class] ? container[@"bookmarkData"] : nil;
    NSURL *folderURL = nil;
    if (bookmark.length > 0) {
        BOOL stale = NO;
        folderURL = [NSURL URLByResolvingBookmarkData:bookmark options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:nil];
    }
    if (!folderURL) {
        NSString *folder = LCATSafeString(container[@"folderName"]);
        if (folder.length > 0 && dataRoot) folderURL = [dataRoot URLByAppendingPathComponent:folder];
    }
    return folderURL ? LCATReadPlist([folderURL URLByAppendingPathComponent:@"LCContainerInfo.plist"]) : nil;
}

static void LCATAppendContainerList(id raw, NSMutableArray<NSDictionary *> *existing) {
    if (![raw isKindOfClass:NSArray.class]) return;
    for (id c in (NSArray *)raw) {
        if (![c isKindOfClass:NSDictionary.class]) continue;
        NSString *folder = LCATSafeString(((NSDictionary *)c)[@"folderName"]);
        if (folder.length == 0) continue;
        BOOL bound = NO;
        for (NSDictionary *e in existing) {
            if ([LCATSafeString(e[@"folderName"]) isEqualToString:folder]) {
                bound = YES;
                break;
            }
        }
        if (!bound) [existing addObject:(NSDictionary *)c];
    }
}

// One app's bound containers: the LCContainers stored on disk plus the RAM lists handed in (union by folderName, disk
// order first); pass @[] for the file alone, which is what "bound to this app" means. When there is no entry at all,
// a default folder is the app's only container, the same legacy upgrade LCAppInfo.containers performs.
static NSMutableArray<NSDictionary *> *LCATExistingContainers(NSDictionary *meta, NSArray<id> *liveInfos) {
    NSMutableArray<NSDictionary *> *existing = [NSMutableArray array];
    LCATAppendContainerList(meta[@"LCContainers"], existing);
    for (id infoObj in liveInfos) {
        LCATAppendContainerList(LCATSendId(infoObj, @"containerInfo"), existing);
    }
    if (existing.count == 0) {
        NSString *legacy = LCATSafeString(meta[@"LCDataUUID"]);
        if (legacy.length == 0) legacy = LCATSafeString(LCATSendId(liveInfos.firstObject, @"dataUUID"));
        if (legacy.length > 0) [existing addObject:@{@"folderName": legacy, @"name": legacy}];
    }
    return existing;
}

// folderName of every container bound by any installed app, hidden ones included (native: SharedModel.apps +
// hiddenApps). Both Applications roots are scanned whatever the launcher currently lists.
static NSSet<NSString *> *LCATBoundContainerFolderNames(void) {
    NSMutableSet<NSString *> *bound = [NSMutableSet set];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSDictionary *rootInfo in LCATApplicationRoots(NO)) {
        NSArray<NSURL *> *items = [fm contentsOfDirectoryAtURL:rootInfo[@"url"]
                                        includingPropertiesForKeys:nil
                                                           options:NSDirectoryEnumerationSkipsHiddenFiles
                                                             error:nil];
        for (NSURL *app in items) {
            if (![app.pathExtension.lowercaseString isEqualToString:@"app"]) continue;
            NSDictionary *meta = LCATReadPlist([app URLByAppendingPathComponent:@"LCAppInfo.plist"]);
            for (NSDictionary *c in LCATExistingContainers(meta, @[])) {
                NSString *folder = LCATSafeString(c[@"folderName"]);
                if (folder.length > 0) [bound addObject:folder];
            }
        }
    }
    return bound;
}

+ (NSArray<LCATUnusedContainer *> *)unusedContainers {
    NSURL *dataRoot = LCATPrivateDataRootURL();
    if (!dataRoot) return @[];
    // Native loadUnusedContainers lists every subfolder of the private data root, hidden entries included, then drops
    // the ones an app is bound to. Folders that cannot be a container name are dropped here as well.
    NSArray<NSURL *> *items = [NSFileManager.defaultManager contentsOfDirectoryAtURL:dataRoot
                                                              includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                                                 options:0
                                                                                   error:nil];
    NSSet<NSString *> *bound = LCATBoundContainerFolderNames();
    NSMutableArray<LCATUnusedContainer *> *result = [NSMutableArray array];
    for (NSURL *folderURL in items) {
        NSString *folder = folderURL.lastPathComponent;
        NSNumber *isDir = nil;
        [folderURL getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
        if (folder.length == 0 || !LCATIsSafeRelativePath(folder) || !isDir.boolValue || [bound containsObject:folder]) continue;
        NSDictionary *info = LCATReadPlist(LCATContainerInfoURL(dataRoot, folder));
        LCATUnusedContainer *container = [LCATUnusedContainer new];
        container.folderName = folder;
        container.name = LCATContainerDisplayName(info, folder);
        container.appIdentifier = LCATSafeString(info[@"appIdentifier"]);
        [result addObject:container];
    }
    [result sortUsingComparator:^NSComparisonResult(LCATUnusedContainer *a, LCATUnusedContainer *b) {
        return [a.folderName compare:b.folderName];
    }];
    return result;
}

+ (BOOL)attachUnusedContainers:(NSArray<NSString *> *)folderNames
                       toEntry:(LCATAppEntry *)entry
                    addedCount:(NSUInteger *)addedCount
                         error:(NSError **)error {
    if (addedCount) *addedCount = 0;
    if (!entry || !entry.bundleURL.path.length || folderNames.count == 0) {
        if (error) *error = LCATContainerError(LCATUnusedContainerErrorInvalidRequest, @"无效的应用条目，或没有选择任何数据文件夹");
        return NO;
    }
    if (entry.isShared) {
        if (error) *error = LCATContainerError(LCATUnusedContainerErrorSharedApp, @"共享应用不能添加未使用的容器");
        return NO;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:entry.bundleURL.path isDirectory:&isDir] || !isDir) {
        if (error) *error = LCATContainerError(LCATUnusedContainerErrorInvalidRequest, @"应用已不存在，请返回后重试");
        return NO;
    }

    NSURL *dataRoot = LCATPrivateDataRootURL();
    NSURL *metaURL = [entry.bundleURL URLByAppendingPathComponent:@"LCAppInfo.plist"];
    NSDictionary *fileMeta = LCATReadPlist(metaURL);
    NSMutableDictionary *meta = [fileMeta mutableCopy] ?: [NSMutableDictionary dictionary];
    NSArray<id> *liveInfos = [self liveAppInfosMatchingEntry:entry];
    // "Bound to this app" is what LCAppInfo.plist stores: the one criterion the picker used to leave a folder out of
    // its list (LCATBoundContainerFolderNames reads the same key of the same files). LiveContainer's objects in RAM
    // follow that file: they are brought in line after the write below and are not asked what the app is bound to.
    // Asked, an object of the app's previous install (same bundle path) vetoed the data folders it still remembered,
    // although no app on disk used them. Only a plist that cannot be read leaves the RAM list as the sole source.
    BOOL fileIsTruth = (fileMeta != nil);
    NSMutableArray<NSDictionary *> *existing = LCATExistingContainers(fileMeta, fileIsTruth ? @[] : liveInfos);

    // Validate the whole selection before anything is written.
    NSMutableSet<NSString *> *taken = [NSMutableSet set];
    for (NSDictionary *c in existing) {
        NSString *boundFolder = LCATSafeString(c[@"folderName"]);
        if (boundFolder.length > 0) [taken addObject:boundFolder];
    }
    NSMutableArray<NSString *> *picked = [NSMutableArray array];
    for (id raw in folderNames) {
        NSString *folder = LCATSafeString(raw);
        if (folder.length == 0 || !LCATIsSafeRelativePath(folder)) {
            if (error) *error = LCATContainerError(LCATUnusedContainerErrorInvalidRequest, @"所选的数据文件夹名称无效");
            return NO;
        }
        if ([picked containsObject:folder]) continue;
        if ([taken containsObject:folder]) {
            LCATLog(@"Unused container refused: %@ is stored for %@ in its LCAppInfo.plist",
                    folder, entry.folderName);
            if (error) *error = LCATContainerError(LCATUnusedContainerErrorAlreadyBound, @"所选的数据文件夹已绑定到此应用");
            return NO;
        }
        BOOL folderIsDir = NO;
        if (![fm fileExistsAtPath:[dataRoot.path stringByAppendingPathComponent:folder] isDirectory:&folderIsDir] || !folderIsDir) {
            if (error) *error = LCATContainerError(LCATUnusedContainerErrorFolderGone, [NSString stringWithFormat:@"数据文件夹「%@」已不存在", folder]);
            return NO;
        }
        [taken addObject:folder];
        [picked addObject:folder];
    }
    if (picked.count == 0) {
        if (error) *error = LCATContainerError(LCATUnusedContainerErrorInvalidRequest, @"无效的应用条目，或没有选择任何数据文件夹");
        return NO;
    }
    // Native: containers.count + uiContainers.count > keychainAccessGroupCount is refused.
    if (picked.count + existing.count > LCATKeychainAccessGroupCount) {
        if (error) *error = LCATContainerError(LCATUnusedContainerErrorTooMany, @"数据容器不能超过 128 个。");
        return NO;
    }
    // The picker listed these folders a moment ago: make sure no app bound one of them in the meantime.
    NSSet<NSString *> *boundByAnyApp = LCATBoundContainerFolderNames();
    for (NSString *folder in picked) {
        if ([boundByAnyApp containsObject:folder]) {
            if (error) *error = LCATContainerError(LCATUnusedContainerErrorAlreadyBound, [NSString stringWithFormat:@"数据文件夹「%@」已被其他应用绑定", folder]);
            return NO;
        }
    }

    // Keychain access groups this app already uses: one LCContainerInfo.plist per bound container.
    NSMutableSet<NSNumber *> *usedGroups = [NSMutableSet set];
    for (NSDictionary *c in existing) {
        NSInteger gid = LCATBoundKeychainGroupId(LCATBoundContainerInfo(c, dataRoot));
        if (gid >= 0) [usedGroups addObject:@(gid)];
    }

    // LCAppInfo.bundleIdentifier(): the live value when tracked, else the same rule read from disk.
    NSString *appIdentifier = LCATSafeString(LCATSendId(liveInfos.firstObject, @"bundleIdentifier"));
    if (appIdentifier.length == 0) {
        NSDictionary *info = LCATReadPlist([entry.bundleURL URLByAppendingPathComponent:@"Info.plist"]);
        appIdentifier = [meta[@"doUseLCBundleId"] boolValue] ? LCATSafeString(meta[@"LCOrignalBundleIdentifier"]) : nil;
        if (appIdentifier.length == 0) appIdentifier = LCATSafeString(info[@"CFBundleIdentifier"]);
    }
    if (appIdentifier.length == 0) appIdentifier = @"Unknown";   // bundleIdentifier() never returns nil

    // Plan every folder first, so an exhausted keychain group fails before the first write.
    NSMutableArray<id> *oldInfos = [NSMutableArray array];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSMutableArray<NSNumber *> *groups = [NSMutableArray array];
    NSUInteger groupsNeeded = 0;
    for (NSString *folder in picked) {
        NSDictionary *cinfo = LCATReadPlist(LCATContainerInfoURL(dataRoot, folder));
        NSInteger gid = LCATBoundKeychainGroupId(cinfo);
        if (gid < 0) groupsNeeded++;
        else [usedGroups addObject:@(gid)];
        [oldInfos addObject:cinfo ?: (id)NSNull.null];
        [names addObject:LCATContainerDisplayName(cinfo, folder)];
        [groups addObject:@(gid)];
    }
    NSMutableArray<NSNumber *> *freeGroups = [NSMutableArray array];
    for (NSUInteger g = 0; g < LCATKeychainAccessGroupCount; g++) {
        if (![usedGroups containsObject:@(g)]) [freeGroups addObject:@(g)];
    }
    if (freeGroups.count < groupsNeeded) {
        if (error) *error = LCATContainerError(LCATUnusedContainerErrorNoKeychainGroup, @"无法分配空闲的钥匙串访问组。");
        return NO;
    }
    for (NSUInteger i = 0; i < groups.count; i++) {
        if (groups[i].integerValue >= 0) continue;
        NSUInteger slot = arc4random_uniform((uint32_t)freeGroups.count);   // native: Set<Int>.randomElement()
        groups[i] = freeGroups[slot];
        [freeGroups removeObjectAtIndex:slot];
    }

    for (NSUInteger i = 0; i < picked.count; i++) {
        if (groups[i].integerValue >= 0) continue;   // the folder already carries a group: its plist stays untouched
        // Native side effect (makeLCContainerInfoPlist for "old containers"): the folder's LCContainerInfo.plist is
        // rewritten from these keys only; appIdentifier becomes this app and the keychain group is the free one above.
        NSDictionary *oldInfo = [oldInfos[i] isKindOfClass:NSDictionary.class] ? (NSDictionary *)oldInfos[i] : nil;
        NSMutableDictionary *newInfo = [NSMutableDictionary dictionaryWithDictionary:@{
            @"appIdentifier": appIdentifier,
            @"name": names[i],
            @"keychainGroupId": groups[i],
            @"isolateAppGroup": @(LCATPlistBool(oldInfo[@"isolateAppGroup"])),
            @"spoofIdentifierForVendor": @(LCATPlistBool(oldInfo[@"spoofIdentifierForVendor"]))
        }];
        NSString *spoofedIdentifier = LCATSafeString(oldInfo[@"spoofedIdentifierForVendor"]);
        if (spoofedIdentifier.length > 0) newInfo[@"spoofedIdentifierForVendor"] = spoofedIdentifier;
        NSError *writeError = nil;
        NSData *plistData = [NSPropertyListSerialization dataWithPropertyList:newInfo format:NSPropertyListBinaryFormat_v1_0 options:0 error:&writeError];
        if (!plistData || ![plistData writeToURL:LCATContainerInfoURL(dataRoot, picked[i]) options:NSDataWritingAtomic error:&writeError]) {
            if (error) *error = LCATContainerError(LCATUnusedContainerErrorWriteInfoPlist, [NSString stringWithFormat:@"无法写入「%@」的 LCContainerInfo.plist", picked[i]]);
            return NO;
        }
    }

    // LCContainer.toDict(): plain containers are stored as folderName + name only.
    NSMutableArray<NSDictionary *> *containers = [existing mutableCopy];
    for (NSUInteger i = 0; i < picked.count; i++) {
        [containers addObject:@{@"folderName": picked[i], @"name": names[i]}];
    }
    // Native side effect: "if model.uiDefaultDataFolder == nil" makes the first choice the default container, and the
    // one launched without an explicit choice. An empty string counts as no default (refreshContainersBeforeLaunch).
    NSString *firstFolder = picked.firstObject;
    BOOL setDefault = (LCATSafeString(meta[@"LCDataUUID"]).length == 0 &&
                      (!fileIsTruth || LCATSafeString(LCATSendId(liveInfos.firstObject, @"dataUUID")).length == 0));

    BOOL syncedLive = NO;
    SEL setContainersSel = NSSelectorFromString(@"setContainerInfo:");
    SEL setDefaultSel = NSSelectorFromString(@"setDataUUID:");
    for (id infoObj in liveInfos) {
        if (![infoObj respondsToSelector:setContainersSel]) continue;
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(infoObj, setContainersSel, containers);
            if (setDefault && [infoObj respondsToSelector:setDefaultSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(infoObj, setDefaultSel, firstFolder);
            }
            syncedLive = YES;
        } @catch (__unused NSException *ex) {}
    }

    // Re-read the plist after the live setters (each one saves it) so nothing LiveContainer just wrote is overwritten.
    NSMutableDictionary *diskMeta = [LCATReadPlist(metaURL) mutableCopy] ?: [meta mutableCopy] ?: [NSMutableDictionary dictionary];
    BOOL diskHasContainers = [diskMeta[@"LCContainers"] isEqual:containers];
    BOOL diskHasDefault = !setDefault || [LCATSafeString(diskMeta[@"LCDataUUID"]) isEqualToString:firstFolder];
    if (!syncedLive || !diskHasContainers || !diskHasDefault) {
        diskMeta[@"LCContainers"] = containers;
        if (setDefault) diskMeta[@"LCDataUUID"] = firstFolder;
        NSError *writeError = nil;
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:diskMeta format:NSPropertyListBinaryFormat_v1_0 options:0 error:&writeError];
        if (!data || ![data writeToURL:metaURL options:NSDataWritingAtomic error:&writeError]) {
            if (error) *error = LCATContainerError(LCATUnusedContainerErrorWriteMeta, @"写入 LCAppInfo.plist 失败");
            return NO;
        }
    }
    entry.containers = containers;
    if (setDefault) entry.dataUUID = firstFolder;
    if (addedCount) *addedCount = picked.count;
    // Every write path here ends with this (LCATCommon.h): Ultimate reloads the file into its live LCAppInfo objects
    // and refreshes the stock list at once. Also the safety net for an object skipped as a leftover by mistake.
    LCATNotifyNativeAppListChanged();
    LCATLog(@"Attached %lu unused data container(s) to %@ (liveSync=%d, default=%d)", (unsigned long)picked.count, entry.folderName, syncedLive, setDefault);
    return YES;
}

+ (BOOL)uninstallEntry:(LCATAppEntry *)entry deleteContainers:(BOOL)deleteContainers error:(NSError **)error {
    if (!entry.bundleURL || entry.isShared) return NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm removeItemAtURL:entry.bundleURL error:error]) return NO;
    if (deleteContainers && entry.containers.count > 0) {
        NSURL *docs = [fm URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
        NSURL *dataRoot = [docs URLByAppendingPathComponent:@"Data/Application"];
        for (NSDictionary *c in entry.containers) {
            NSString *folder = [c isKindOfClass:NSDictionary.class] ? LCATSafeString(c[@"folderName"]) : nil;
            if (folder.length > 0 && LCATIsSafeRelativePath(folder)) {
                [fm removeItemAtURL:[dataRoot URLByAppendingPathComponent:folder] error:nil];
            }
        }
    }
    // Native uninstall also drops the app from SharedModel.apps / hiddenApps; we cannot reach that Swift array ourselves.
    // Ultimate drops the dead entry when the notification below arrives; the official host keeps it until LiveContainer is
    // relaunched.
    [self noteNativeListStaleForUninstall];
    LCATNotifyNativeAppListChanged();
    return YES;
}

// Detected by a string probe rather than a version number: a host that keeps its stock app list in sync with disk posts a
// dedicated notification from LCAppInfo.setIsHidden:, and that notification name is compiled into the host's
// LiveContainerSwiftUI binary as a plain C string. The official host has no such notification, hence no such string, so
// it keeps the stock relaunch warnings untouched.
+ (BOOL)hostSyncsAppListWithDisk {
    static BOOL cached = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *frameworks = [NSBundle mainBundle].privateFrameworksPath;
        if (frameworks.length == 0) return;
        NSString *binary = [frameworks stringByAppendingPathComponent:@"LiveContainerSwiftUI.framework/LiveContainerSwiftUI"];
        NSData *image = [NSData dataWithContentsOfFile:binary options:NSDataReadingMappedIfSafe error:nil];
        NSData *needle = [@"LCAppHiddenFlagDidChange" dataUsingEncoding:NSUTF8StringEncoding];
        if (image.length == 0 || needle.length == 0) return;
        cached = [image rangeOfData:needle options:0 range:NSMakeRange(0, image.length)].location != NSNotFound;
    });
    return cached;
}

+ (void)noteNativeListStaleForUninstall {
    // Hosts that sync their stock list with disk drop the uninstalled app by themselves: nothing goes stale there.
    if ([self hostSyncsAppListWithDisk]) return;
    LCATNativeStaleUninstalls += 1;
}

+ (void)noteNativeListStaleForVisibilityChange {
    // Same hosts: -setIsHidden: on the live LCAppInfo makes them post LCAppHiddenFlagDidChange and re-sort their lists.
    if ([self hostSyncsAppListWithDisk]) return;
    LCATNativeStaleVisibilityChanges += 1;
}

+ (void)getNativeListStaleUninstallCount:(NSInteger *)uninstalls visibilityChangeCount:(NSInteger *)visibilityChanges {
    if (uninstalls) *uninstalls = LCATNativeStaleUninstalls;
    if (visibilityChanges) *visibilityChanges = LCATNativeStaleVisibilityChanges;
}

+ (void)clearNativeListStale {
    LCATNativeStaleUninstalls = 0;
    LCATNativeStaleVisibilityChanges = 0;
}

+ (void)syncCustomSortOrderToLiveContainer:(NSArray<LCATAppEntry *> *)orderedEntries {
    NSUserDefaults *group = [self appGroupDefaults];
    if (!group) return;
    // Written whatever LiveContainer's own sort type is: the custom order is one shared list, so switching LC to
    // "custom" later shows the order that was dragged last, on either side. Ultimate re-reads the key when the
    // notification at the end arrives; other hosts only get the defaults write (as before).
    NSMutableArray<NSString *> *nativeOrder = [NSMutableArray arrayWithCapacity:orderedEntries.count];
    for (LCATAppEntry *e in orderedEntries) {
        if (e.bundleId.length > 0 && e.folderName.length > 0) {
            [nativeOrder addObject:[NSString stringWithFormat:@"%@:%@", e.bundleId, e.folderName]];
        }
    }
    [group setObject:nativeOrder forKey:@"LCCustomSortOrder"];
    LCATNotifyNativeAppListChanged();
}

+ (NSArray<NSString *> *)nativeCustomOrderFolderNamesIfEnabled {
    NSUserDefaults *group = [self appGroupDefaults];
    if (!group) return @[];
    if (![[group stringForKey:@"LCAppSortType"] isEqualToString:@"custom"]) return @[];
    NSArray *order = [group arrayForKey:@"LCCustomSortOrder"];
    if (![order isKindOfClass:NSArray.class] || order.count == 0) return @[];
    NSMutableArray<NSString *> *folders = [NSMutableArray arrayWithCapacity:order.count];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id item in order) {
        if (![item isKindOfClass:NSString.class]) continue;
        NSString *entry = (NSString *)item;
        // Entries are "<bundleId>:<relative bundle path>" (LCAppSortManager.getUniqueIdentifier). A bundle id has no
        // colon; split on the last one anyway.
        NSRange colon = [entry rangeOfString:@":" options:NSBackwardsSearch];
        NSString *folder = (colon.location == NSNotFound) ? entry : [entry substringFromIndex:colon.location + 1];
        if (folder.length > 0 && ![seen containsObject:folder]) {
            [seen addObject:folder];
            [folders addObject:folder];
        }
    }
    return folders;
}

+ (nullable NSString *)resolvedContainerFolderForEntry:(LCATAppEntry *)entry explicitUUID:(nullable NSString *)containerUUID {
    if (containerUUID.length > 0 && LCATIsSafeRelativePath(containerUUID)) return containerUUID;
    if (entry.dataUUID.length > 0 && LCATIsSafeRelativePath(entry.dataUUID)) return entry.dataUUID;
    for (NSDictionary *c in entry.containers) {
        if (![c isKindOfClass:NSDictionary.class]) continue;
        NSString *folder = LCATSafeString(c[@"folderName"]);
        if (folder.length > 0 && LCATIsSafeRelativePath(folder)) return folder;
    }
    return nil;
}

+ (nullable NSURL *)dataFolderURLForEntry:(LCATAppEntry *)entry containerUUID:(nullable NSString *)containerUUID {
    if (!entry) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *folder = [self resolvedContainerFolderForEntry:entry explicitUUID:containerUUID];
    if (entry.isShared) {
        NSURL *groupURL = LCATSendId(NSClassFromString(@"LCSharedUtils"), @"appGroupPath");
        if (![groupURL isKindOfClass:NSURL.class]) {
            NSString *groupStr = LCATSafeString(LCATSendId(NSUserDefaults.class, @"lcAppGroupPath"));
            if (groupStr.length > 0) groupURL = [NSURL fileURLWithPath:groupStr];
        }
        if (!groupURL) {
            groupURL = [fm containerURLForSecurityApplicationGroupIdentifier:@"group.com.SideStore.SideStore"];
        }
        if (!groupURL) return nil;
        NSURL *dataRoot = [groupURL URLByAppendingPathComponent:@"LiveContainer/Data/Application"];
        return folder.length ? [dataRoot URLByAppendingPathComponent:folder] : dataRoot;
    } else {
        NSURL *docs = [fm URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
        if (!docs) return nil;
        NSURL *dataRoot = [docs URLByAppendingPathComponent:@"Data/Application"];
        return folder.length ? [dataRoot URLByAppendingPathComponent:folder] : dataRoot;
    }
}

+ (void)openDataFolderForEntry:(LCATAppEntry *)entry
                 containerUUID:(nullable NSString *)containerUUID
                    completion:(nullable void (^)(BOOL opened, NSString * _Nullable message, NSString * _Nullable folderPath))completion {
    if (!entry) {
        if (completion) completion(NO, @"无效的应用条目", nil);
        return;
    }
    NSURL *folderURL = [self dataFolderURLForEntry:entry containerUUID:containerUUID];
    NSString *folderPath = folderURL.path;
    if (folderPath.length == 0) {
        if (completion) completion(NO, @"未找到该应用的数据容器目录，请先启动一次应用生成数据容器。", nil);
        return;
    }
    if (entry.isShared) {
        // Matches upstream LiveContainer behavior: Files app's shareddocuments:// only opens private Documents/.
        if (completion) completion(NO, @"该应用为共享应用，其数据位于 App Group 容器内，iOS「文件」无法直接通过快捷链接跳转。您可以复制路径或在原版列表将其转为私有应用。", folderPath);
        return;
    }
    if (![NSFileManager.defaultManager fileExistsAtPath:folderPath]) {
        [NSFileManager.defaultManager createDirectoryAtPath:folderPath withIntermediateDirectories:YES attributes:nil error:nil];
    }
    NSString *encodedPath = [folderPath stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet] ?: folderPath;
    NSURL *filesURL = [NSURL URLWithString:[@"shareddocuments://" stringByAppendingString:encodedPath]];
    if (!filesURL) {
        if (completion) completion(NO, @"无法构造「文件」App 跳转链接。", folderPath);
        return;
    }
    LCATLog(@"Opening app data folder in Files app");
    [UIApplication.sharedApplication openURL:filesURL options:@{} completionHandler:^(BOOL success) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(success, success ? nil : @"未能拉起系统「文件」App，请确认已安装系统「文件」应用。", folderPath);
            }
        });
    }];
}

+ (void)openAppBundleFolderForEntry:(LCATAppEntry *)entry
                         completion:(nullable void (^)(BOOL opened, NSString * _Nullable message, NSString * _Nullable folderPath))completion {
    if (!entry || !entry.bundleURL.path.length) {
        if (completion) completion(NO, @"未找到应用包目录", nil);
        return;
    }
    NSString *path = entry.bundleURL.path;
    if (entry.isShared) {
        if (completion) completion(NO, @"该应用为共享应用，应用包位于 App Group 沙盒中，iOS「文件」不支持直接跳转。您可复制目录路径查看。", path);
        return;
    }
    NSString *encoded = [path stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet] ?: path;
    NSURL *filesURL = [NSURL URLWithString:[@"shareddocuments://" stringByAppendingString:encoded]];
    if (!filesURL) {
        if (completion) completion(NO, @"无法构造跳转链接", path);
        return;
    }
    [UIApplication.sharedApplication openURL:filesURL options:@{} completionHandler:^(BOOL success) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(success, success ? nil : @"未能打开系统「文件」App。", path);
        });
    }];
}

+ (nullable NSString *)launchURLStringForEntry:(LCATAppEntry *)entry
                                 containerUUID:(nullable NSString *)containerUUID
                                      forceJIT:(nullable NSNumber *)forceJIT {
    if (!entry || entry.folderName.length == 0) return nil;
    NSString *scheme = [self appUrlScheme];
    if (scheme.length == 0) return nil;
    NSURLComponents *comp = [NSURLComponents new];
    comp.scheme = scheme;
    comp.host = @"livecontainer-launch";
    NSMutableArray<NSURLQueryItem *> *items = [NSMutableArray arrayWithObject:[NSURLQueryItem queryItemWithName:@"bundle-name" value:entry.folderName]];
    NSString *uuid = containerUUID.length ? containerUUID : entry.dataUUID;
    if (uuid.length > 0) [items addObject:[NSURLQueryItem queryItemWithName:@"container-folder-name" value:uuid]];
    if (forceJIT != nil) [items addObject:[NSURLQueryItem queryItemWithName:@"jit" value:forceJIT.boolValue ? @"true" : @"false"]];
    comp.queryItems = items;
    return comp.URL.absoluteString;
}

+ (nullable NSDate *)provisioningExpirationDate {
    static NSDate *cachedDate = nil;
    static BOOL didRead = NO;
    if (didRead) return cachedDate;
    didRead = YES;

    NSString *profilePath = [NSBundle.mainBundle pathForResource:@"embedded" ofType:@"mobileprovision"];
    if (profilePath.length == 0) return nil;
    NSData *raw = [NSData dataWithContentsOfFile:profilePath];
    if (raw.length < 32) return nil;

    NSData *startTag = [@"<plist" dataUsingEncoding:NSASCIIStringEncoding];
    NSData *endTag = [@"</plist>" dataUsingEncoding:NSASCIIStringEncoding];
    NSRange startRange = [raw rangeOfData:startTag options:0 range:NSMakeRange(0, raw.length)];
    if (startRange.location == NSNotFound) return nil;
    NSRange endRange = [raw rangeOfData:endTag options:0 range:NSMakeRange(startRange.location, raw.length - startRange.location)];
    if (endRange.location == NSNotFound) return nil;

    NSData *plistData = [raw subdataWithRange:NSMakeRange(startRange.location, NSMaxRange(endRange) - startRange.location)];
    NSDictionary *dict = [NSPropertyListSerialization propertyListWithData:plistData options:0 format:NULL error:nil];
    if ([dict isKindOfClass:NSDictionary.class] && [dict[@"ExpirationDate"] isKindOfClass:NSDate.class]) {
        cachedDate = dict[@"ExpirationDate"];
    }
    return cachedDate;
}

+ (NSString *)compactStatusSummaryString {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];

    // Free storage
    NSURL *home = [NSURL fileURLWithPath:NSHomeDirectory()];
    NSNumber *avail = nil;
    if ([home getResourceValue:&avail forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil] && avail) {
        double gb = avail.doubleValue / (1000.0 * 1000.0 * 1000.0);
        [parts addObject:[NSString stringWithFormat:@"余 %.1fGB", gb]];
    }

    // Provisioning / signing certificate expiry countdown
    NSDate *exp = [self provisioningExpirationDate];
    if (exp) {
        NSTimeInterval left = [exp timeIntervalSinceNow];
        if (left <= 0) {
            [parts addObject:@"签名已过期"];
        } else if (left < 86400.0) {
            NSInteger hrs = MAX(1, (NSInteger)floor(left / 3600.0));
            [parts addObject:[NSString stringWithFormat:@"证书剩 %ldh", (long)hrs]];
        } else {
            NSInteger days = (NSInteger)ceil(left / 86400.0);
            [parts addObject:[NSString stringWithFormat:@"证书剩 %ld天", (long)days]];
        }
    }

    if (parts.count == 0) {
        return [NSString stringWithFormat:@"LC %@", [self detectedLiveContainerVersion]];
    }
    return [parts componentsJoinedByString:@" · "];
}

static BOOL LCATViewHasMultitaskGuest(UIView *view, NSUInteger depth) {
    if (!view || view.hidden || view.alpha < 0.01 || depth > 8) return NO;
    NSString *clsName = NSStringFromClass(view.class);
    if ([clsName containsString:@"VirtualWindowsHost"] ||
        [clsName containsString:@"DecoratedAppScene"] ||
        [clsName containsString:@"AppSceneView"]) {
        if (view.subviews.count > 0 && !CGRectIsEmpty(view.bounds)) {
            return YES;
        }
    }
    for (UIView *sub in view.subviews) {
        if (LCATViewHasMultitaskGuest(sub, depth + 1)) return YES;
    }
    return NO;
}

+ (BOOL)isMultitaskGuestVisibleInWindow:(nullable UIWindow *)window {
    if (!window) return NO;
    return LCATViewHasMultitaskGuest(window.rootViewController.view, 0);
}

+ (void)checkForLatestReleaseWithCompletion:(void (^)(NSString * _Nullable, NSString * _Nullable, NSString * _Nullable, NSError * _Nullable))completion {
    if (!completion) return;
    NSString *urlStr = [NSString stringWithFormat:@"https://api.github.com/repos/%@/releases/latest", LCATGitHubRepo];
    NSURL *url = [NSURL URLWithString:urlStr];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:10.0];
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"LCAnimeTheme" forHTTPHeaderField:@"User-Agent"];
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (err || !data) {
                completion(nil, nil, nil, err);
                return;
            }
            NSHTTPURLResponse *http = (NSHTTPURLResponse *)resp;
            if (http.statusCode != 200) {
                NSError *httpErr = [NSError errorWithDomain:@"LCATUpdate" code:http.statusCode userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"GitHub API 返回状态 %ld", (long)http.statusCode]}];
                completion(nil, nil, nil, httpErr);
                return;
            }
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (![json isKindOfClass:NSDictionary.class]) {
                completion(nil, nil, nil, nil);
                return;
            }
            NSString *tag = LCATSafeString(json[@"tag_name"]);
            NSString *htmlURL = LCATSafeString(json[@"html_url"]);
            NSString *body = LCATSafeString(json[@"body"]);
            completion(tag, htmlURL, body, nil);
        });
    }] resume];
}

@end
