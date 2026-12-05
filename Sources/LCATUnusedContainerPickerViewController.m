#import "LCATUnusedContainerPickerViewController.h"
#import "LCATGlassAndDecor.h"
#import "LCATThemeModel.h"

@interface LCATUnusedContainerPickerViewController ()
@property (nonatomic, copy) NSArray<LCATUnusedContainer *> *containers;
@property (nonatomic, strong) UIBarButtonItem *doneButton;
@end

@implementation LCATUnusedContainerPickerViewController

- (instancetype)initWithContainers:(NSArray<LCATUnusedContainer *> *)containers {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _containers = [containers copy] ?: @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择未使用的容器";
    self.view.tintColor = [LCATSettingsStore.shared resolvedPrimaryColor];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"取消"
                                                                            style:UIBarButtonItemStylePlain
                                                                           target:self
                                                                           action:@selector(cancelTapped)];
    self.doneButton = [[UIBarButtonItem alloc] initWithTitle:@"完成"
                                                       style:UIBarButtonItemStyleDone
                                                      target:self
                                                      action:@selector(doneTapped)];
    self.doneButton.enabled = NO;
    self.navigationItem.rightBarButtonItem = self.doneButton;
    // The native sheet opens with editMode already active: circle checkmarks, several rows at a time.
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    [self.tableView setEditing:YES animated:NO];
}

- (void)cancelTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)doneTapped {
    // List order, so the first selected row is the one that may become the app's default container.
    NSMutableArray<NSString *> *folderNames = [NSMutableArray array];
    NSArray<NSIndexPath *> *selected = [self.tableView.indexPathsForSelectedRows sortedArrayUsingSelector:@selector(compare:)];
    for (NSIndexPath *indexPath in selected) {
        if ((NSUInteger)indexPath.row < self.containers.count) [folderNames addObject:self.containers[(NSUInteger)indexPath.row].folderName];
    }
    if (folderNames.count == 0) return;
    void (^confirm)(NSArray<NSString *> *) = self.onConfirm;
    // The caller shows a toast or an alert right away, so hand over only once this sheet is gone.
    [self dismissViewControllerAnimated:YES completion:^{
        if (confirm) confirm(folderNames);
    }];
}

#pragma mark - UITableViewDataSource

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX((NSInteger)1, (NSInteger)self.containers.count);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.containers.count == 0) {
        UITableViewCell *emptyCell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        emptyCell.selectionStyle = UITableViewCellSelectionStyleNone;
        emptyCell.textLabel.text = @"无未使用的数据文件夹。";
        emptyCell.textLabel.textColor = UIColor.secondaryLabelColor;
        emptyCell.textLabel.textAlignment = NSTextAlignmentCenter;
        return emptyCell;
    }

    static NSString *const kReuseID = @"lcat_unused_container_cell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kReuseID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:kReuseID];
        cell.textLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12.0];
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    }
    LCATUnusedContainer *container = self.containers[(NSUInteger)indexPath.row];
    cell.textLabel.text = container.name;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ - %@", container.folderName, container.appIdentifier ?: @"未知App"];
    return cell;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (self.containers.count == 0) return nil;
    return @"只会把这些文件夹绑定到该应用，不移动、不改名、不删除文件夹，也不改动其中的存档。";
}

#pragma mark - UITableViewDelegate

- (NSIndexPath *)tableView:(UITableView *)tableView willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if ((NSUInteger)indexPath.row >= self.containers.count) return nil;   // the "no unused folders" row
    return indexPath;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    LCATHapticSelection();
    self.doneButton.enabled = self.tableView.indexPathsForSelectedRows.count > 0;
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    self.doneButton.enabled = self.tableView.indexPathsForSelectedRows.count > 0;
}

@end
