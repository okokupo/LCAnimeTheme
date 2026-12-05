#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface LCATAppEntry : NSObject
@property (nonatomic, strong) NSURL *bundleURL;
@property (nonatomic, copy) NSString *folderName;       // e.g. MyGame.app (used for livecontainer-launch)
@property (nonatomic, copy) NSString *storageKey;       // unique key (private/<folder> or shared/<folder>)
@property (nonatomic, copy) NSString *originalName;
@property (nonatomic, copy) NSString *bundleId;
@property (nonatomic, copy, nullable) NSString *version;
@property (nonatomic, copy, nullable) NSString *dataUUID;
@property (nonatomic, copy, nullable) NSString *tweakFolder;
@property (nonatomic, copy, nullable) NSString *jitLaunchScriptJs;
@property (nonatomic, copy) NSArray<NSDictionary *> *containers;
@property (nonatomic, copy, nullable) NSString *remark;
@property (nonatomic, strong, nullable) NSDate *lastLaunched;
@property (nonatomic) BOOL isShared;
@property (nonatomic) BOOL isHidden;
@property (nonatomic) BOOL isLocked;
@property (nonatomic) BOOL isJITNeeded;
@property (nonatomic) BOOL is32Bit;
@property (nonatomic) BOOL isBuiltinSideStore;
@end

@interface LCATScanStats : NSObject
@property (nonatomic) NSUInteger visibleCount;
@property (nonatomic) NSUInteger hiddenCount;
@property (nonatomic) NSUInteger ambiguousCount;
@property (nonatomic) NSUInteger damagedCount;
@end

@interface LCATHostBridge : NSObject

// Strict host-only gate: returns NO inside any guest app, LiveProcess, or SideStore process.
+ (BOOL)isLiveContainerHostUI;
// Host-only weak tracker on LCAppInfo -initWithBundlePath: so JIT / TweakFolder / Script toggles
// immediately update LiveContainer's in-memory LCAppInfo and never get overwritten on launch.
+ (void)installLiveAppInfoTrackerIfAvailable;
+ (NSString *)detectedLiveContainerVersion;
+ (NSString *)currentJITEnablerDisplayName;
+ (NSString *)displayLabelForJITScript:(nullable NSString *)scriptJs;
+ (nullable NSString *)appUrlScheme;
+ (BOOL)isSecondaryLiveContainer; // Live2 / Live3 (scheme != "livecontainer")
+ (BOOL)isBuiltInSideStoreAvailable;
+ (nullable NSUserDefaults *)appGroupDefaults;
+ (NSString *)localizedMyAppsTitle;
+ (NSString *)localizedAppCounterForCount:(NSUInteger)count;

// App scanning (read-only on .app bundles)
+ (NSArray<LCATAppEntry *> *)scanInstalledAppsIncludingHidden:(BOOL)includeHidden
                                                   savedOrder:(nullable NSArray<NSString *> *)savedOrder
                                                     statsOut:(LCATScanStats * _Nullable * _Nullable)statsOut;
// Stat-only fingerprint of LiveContainer's Applications folders + each app's LCAppInfo.plist mtime (no plist parsing).
// Changes whenever an app is installed / replaced / removed / gets its metadata rewritten; drives the live refresh.
+ (NSString *)applicationsFingerprint;

// LiveContainer builds its own in-memory app list once at launch (SwiftUI SharedModel.apps / hiddenApps) and has no
// reload entry point at runtime, so uninstalls / visibility changes made here are not reflected by the stock list
// until the process restarts. The launcher reads these to warn before switching to the stock list.
+ (void)noteNativeListStaleForUninstall;
+ (void)noteNativeListStaleForVisibilityChange;
+ (void)getNativeListStaleUninstallCount:(nullable NSInteger *)uninstalls visibilityChangeCount:(nullable NSInteger *)visibilityChanges;
+ (void)clearNativeListStale;
// YES only when the host LiveContainer keeps its own stock app list in sync with disk, so nothing done here leaves that
// list stale and the relaunch warnings above do not apply. Evaluated once per process; NO on the official host.
+ (BOOL)hostSyncsAppListWithDisk;

