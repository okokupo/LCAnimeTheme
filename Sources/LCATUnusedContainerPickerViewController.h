#import <UIKit/UIKit.h>
#import "LCATHostBridge.h"

NS_ASSUME_NONNULL_BEGIN

// Native LCSelectContainerView equivalent ("选择未使用的容器"): a multi-select sheet listing LiveContainer's unused
// data containers, i.e. folders under Documents/Data/Application that no app is bound to. Each row shows the display
// name and "folderName - appIdentifier". Done hands the chosen folder names back in list order; the caller binds them.
@interface LCATUnusedContainerPickerViewController : UITableViewController

// Called after the sheet has been dismissed. The first name is the one that becomes the app's default container
// when the app has none (native addContainers rule).
@property (nonatomic, copy, nullable) void (^onConfirm)(NSArray<NSString *> *folderNames);

- (instancetype)initWithContainers:(NSArray<LCATUnusedContainer *> *)containers;

@end

NS_ASSUME_NONNULL_END
