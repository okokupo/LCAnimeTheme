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

// One unused data container of native "选择未使用的容器": a folder under Documents/Data/Application that no installed
// app (hidden ones included) is bound to. name / appIdentifier are read from the folder's own LCContainerInfo.plist
// the way LCContainer.loadName / .appIdentifier do.
@interface LCATUnusedContainer : NSObject
@property (nonatomic, copy) NSString *folderName;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy, nullable) NSString *appIdentifier;   // nil: no readable plist, or no identifier in it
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
// Ultimate is the exception: every write path here ends with LCATNotifyNativeAppListChanged() (LCATCommon.h) and that
// host reconciles its list right then, so nothing goes stale there.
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
// Writes the custom order to LiveContainer's own key (whatever its sort type is), so the order is one shared list.
+ (void)syncCustomSortOrderToLiveContainer:(NSArray<LCATAppEntry *> *)orderedEntries;
// LiveContainer's own custom order ("LCCustomSortOrder", "<bundleId>:<folder>") as bare folder names, in that order;
// empty unless LiveContainer's list is in custom mode. The launcher shows this order whenever it is in custom mode too,
// so dragging in either list gives the same sequence on both sides.
+ (NSArray<NSString *> *)nativeCustomOrderFolderNamesIfEnabled;

// Data folder & bundle folder resolution & opening in Files app (uses LiveContainer's shareddocuments:// scheme)
+ (nullable NSURL *)dataFolderURLForEntry:(LCATAppEntry *)entry containerUUID:(nullable NSString *)containerUUID;
+ (void)bindExternalFolderURL:(NSURL *)folderURL toEntry:(LCATAppEntry *)entry completion:(void (^)(BOOL ok, NSString * _Nullable message))completion;
// Native "选择未使用的容器" (LCSelectContainerView.loadUnusedContainers): every folder under Documents/Data/Application
// that no installed app, hidden ones included, is bound to. External (bookmark) folders and the app group root are
// never listed. Sorted by folder name.
+ (NSArray<LCATUnusedContainer *> *)unusedContainers;
// Native LCAppSettingsView.addContainers: appends the chosen unused folders to entry's containers; nothing is moved,
// renamed or deleted. Two native side effects are kept on purpose: a folder whose LCContainerInfo.plist carries no
// keychainGroupId gets that plist rewritten (appIdentifier becomes this app, a free keychain group is assigned), and
// the first choice becomes the default container when the app has none. The result is mirrored into LiveContainer's
// live LCAppInfo, and LCATNotifyNativeAppListChanged() follows. "Already bound" means stored in the app's
// LCAppInfo.plist, the criterion of unusedContainers above, so data folders an earlier install of the same app left
// behind can be bound back. Invalid requests, folders that are gone or already bound, the 128-container limit and a
// missing free keychain group all fail before anything is written.
+ (BOOL)attachUnusedContainers:(NSArray<NSString *> *)folderNames
                       toEntry:(LCATAppEntry *)entry
                    addedCount:(nullable NSUInteger *)addedCount
                        error:(NSError * _Nullable * _Nullable)error;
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
