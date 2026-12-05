#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#define LCAT_VERSION @"1.4.1"
#ifndef LCAT_BUILD_COMMIT
#define LCAT_BUILD_COMMIT @"dev"
#endif

FOUNDATION_EXPORT NSString *const LCATGitHubRepo;
FOUNDATION_EXPORT NSString *const LCATSettingsDidChangeNotification;
FOUNDATION_EXPORT NSString *const LCATGameConfigsDidChangeNotification;
FOUNDATION_EXPORT NSString *const LCATPrepareForGameLaunchNotification;
// Posted by this module (LCATNotifyNativeAppListChanged) right after one of its own writes changed LiveContainer's app
// data on disk: hide / unhide, JIT, tweak folder, JIT script, container binding, uninstall, custom sort order.
// LiveContainer Ultimate listens and brings its in-memory app list and LCAppInfo objects in line at once, so nothing
// needs a theme switch or a relaunch any more. Other hosts have no observer: nothing happens.
FOUNDATION_EXPORT NSString *const LCATAppListDidChangeNotification;
// Posted by LiveContainer Ultimate whenever one of its LCAppInfo objects is saved or its app list changes (install,
// uninstall, hide, share / unshare, JIT, containers, launch date...). Same string as in the host; hosts that never post
// it leave the 1 Hz disk probe as the only signal.
FOUNDATION_EXPORT NSString *const LCATHostAppListDidChangeNotification;

static inline double LCATClamp(double val, double lo, double hi) {
    if (isnan(val) || isinf(val)) return lo;
    return val < lo ? lo : (val > hi ? hi : val);
}

FOUNDATION_EXPORT NSString *LCATSupportDirectory(void);
FOUNDATION_EXPORT NSString *LCATSubdirectory(NSString *relativePath);
FOUNDATION_EXPORT NSString *LCATLogFilePath(void);
FOUNDATION_EXPORT void LCATLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
FOUNDATION_EXPORT NSString *LCATLoadedDylibName(void);

// YES only when this LiveContainer host really embeds the Ultimate built-in theme module: the host-managed flag is
// set AND the bundled module is present in the host bundle. The flag alone is not trusted: Ultimate-ThemeMod sets
// it on every launch and never clears it, and it survives an in-place install of the vanilla Ultimate build over it.
FOUNDATION_EXPORT BOOL LCATIsBuiltInHostManaged(void);

// App-list change bookkeeping (implemented in LCATEntry.m, main thread only; no timers and no file watchers).
// Theme write paths call this after a successful write: posts LCATAppListDidChangeNotification and stamps the time, so the
// caller's own refreshApps right after counts for both sides and no second rescan follows (see LCATEntry.m).
FOUNDATION_EXPORT void LCATNotifyNativeAppListChanged(void);
// The launcher calls these two around every rescan of the app folders (refreshApps): settles the pending host change and
// re-arms the 1 Hz disk probe with what the rescan read.
FOUNDATION_EXPORT void LCATNoteLauncherWillRefreshApps(void);
FOUNDATION_EXPORT void LCATNoteLauncherDidRefreshApps(void);

// Strict path validation (blocks traversal, absolute paths, control chars)
FOUNDATION_EXPORT BOOL LCATIsSafeRelativePath(NSString *path);
FOUNDATION_EXPORT BOOL LCATIsAllowedThemePackExtension(NSString *ext);
FOUNDATION_EXPORT NSString *LCATSanitizeFolderKey(NSString *rawKey);

// Semantic version compare: returns NSOrderedAscending / Same / Descending
FOUNDATION_EXPORT NSComparisonResult LCATCompareVersions(NSString *a, NSString *b);

// Hex color parsing & relative luminance math (Foundation-only for unit testing)
FOUNDATION_EXPORT BOOL LCATParseHexRGB(NSString *hex, double *rOut, double *gOut, double *bOut, double *aOut);
FOUNDATION_EXPORT NSString *LCATFormatHexRGB(double r, double g, double b);
FOUNDATION_EXPORT double LCATRelativeLuminance(double r, double g, double b);
FOUNDATION_EXPORT double LCATContrastRatio(double l1, double l2);

NS_ASSUME_NONNULL_END