// Fast & async icon provider (reuses LiveContainer's UIImage +generateIconForBundleURL:style:hasBorder:)
+ (BOOL)isDarkModeIconEnabled;
+ (nullable UIImage *)cachedNativeIconForEntry:(LCATAppEntry *)entry darkMode:(BOOL)darkMode;
+ (nullable UIImage *)fastBundleIconForEntry:(LCATAppEntry *)entry;
+ (nullable UIImage *)fastBundleIconForEntry:(LCATAppEntry *)entry darkMode:(BOOL)darkMode;
+ (void)loadNativeIconForEntry:(LCATAppEntry *)entry
                      darkMode:(BOOL)darkMode
                    completion:(void (^)(UIImage * _Nullable image))completion;
+ (void)purgeIconCache;

// Native URL-based launch (preserves signing, JIT, containers, Face ID lock, LocalDevVPN, multitask)
+ (void)launchEntry:(LCATAppEntry *)entry
      containerUUID:(nullable NSString *)containerUUID
           forceJIT:(nullable NSNumber *)forceJIT
         completion:(nullable void (^)(BOOL accepted, NSString * _Nullable errorMessage))completion;
+ (void)launchBuiltInSideStoreWithCompletion:(nullable void (^)(BOOL accepted, NSString * _Nullable errorMessage))completion;

// App visibility / tweak folder / JIT / uninstall / sort mirroring (safe wrappers with live LCAppInfo RAM sync)
+ (BOOL)setEntry:(LCATAppEntry *)entry hidden:(BOOL)hidden error:(NSError * _Nullable * _Nullable)error;
+ (BOOL)setEntry:(LCATAppEntry *)entry tweakFolder:(nullable NSString *)tweakFolder error:(NSError * _Nullable * _Nullable)error;
+ (BOOL)setEntry:(LCATAppEntry *)entry jitNeeded:(BOOL)jitNeeded error:(NSError * _Nullable * _Nullable)error;
+ (BOOL)setEntry:(LCATAppEntry *)entry jitLaunchScriptJs:(nullable NSString *)scriptJs error:(NSError * _Nullable * _Nullable)error;
+ (NSArray<NSString *> *)availableTweakFolders;
+ (BOOL)uninstallEntry:(LCATAppEntry *)entry deleteContainers:(BOOL)deleteContainers error:(NSError * _Nullable * _Nullable)error;
+ (void)syncCustomSortOrderToLiveContainerIfEnabled:(NSArray<LCATAppEntry *> *)orderedEntries;

// Data folder & bundle folder resolution & opening in Files app (uses LiveContainer's shareddocuments:// scheme)
+ (nullable NSURL *)dataFolderURLForEntry:(LCATAppEntry *)entry containerUUID:(nullable NSString *)containerUUID;
+ (void)bindExternalFolderURL:(NSURL *)folderURL toEntry:(LCATAppEntry *)entry completion:(void (^)(BOOL ok, NSString * _Nullable message))completion;
+ (void)openDataFolderForEntry:(LCATAppEntry *)entry
                 containerUUID:(nullable NSString *)containerUUID
                    completion:(nullable void (^)(BOOL opened, NSString * _Nullable message, NSString * _Nullable folderPath))completion;
+ (void)openAppBundleFolderForEntry:(LCATAppEntry *)entry
                         completion:(nullable void (^)(BOOL opened, NSString * _Nullable message, NSString * _Nullable folderPath))completion;
+ (nullable NSString *)launchURLStringForEntry:(LCATAppEntry *)entry
                                 containerUUID:(nullable NSString *)containerUUID
                                      forceJIT:(nullable NSNumber *)forceJIT;

// Real provisioning profile expiry & free storage telemetry (zero private APIs, < 1ms)
+ (nullable NSDate *)provisioningExpirationDate;
+ (NSString *)compactStatusSummaryString;

// Multitask guest scene detection (pauses heavy animations when a LiveProcess guest is visible)
+ (BOOL)isMultitaskGuestVisibleInWindow:(nullable UIWindow *)window;

// Optional GitHub release update check (manual trigger)
+ (void)checkForLatestReleaseWithCompletion:(void (^)(NSString * _Nullable latestVersion,
                                                      NSString * _Nullable releaseURL,
                                                      NSString * _Nullable notes,
                                                      NSError * _Nullable error))completion;

@end

NS_ASSUME_NONNULL_END
