#import "KHProxyPanel.h"
#import "KHSettings.h"
#import "KHRuntimeConfig.h"
#import "KHSocketHook.h"
#import "KHAVRelay.h"
#import "KHLog.h"
#import "KHVersion.h"
#import "KHCore.h"

#import <UIKit/UIKit.h>

typedef NS_ENUM(NSInteger, KHSection) {
    KHSectionMaster       = 0,
    KHSectionCore         = 1,
    KHSectionManualToggle = 2,   // 「手动代理（备用）」折叠入口
    KHSectionType         = 3,
    KHSectionConnection   = 4,
    KHSectionAuth         = 5,
    KHSectionStored       = 6,
    KHSectionAdvanced     = 7,
    KHSectionDiagnostics  = 8,
    KHSectionVersion      = 9,   // 版本号单独一行，显示在面板最底部
    KHSectionCount        = 10,
};

static UIWindow *g_panelWindow = nil;
static __weak UIWindow *g_previousKeyWindow = nil;

#pragma mark - Small UI helpers

static void KHSafePresentActionSheet(UIViewController *presenter,
                                      UIAlertController *sheet,
                                      UIView *sourceView,
                                      UIBarButtonItem *barButton) {
    UIPopoverPresentationController *popover = sheet.popoverPresentationController;
    if (popover) {
        if (barButton) {
            popover.barButtonItem = barButton;
        } else {
            UIView *source = (sourceView && sourceView.window) ? sourceView : presenter.view;
            popover.sourceView = source;
            popover.sourceRect = (source == sourceView)
                ? sourceView.bounds
                : CGRectMake(source.bounds.size.width / 2.0,
                             source.bounds.size.height / 2.0, 1, 1);
        }
    }
    [presenter presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - Log viewer

@interface KHLogViewController : UIViewController
@property (nonatomic, strong) UITextView *textView;
@end

@implementation KHLogViewController

- (void)loadView {
    UIView *root = [[UIView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    root.backgroundColor = [UIColor systemBackgroundColor];
    UITextView *textView = [[UITextView alloc] init];
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    textView.editable = NO;
    textView.selectable = YES;
    textView.alwaysBounceVertical = YES;
    textView.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightRegular];
    textView.backgroundColor = [UIColor systemBackgroundColor];
    textView.textColor = [UIColor labelColor];
    [root addSubview:textView];
    [NSLayoutConstraint activateConstraints:@[
        [textView.leadingAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.leadingAnchor],
        [textView.trailingAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.trailingAnchor],
        [textView.topAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.topAnchor],
        [textView.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
    ]];
    self.view = root;
    self.textView = textView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"运行日志";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"操作"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(showActions)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadLog];
}

- (void)reloadLog {
    NSString *text = [NSString stringWithFormat:@"%@\n\n──── 日志 ────\n%@",
                      KHLogDiagnosticsReport(), KHLogAllLines()];
    self.textView.text = text;
    if (text.length) {
        [self.textView scrollRangeToVisible:NSMakeRange(text.length - 1, 1)];
    }
}

- (void)showActions {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"日志操作"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"刷新" style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *a) { [weakSelf reloadLog]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"复制全部日志" style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *a) {
        [UIPasteboard generalPasteboard].string = KHLogAllLines();
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"复制诊断摘要" style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *a) {
        [UIPasteboard generalPasteboard].string = KHLogDiagnosticsReport();
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"清空日志" style:UIAlertActionStyleDestructive
                                             handler:^(UIAlertAction *a) {
        KHLogClear();
        [weakSelf reloadLog];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"重置连接统计" style:UIAlertActionStyleDestructive
                                             handler:^(UIAlertAction *a) {
        KHLogResetStats();
        [weakSelf reloadLog];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    KHSafePresentActionSheet(self, sheet, nil, self.navigationItem.rightBarButtonItem);
}

@end

#pragma mark - Core node list

/** Node picker: tap a row to switch the sing-box selector, "测速" runs a
 *  Clash API delay test through every node. */
@interface KHNodeListViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *delays;
@property (nonatomic, strong) UISegmentedControl *sortControl;
@property (nonatomic, assign) NSInteger sortMode;   // 0 = 默认, 1 = 按延迟
@property (nonatomic, assign) BOOL measuring;
@end

static NSString *KHNodeDelaysDefaultsKey(void) {
    NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"Keyhole";
    return [NSString stringWithFormat:@"KH.%@.nodeDelays", bid];
}

/** Load the last "测速" results so the list shows latencies right after opening
 *  instead of "—" until the user measures again. */
static NSMutableDictionary<NSString *, NSNumber *> *KHLoadNodeDelays(void) {
    NSMutableDictionary<NSString *, NSNumber *> *dict = [NSMutableDictionary dictionary];
    NSDictionary *saved = [[NSUserDefaults standardUserDefaults]
                           dictionaryForKey:KHNodeDelaysDefaultsKey()];
    if ([saved isKindOfClass:[NSDictionary class]]) {
        for (id key in saved) {
            id value = saved[key];
            if ([key isKindOfClass:[NSString class]] && [value isKindOfClass:[NSNumber class]]) {
                dict[key] = value;
            }
        }
    }
    return dict;
}

static void KHSaveNodeDelays(NSDictionary<NSString *, NSNumber *> *delays) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (delays.count) {
        [defaults setObject:[delays copy] forKey:KHNodeDelaysDefaultsKey()];
    } else {
        [defaults removeObjectForKey:KHNodeDelaysDefaultsKey()];
    }
}

@implementation KHNodeListViewController

- (void)loadView {
    UITableView *tableView = [[UITableView alloc] initWithFrame:[UIScreen mainScreen].bounds
                                                          style:UITableViewStyleInsetGrouped];
    tableView.dataSource = self;
    tableView.delegate = self;
    self.view = tableView;
    self.tableView = tableView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"节点";
    self.delays = KHLoadNodeDelays();
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"测速"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(measureAll)];

    // Native segmented control: 默认 = subscription order, 按延迟 = latency ascending.
    UISegmentedControl *sort = [[UISegmentedControl alloc] initWithItems:@[@"默认", @"按延迟"]];
    sort.selectedSegmentIndex = 0;
    [sort addTarget:self action:@selector(sortChanged:) forControlEvents:UIControlEventValueChanged];
    self.sortControl = sort;

    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 52)];
    [header addSubview:sort];
    self.tableView.tableHeaderView = header;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIView *header = self.tableView.tableHeaderView;
    if (!header) return;
    CGFloat width = self.tableView.bounds.size.width;
    // Assign tableHeaderView ONLY when its width actually changes. Assigning
    // it on every layout pass re-triggers layout and loops forever, which
    // hangs the main thread the moment this screen appears.
    if (fabs(header.frame.size.width - width) > 0.5) {
        CGRect frame = header.frame;
        frame.size.width = width;
        header.frame = frame;
        self.tableView.tableHeaderView = header;
    }
    self.sortControl.frame = CGRectMake(20, 8, MAX(0, width - 40), 36);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}

- (NSArray<KHCoreNode *> *)nodes {
    return [KHCore shared].nodes;
}

/** Rows in display order. 默认 = subscription order; 按延迟 = smallest delay
 *  first, nodes without a result (or unreachable) last, ties keep the
 *  original order. */
- (NSArray<KHCoreNode *> *)displayNodes {
    NSMutableArray<KHCoreNode *> *infos = [NSMutableArray array];
    NSMutableArray<KHCoreNode *> *reals = [NSMutableArray array];
    for (KHCoreNode *node in self.nodes) {
        [node.info ? infos : reals addObject:node];
    }
    if (self.sortMode == 1 && reals.count > 1) {
        [reals sortUsingComparator:^NSComparisonResult(KHCoreNode *a, KHCoreNode *b) {
            NSNumber *da = self.delays[a.name];
            NSNumber *db = self.delays[b.name];
            NSInteger va = (da && da.integerValue >= 0) ? da.integerValue : NSIntegerMax;
            NSInteger vb = (db && db.integerValue >= 0) ? db.integerValue : NSIntegerMax;
            if (va == vb) return NSOrderedSame;
            return va < vb ? NSOrderedAscending : NSOrderedDescending;
        }];
    }
    [infos addObjectsFromArray:reals];   // info banners stay on top
    return infos;
}

- (void)sortChanged:(UISegmentedControl *)control {
    self.sortMode = control.selectedSegmentIndex;
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.nodes.count > 0 ? (NSInteger)self.nodes.count : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    KHCore *core = [KHCore shared];
    if (!core.available) return @"此构建未包含内置核心（KH_WITH_CORE）。";
    if (!core.running) return @"核心未运行：打开「内置核心」开关后节点才可用。";
    return [NSString stringWithFormat:@"点节点切换（✓ = 当前）；测速后可用上方分段控件按延迟排序。当前：%@",
            core.selectedNode ?: @"-"];
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc]
                             initWithStyle:UITableViewCellStyleSubtitle
                             reuseIdentifier:[NSUUID UUID].UUIDString];
    KHCore *core = [KHCore shared];
    NSArray<KHCoreNode *> *rows = [self displayNodes];
    if (rows.count == 0) {
        cell.textLabel.text = @"没有节点";
        cell.textLabel.textColor = [UIColor secondaryLabelColor];
        cell.detailTextLabel.text = @"先返回上一页导入订阅";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    KHCoreNode *node = rows[(NSUInteger)indexPath.row];
    if (node.info) {
        cell.textLabel.text = node.name;
        cell.textLabel.font = [UIFont systemFontOfSize:14.0];
        cell.textLabel.textColor = [UIColor secondaryLabelColor];
        cell.textLabel.numberOfLines = 2;
        cell.detailTextLabel.text = @"订阅信息";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    BOOL selected = [node.name isEqualToString:core.selectedNode];
    cell.textLabel.text = node.name;   // selection is shown by the trailing checkmark + bold
    cell.textLabel.font = selected ? [UIFont boldSystemFontOfSize:16.0]
                                   : [UIFont systemFontOfSize:16.0];
    cell.textLabel.numberOfLines = 2;
    NSNumber *delay = self.delays[node.name];
    if (delay) {
        NSInteger ms = delay.integerValue;
        cell.detailTextLabel.text = ms >= 0
            ? [NSString stringWithFormat:@"%@ · %ld 毫秒", node.type, (long)ms]
            : [NSString stringWithFormat:@"%@ · 不可用", node.type];
        cell.detailTextLabel.textColor = ms >= 0 ? [UIColor systemBlueColor]
                                                 : [UIColor secondaryLabelColor];
    } else {
        cell.detailTextLabel.text = self.measuring ? @"测速中..." : node.type;
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    }
    cell.accessoryType = selected ? UITableViewCellAccessoryCheckmark
                                  : UITableViewCellAccessoryNone;
    cell.tintColor = [UIColor systemBlueColor];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSArray<KHCoreNode *> *rows = [self displayNodes];
    if (indexPath.row >= (NSInteger)rows.count) return;
    KHCoreNode *node = rows[(NSUInteger)indexPath.row];
    if (node.info) return;   // subscription info banner, not a proxy
    [[KHCore shared] selectNode:node.name completion:^(NSError * _Nullable error) {
        if (error) {
            UIAlertController *alert =
                [UIAlertController alertControllerWithTitle:@"切换失败"
                                                    message:error.localizedDescription
                                             preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                                      style:UIAlertActionStyleDefault
                                                    handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        }
        [self.tableView reloadData];
    }];
}

- (void)measureAll {
    if (self.measuring) return;
    if (self.nodes.count == 0) return;
    self.measuring = YES;
    [self.delays removeAllObjects];
    [self.tableView reloadData];
    __weak typeof(self) weakSelf = self;
    [[KHCore shared] measureAllDelaysWithCompletion:^(NSDictionary<NSString *, NSNumber *> *results) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.measuring = NO;
        [self.delays removeAllObjects];
        [self.delays addEntriesFromDictionary:results ?: @{}];
        KHSaveNodeDelays(self.delays);
        [self.tableView reloadData];
    }];
}

@end

#pragma mark - 本地节点页面

/** Same screen as the subscription node list (测速 / 按延迟排序 / ✓ 当前), but
 *  lists only the hand-imported nodes and adds a ＋ button that pastes a
 *  share link. Stored separately from the subscription. */
@interface KHLocalNodesViewController : KHNodeListViewController
@end

@implementation KHLocalNodesViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"本地节点";
    UIBarButtonItem *add = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                             target:self
                             action:@selector(addLocalNode)];
    UIBarButtonItem *measure = self.navigationItem.rightBarButtonItem;
    if (measure) {
        self.navigationItem.rightBarButtonItems = @[add, measure];   // ＋ 在最右，测速在它左边
    } else {
        self.navigationItem.rightBarButtonItem = add;
    }
}

- (NSArray<KHCoreNode *> *)nodes {
    return [KHCore shared].localNodes;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    KHCore *core = [KHCore shared];
    if (!core.available) return @"此构建未包含内置核心（KH_WITH_CORE）。";
    if (!core.running) return @"核心未运行：打开「内置核心」开关后节点才可用。";
    if (core.localNodes.count == 0) return @"还没有本地节点：点右上角 ＋，粘贴节点分享链接。";
    return [NSString stringWithFormat:@"本地节点与订阅分开保存，更新订阅不会动它们。点节点切换（✓ = 当前）。当前：%@",
            core.selectedNode ?: @"-"];
}

- (void)addLocalNode {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"导入本地节点"
                                            message:@"粘贴节点分享链接（一行一条），与订阅分开保存"
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"vless:// / vmess:// / trojan:// / ss:// / hy2:// …";
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"导入" style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *action) {
        NSString *text = alert.textFields.firstObject.text ?: @"";
        if (!text.length) return;
        [[KHCore shared] importLocalNodesText:text
                                   completion:^(NSError * _Nullable error,
                                                NSUInteger added, NSUInteger total) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.tableView reloadData];
                UIAlertController *result = [UIAlertController
                    alertControllerWithTitle:(error ? @"导入失败" : @"已导入")
                                     message:(error ? (error.localizedDescription ?: @"未知错误")
                                                    : [NSString stringWithFormat:@"新增 %lu 个本地节点（本地共 %lu 个）",
                                                       (unsigned long)added, (unsigned long)total])
                              preferredStyle:UIAlertControllerStyleAlert];
                [result addAction:[UIAlertAction actionWithTitle:@"好"
                                                            style:UIAlertActionStyleDefault
                                                          handler:nil]];
                [self presentViewController:result animated:YES completion:nil];
            });
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

#pragma mark - Panel view controller

@interface KHProxyPanelViewController : UIViewController
    <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate>

@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UITextField *serverField;
@property (nonatomic, strong) UITextField *portField;
@property (nonatomic, strong) UITextField *userField;
@property (nonatomic, strong) UITextField *passField;
@property (nonatomic, strong) UISwitch *masterSwitch;
@property (nonatomic, strong) UISwitch *socketSwitch;
@property (nonatomic, strong) UISwitch *quicSwitch;
@property (nonatomic, strong) UISwitch *videoSwitch;
@property (nonatomic, strong) UISwitch *verboseSwitch;
@property (nonatomic, strong) UISwitch *coreSwitch;
@property (nonatomic, strong) UIBarButtonItem *saveButton;
@property (nonatomic, assign) BOOL manualExpanded;   // 「手动代理（备用）」展开状态
@property (nonatomic, strong) NSMutableArray<NSString *> *statusLines;
@property (nonatomic, assign) NSUInteger pingGeneration;

@end

@implementation KHProxyPanelViewController

- (void)loadView {
    UITableView *tableView = [[UITableView alloc] initWithFrame:[UIScreen mainScreen].bounds
                                                          style:UITableViewStyleInsetGrouped];
    tableView.dataSource = self;
    tableView.delegate = self;
    tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    tableView.rowHeight = 48.0;
    self.view = tableView;
    self.tableView = tableView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"代理";

    // Native text bar buttons (system appearance, adapts to Liquid Glass).
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"关闭"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(closeTapped)];
    UIBarButtonItem *save = [[UIBarButtonItem alloc] initWithTitle:@"保存"
                                                             style:UIBarButtonItemStyleDone
                                                            target:self
                                                            action:@selector(saveTapped)];
    self.saveButton = save;
    self.navigationItem.rightBarButtonItem = save;

    self.statusLines = [NSMutableArray array];
    [self.tableView reloadData];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self updateSaveButton];
    [self refreshStatuses];
}

#pragma mark - Data sync

/** Keep edits in the model so a table reload (type switch, ping result) does not
 *  discard text the user has already typed. Persisted only on "Save". */
- (void)syncFieldsToProfile {
    KHProxyProfile *p = [KHSettings shared].activeProfile;
    if (!p) return;
    // The manual fields do not exist while the standby section is collapsed —
    // never overwrite the saved profile with empty strings in that state.
    if (self.serverField) p.host = self.serverField.text ?: @"";
    if (self.portField) p.port = [self.portField.text integerValue];
    if (self.userField) p.username = self.userField.text ?: @"";
    if (self.passField) p.password = self.passField.text ?: @"";
}

- (void)updateSaveButton {
    NSString *host = [self.serverField.text stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSInteger port = [self.portField.text integerValue];
    BOOL valid = host.length > 0 && port > 0 && port <= 65535;
    if ([KHSettings shared].coreEnabled) valid = YES;   // 核心模式下手动字段可不填
    self.saveButton.enabled = valid;   // 置灰 = 还不能保存（服务器为空等）
}

- (void)refreshStatuses {
    KHSettings *settings = [KHSettings shared];
    // The save button's validity depends on coreEnabled / the manual fields,
    // both of which change without the panel being re-opened. Recompute here so
    // toggling a switch updates it right away (before this it stayed grey
    // until the panel was closed and opened again).
    [self updateSaveButton];
    NSUInteger generation = ++self.pingGeneration;
    NSInteger count = (NSInteger)settings.profiles.count;

    self.statusLines = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
    for (KHProxyProfile *p in settings.profiles) {
        [self.statusLines addObject:[p isValid]
            ? [NSString stringWithFormat:@"%@, 正在检查...", p.typeName]
            : @"未配置"];
    }
    [self.tableView reloadData];

    for (NSInteger index = 0; index < count; index++) {
        KHProxyProfile *profile = settings.profiles[index];
        if (![profile isValid]) continue;
        __weak typeof(self) weakSelf = self;
        KHMeasureProxyLatency(profile, ^(NSInteger milliseconds, BOOL reachable, NSString *detail) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || generation != self.pingGeneration) return;
            if (index >= (NSInteger)self.statusLines.count) return;
            self.statusLines[index] = reachable
                ? [NSString stringWithFormat:@"已连接, Ping: %ld 毫秒", (long)milliseconds]
                : [NSString stringWithFormat:@"无法连接 · %@", detail ?: @"未知错误"];
            NSIndexPath *path = [NSIndexPath indexPathForRow:index + 1
                                                  inSection:KHSectionStored];
            [self.tableView reloadRowsAtIndexPaths:@[path]
                                  withRowAnimation:UITableViewRowAnimationNone];
        });
    }
}

#pragma mark - Cell construction

/** Add a borderless input row like Telegram's underlined fields. */
- (void)addTextFieldToCell:(UITableViewCell *)cell
               placeholder:(NSString *)placeholder
                      text:(NSString *)text
              keyboardType:(UIKeyboardType)keyboardType
                    secure:(BOOL)secure
                    assign:(void (^)(UITextField *field))assign {
    UITextField *field = [[UITextField alloc] init];
    field.translatesAutoresizingMaskIntoConstraints = NO;
    field.placeholder = placeholder;
    field.text = text;
    field.font = [UIFont systemFontOfSize:17.0];
    field.keyboardType = keyboardType;
    field.secureTextEntry = secure;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.clearButtonMode = UITextFieldViewModeWhileEditing;
    field.returnKeyType = UIReturnKeyDone;
    field.delegate = self;
    [field addTarget:self action:@selector(textDidChange:)
        forControlEvents:UIControlEventEditingChanged];
    [cell.contentView addSubview:field];
    [NSLayoutConstraint activateConstraints:@[
        [field.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:20.0],
        [field.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-20.0],
        [field.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:4.0],
        [field.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-4.0],
    ]];
    if (assign) assign(field);
}

- (UISwitch *)switchInCell:(UITableViewCell *)cell
                       on:(BOOL)on
                   action:(SEL)action {
    UISwitch *control = [[UISwitch alloc] init];
    control.on = on;
    [control addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = control;
    return control;
}

- (void)configureStoredCell:(UITableViewCell *)cell
                    profile:(KHProxyProfile *)profile
                      index:(NSInteger)index {
    KHSettings *settings = [KHSettings shared];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    UILabel *tick = [[UILabel alloc] init];
    tick.translatesAutoresizingMaskIntoConstraints = NO;
    tick.text = (index == settings.activeIndex) ? @"✓" : @"";
    tick.textColor = [UIColor systemBlueColor];
    tick.font = [UIFont boldSystemFontOfSize:16.0];
    [cell.contentView addSubview:tick];

    UILabel *title = [[UILabel alloc] init];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = [profile displayAddress];
    title.font = [UIFont systemFontOfSize:16.0];
    [cell.contentView addSubview:title];

    UILabel *subtitle = [[UILabel alloc] init];
    subtitle.translatesAutoresizingMaskIntoConstraints = NO;
    NSString *status = index < (NSInteger)self.statusLines.count ? self.statusLines[index] : @"";
    subtitle.text = status;
    subtitle.font = [UIFont systemFontOfSize:12.0];
    subtitle.textColor = [status hasPrefix:@"已连接"] ? [UIColor systemBlueColor]
                                                      : [UIColor secondaryLabelColor];
    subtitle.numberOfLines = 2;
    [cell.contentView addSubview:subtitle];

    [NSLayoutConstraint activateConstraints:@[
        [tick.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16.0],
        [tick.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
        [tick.widthAnchor constraintEqualToConstant:20.0],
        [title.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:38.0],
        [title.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-46.0],
        [title.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:7.0],
        [subtitle.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [subtitle.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:1.0],
    ]];

    UIButton *info = [UIButton buttonWithType:UIButtonTypeInfoLight];
    info.tintColor = [UIColor systemBlueColor];
    info.tag = index;
    [info addTarget:self action:@selector(infoTapped:) forControlEvents:UIControlEventTouchUpInside];
    cell.accessoryView = info;
}

- (void)configureCell:(UITableViewCell *)cell atIndexPath:(NSIndexPath *)indexPath {
    KHSettings *settings = [KHSettings shared];
    KHProxyProfile *active = settings.activeProfile;
    __weak typeof(self) weakSelf = self;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.tintColor = [UIColor systemBlueColor];

    switch ((KHSection)indexPath.section) {
        case KHSectionMaster: {
            cell.textLabel.text = @"使用代理";
            self.masterSwitch = [self switchInCell:cell on:settings.enabled
                                            action:@selector(masterChanged:)];
            break;
        }
        case KHSectionCore: {
            KHCore *core = [KHCore shared];
            if (indexPath.row == 0) {
                cell.textLabel.text = @"内置核心 (sing-box)";
                cell.detailTextLabel.text = core.available
                    ? (core.running ? @"运行中 · 流量经本机回环" : @"订阅、测速、切节点")
                    : @"此构建未包含核心";
                self.coreSwitch = [self switchInCell:cell on:settings.coreEnabled
                                              action:@selector(coreChanged:)];
                self.coreSwitch.enabled = core.available;
            } else if (indexPath.row == 1) {
                cell.textLabel.text = @"订阅地址";
                cell.detailTextLabel.text = settings.coreSubscriptionURL.length
                    ? settings.coreSubscriptionURL : @"点按输入订阅链接";
                cell.detailTextLabel.numberOfLines = 1;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else if (indexPath.row == 2) {
                cell.textLabel.text = @"更新订阅";
                cell.textLabel.textColor = [UIColor systemBlueColor];
                cell.detailTextLabel.text = core.nodes.count
                    ? [NSString stringWithFormat:@"%lu 个节点", (unsigned long)core.nodes.count]
                    : @"尚未导入";
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else if (indexPath.row == 3) {
                cell.textLabel.text = @"本地节点";
                cell.textLabel.textColor = [UIColor systemBlueColor];
                NSUInteger localCount = [self localNodeCount];
                cell.detailTextLabel.text = localCount > 0
                    ? [NSString stringWithFormat:@"%lu 个本地节点（与订阅分开）", (unsigned long)localCount]
                    : @"尚未导入";
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else {
                cell.textLabel.text = @"节点";
                cell.detailTextLabel.text = core.selectedNode.length
                    ? core.selectedNode : @"未选择";
                cell.detailTextLabel.numberOfLines = 1;
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            }
            break;
        }
        case KHSectionManualToggle: {
            cell.textLabel.text = @"手动代理（备用）";
            KHProxyProfile *manual = settings.activeProfile;
            cell.detailTextLabel.text = self.manualExpanded
                ? @"点按收起"
                : ([manual isValid]
                       ? [NSString stringWithFormat:@"%@ · %@", manual.typeName, [manual displayAddress]]
                       : @"直连手填 SOCKS5/HTTP");
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            break;
        }
        case KHSectionType: {
            NSArray *names = @[@"SOCKS5", @"HTTP", @"HTTPS"];
            cell.textLabel.text = names[indexPath.row];
            cell.accessoryType = (active.type == (KHProxyType)indexPath.row)
                ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            break;
        }
        case KHSectionConnection: {
            if (indexPath.row == 0) {
                [self addTextFieldToCell:cell placeholder:@"服务器" text:active.host
                            keyboardType:UIKeyboardTypeURL secure:NO
                                  assign:^(UITextField *f) { weakSelf.serverField = f; }];
            } else {
                NSString *portText = active.port > 0
                    ? [NSString stringWithFormat:@"%ld", (long)active.port] : @"";
                [self addTextFieldToCell:cell placeholder:@"端口" text:portText
                            keyboardType:UIKeyboardTypeNumberPad secure:NO
                                  assign:^(UITextField *f) { weakSelf.portField = f; }];
            }
            break;
        }
        case KHSectionAuth: {
            if (indexPath.row == 0) {
                [self addTextFieldToCell:cell placeholder:@"用户名" text:active.username
                            keyboardType:UIKeyboardTypeDefault secure:NO
                                  assign:^(UITextField *f) { weakSelf.userField = f; }];
            } else {
                [self addTextFieldToCell:cell placeholder:@"密码" text:active.password
                            keyboardType:UIKeyboardTypeDefault secure:YES
                                  assign:^(UITextField *f) { weakSelf.passField = f; }];
            }
            break;
        }
        case KHSectionStored: {
            NSInteger count = (NSInteger)settings.profiles.count;
            NSInteger addRow = 0;
            NSInteger shareRow = count + 1;
            if (indexPath.row == addRow) {
                cell.textLabel.text = @"添加代理";
                cell.textLabel.textColor = [UIColor systemBlueColor];
                cell.imageView.image = [UIImage systemImageNamed:@"plus"];
                cell.imageView.tintColor = [UIColor systemBlueColor];
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else if (indexPath.row == shareRow) {
                cell.textLabel.text = @"分享代理列表";
                cell.textLabel.textColor = [UIColor systemBlueColor];
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else {
                NSInteger index = indexPath.row - 1;
                if (index >= 0 && index < count) {
                    [self configureStoredCell:cell profile:settings.profiles[index] index:index];
                }
            }
            break;
        }
        case KHSectionAdvanced: {
            if (indexPath.row == 0) {
                cell.textLabel.text = @"低级 Socket 重定向";
                cell.detailTextLabel.text = @"SOCKS5 建议开启 · 接管 Cronet / 视频流";
                self.socketSwitch = [self switchInCell:cell on:settings.socketHookEnabled
                                                action:@selector(socketChanged:)];
            } else if (indexPath.row == 1) {
                cell.textLabel.text = @"阻断 QUIC (UDP/443)";
                cell.detailTextLabel.text = @"独立于低级重定向生效";
                self.quicSwitch = [self switchInCell:cell on:settings.blockQUIC
                                              action:@selector(quicChanged:)];
            } else {
                cell.textLabel.text = @"视频代理转发（实验）";
                cell.detailTextLabel.text = @"只开这一项即可 · 本地环回服务 · 仅视频 CDN";
                self.videoSwitch = [self switchInCell:cell on:settings.videoRelayEnabled
                                               action:@selector(videoChanged:)];
            }
            break;
        }
        case KHSectionDiagnostics: {
            if (indexPath.row == 0) {
                cell.textLabel.text = @"详细日志";
                cell.detailTextLabel.text = @"记录每条 connect 的细节";
                self.verboseSwitch = [self switchInCell:cell on:settings.verboseLogging
                                                 action:@selector(verboseChanged:)];
            } else if (indexPath.row == 1) {
                cell.textLabel.text = @"连接统计";
                cell.detailTextLabel.text = KHLogDiagnosticsSummary();
                cell.detailTextLabel.numberOfLines = 2;
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else {
                cell.textLabel.text = @"查看运行日志";
                cell.textLabel.textColor = [UIColor systemBlueColor];
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            }
            break;
        }
        case KHSectionVersion: {
            cell.textLabel.text = [NSString stringWithFormat:@"Keyhole v%@", KHFullVersionString()];
            cell.textLabel.textAlignment = NSTextAlignmentCenter;
            cell.textLabel.font = [UIFont monospacedSystemFontOfSize:13.0
                                                              weight:UIFontWeightMedium];
            cell.textLabel.textColor = [UIColor secondaryLabelColor];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.accessoryType = UITableViewCellAccessoryNone;
            break;
        }
        case KHSectionCount:
            break;
    }
}

#pragma mark - UITableViewDataSource / Delegate

/** Sections that actually exist right now. Hidden groups are omitted from the
 *  list instead of being returned as 0-row sections — an inset-grouped table
 *  still reserves vertical space for an empty section, which produced a big
 *  blank gap between 内置核心 and 高级. */
- (NSArray<NSNumber *> *)visibleSections {
    NSMutableArray<NSNumber *> *list = [NSMutableArray array];
    [list addObject:@(KHSectionMaster)];
    [list addObject:@(KHSectionCore)];
    if (![KHSettings shared].coreEnabled) {
        [list addObject:@(KHSectionManualToggle)];
        if (self.manualExpanded) {
            [list addObject:@(KHSectionType)];
            [list addObject:@(KHSectionConnection)];
            [list addObject:@(KHSectionAuth)];
            [list addObject:@(KHSectionStored)];
        }
    }
    // 高级三开关（低级 Socket 重定向 / 阻断 QUIC / 视频代理转发）已改为内部
    // 自动常开，不再展示给用户。
    [list addObject:@(KHSectionDiagnostics)];
    [list addObject:@(KHSectionVersion)];
    return list;
}

/** Table section index -> logical KHSection. */
- (KHSection)logicalSectionFor:(NSInteger)section {
    NSArray<NSNumber *> *list = [self visibleSections];
    if (section < 0 || section >= (NSInteger)list.count) return KHSectionCount;
    return (KHSection)list[(NSUInteger)section].integerValue;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return (NSInteger)[self visibleSections].count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch ([self logicalSectionFor:section]) {
        case KHSectionMaster:       return 1;
        case KHSectionCore:         return 5;
        case KHSectionManualToggle: return 1;
        case KHSectionType:         return 3;
        case KHSectionConnection:   return 2;
        case KHSectionAuth:         return 2;
        case KHSectionStored:       return (NSInteger)[KHSettings shared].profiles.count + 2;
        case KHSectionAdvanced:     return 3;
        case KHSectionDiagnostics:  return 3;
        case KHSectionVersion:      return 1;
        case KHSectionCount:        return 0;
    }
    return 0;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    // The table is tiny (< 20 rows); fresh cells avoid any reuse-state bugs.
    KHSection logical = [self logicalSectionFor:indexPath.section];
    BOOL needsSubtitle = (logical == KHSectionCore ||
                          logical == KHSectionManualToggle ||
                          logical == KHSectionAdvanced ||
                          logical == KHSectionDiagnostics);
    UITableViewCell *cell = [[UITableViewCell alloc]
                             initWithStyle:needsSubtitle ? UITableViewCellStyleSubtitle
                                                         : UITableViewCellStyleDefault
                             reuseIdentifier:[NSUUID UUID].UUIDString];
    NSIndexPath *mapped = [NSIndexPath indexPathForRow:indexPath.row inSection:logical];
    [self configureCell:cell atIndexPath:mapped];
    return cell;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch ([self logicalSectionFor:section]) {
        case KHSectionCore:        return @"内置核心";
        case KHSectionType:        return @"代理类型";
        case KHSectionConnection:  return @"连接信息";
        case KHSectionAuth:        return @"认证信息（可选）";
        case KHSectionStored:      return @"已存代理";
        case KHSectionAdvanced:    return @"高级";
        case KHSectionDiagnostics: return @"诊断";
        default:                    return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch ([self logicalSectionFor:section]) {
        case KHSectionCore:
            return @"打开后，由内嵌的 sing-box 核心接管流量：核心在本机 127.0.0.1 起 mixed(SOCKS5/HTTP) 入口，节点来自订阅，选节点与测速走 Clash API。此时上方「代理类型 / 连接信息」的手动配置不再生效。";
        case KHSectionMaster:
            return @"代理设置仅对当前应用生效，双指长按可随时重新打开此面板。";
        case KHSectionAdvanced:
            return @"低级 Socket 重定向：接管 TCP（含 Cronet/视频流），交给当前代理。\n阻断 QUIC：拦 UDP/443，促使回退 TCP。\n视频代理转发：视频 CDN 改写走本机环回转发（AVPlayer 不认代理字典，只开这一项也能播）。";
        case KHSectionDiagnostics:
            return @"日志同时输出到设备控制台（过滤 [Keyhole]）。";
        default:
            return nil;
    }
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    [self syncFieldsToProfile];
    KHSettings *settings = [KHSettings shared];
    KHSection section = [self logicalSectionFor:indexPath.section];

    if (section == KHSectionManualToggle) {
        self.manualExpanded = !self.manualExpanded;
        [self.tableView reloadData];
        return;
    }

    if (section == KHSectionCore) {
        if (indexPath.row == 1) {
            [self promptCoreSubscriptionURL];
        } else if (indexPath.row == 2) {
            [self refreshCoreSubscription];
        } else if (indexPath.row == 3) {
            KHLocalNodesViewController *vc = [[KHLocalNodesViewController alloc] init];
            [self.navigationController pushViewController:vc animated:YES];
        } else if (indexPath.row == 4) {
            KHNodeListViewController *vc = [[KHNodeListViewController alloc] init];
            [self.navigationController pushViewController:vc animated:YES];
        }
        return;
    }

    if (section == KHSectionType) {
        settings.activeProfile.type = (KHProxyType)indexPath.row;
        [settings publish];
        [self refreshStatuses];
        return;
    }

    if (section == KHSectionStored) {
        NSInteger count = (NSInteger)settings.profiles.count;
        NSInteger addRow = 0;
        NSInteger shareRow = count + 1;
        if (indexPath.row == addRow) {
            [settings addProfile:[KHProxyProfile blank]];   // publishes
            [self refreshStatuses];
            dispatch_async(dispatch_get_main_queue(), ^{ [self.serverField becomeFirstResponder]; });
        } else if (indexPath.row == shareRow) {
            [self shareProxyListFromCell:[tableView cellForRowAtIndexPath:indexPath]];
        } else {
            NSInteger index = indexPath.row - 1;
            if (index >= 0 && index < count) {
                settings.activeIndex = index;
                [settings publish];
                [self refreshStatuses];
            }
        }
        return;
    }

    if (section == KHSectionDiagnostics) {
        if (indexPath.row == 1) {
            [UIPasteboard generalPasteboard].string = KHLogDiagnosticsReport();
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已复制"
                                                                          message:@"诊断摘要已复制到剪贴板"
                                                                   preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        } else if (indexPath.row == 2) {
            KHLogViewController *logVC = [[KHLogViewController alloc] init];
            [self.navigationController pushViewController:logVC animated:YES];
        }
    }
}

#pragma mark - Actions

- (void)textDidChange:(UITextField *)field {
    [self syncFieldsToProfile];
    [self updateSaveButton];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

- (void)masterChanged:(UISwitch *)control {
    KHSettings *settings = [KHSettings shared];
    settings.enabled = control.on;
    [settings save];      // persist + publish the runtime snapshot at once
    [self updateSaveButton];
}

- (void)socketChanged:(UISwitch *)control {
    KHSettings *settings = [KHSettings shared];
    settings.socketHookEnabled = control.on;
    [settings publish];
}

- (void)quicChanged:(UISwitch *)control {
    KHSettings *settings = [KHSettings shared];
    settings.blockQUIC = control.on;
    [settings publish];
}

- (void)videoChanged:(UISwitch *)control {
    KHSettings *settings = [KHSettings shared];
    settings.videoRelayEnabled = control.on;
    [settings publish];
    // Installing is idempotent (dispatch_once). Enabling at runtime must hook
    // AVFoundation now, otherwise the switch would only take effect on the
    // next launch — the app has already linked the framework by this point.
    if (control.on) KHAVRelayInstall();
}

- (void)verboseChanged:(UISwitch *)control {
    KHSettings *settings = [KHSettings shared];
    settings.verboseLogging = control.on;
    [settings publish];   // also flips KHLogSetVerbose
}

- (void)coreChanged:(UISwitch *)control {
    KHSettings *settings = [KHSettings shared];
    settings.coreEnabled = control.on;
    [settings save];
    [self updateSaveButton];
    if (control.on) {
        [[KHCore shared] startWithCompletion:^(NSError * _Nullable error) {
            if (error) {
                UIAlertController *alert =
                    [UIAlertController alertControllerWithTitle:@"核心启动失败"
                                                        message:error.localizedDescription
                                                 preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                                          style:UIAlertActionStyleDefault
                                                        handler:nil]];
                [self presentViewController:alert animated:YES completion:nil];
            }
            [self.tableView reloadData];
            [self refreshStatuses];
        }];
    } else {
        [[KHCore shared] stop];
        [self.tableView reloadData];
    }
    [self.tableView reloadData];
}

- (void)promptCoreSubscriptionURL {
    KHSettings *settings = [KHSettings shared];
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"订阅地址"
                                            message:nil
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = settings.coreSubscriptionURL;
        field.placeholder = @"https://...";
        field.keyboardType = UIKeyboardTypeURL;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *action) {
        NSString *url = alert.textFields.firstObject.text ?: @"";
        settings.coreSubscriptionURL =
            [url stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        [settings save];
        [self.tableView reloadData];
        if (settings.coreSubscriptionURL.length) [self refreshCoreSubscription];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSUInteger)localNodeCount {
    NSString *json = [KHSettings shared].coreLocalNodesJSON ?: @"";
    if (!json.length) return 0;
    NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
    id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    return [parsed isKindOfClass:[NSArray class]] ? [(NSArray *)parsed count] : 0;
}

- (void)refreshCoreSubscription {
    KHSettings *settings = [KHSettings shared];
    if (!settings.coreSubscriptionURL.length) {
        [self promptCoreSubscriptionURL];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [[KHCore shared] importSubscriptionFromURL:settings.coreSubscriptionURL
                                     completion:^(NSError * _Nullable error, NSUInteger count) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        NSString *title = error ? @"订阅更新失败" : @"订阅已更新";
        NSString *message = error
            ? error.localizedDescription
            : [NSString stringWithFormat:@"已导入 %lu 个节点", (unsigned long)count];
        UIAlertController *alert =
            [UIAlertController alertControllerWithTitle:title
                                                message:message
                                         preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                                  style:UIAlertActionStyleDefault
                                                handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        [self.tableView reloadData];
        [self refreshStatuses];
    }];
}

- (void)infoTapped:(UIButton *)sender {
    NSInteger index = sender.tag;
    KHSettings *settings = [KHSettings shared];
    if (index >= (NSInteger)settings.profiles.count) return;
    KHProxyProfile *profile = settings.profiles[index];

    NSString *message = [NSString stringWithFormat:
        @"%@\n服务器：%@\n端口：%ld\n认证：%@",
        profile.typeName, profile.host, (long)profile.port,
        profile.username.length ? profile.username : @"无"];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:[profile displayAddress]
                                                                  message:message
                                                           preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"复制代理地址" style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *action) {
        [UIPasteboard generalPasteboard].string = [NSString stringWithFormat:@"%@://%@",
                                                    [profile.typeName lowercaseString],
                                                    [profile displayAddress]];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除此代理" style:UIAlertActionStyleDestructive
                                             handler:^(UIAlertAction *action) {
        [[KHSettings shared] removeProfileAtIndex:index];  // publishes
        [self refreshStatuses];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    KHSafePresentActionSheet(self, sheet, sender, nil);
}

- (void)shareProxyListFromCell:(UITableViewCell *)cell {
    NSMutableArray *lines = [NSMutableArray array];
    for (KHProxyProfile *profile in [KHSettings shared].profiles) {
        [lines addObject:[NSString stringWithFormat:@"%@ %@", profile.typeName, [profile displayAddress]]];
    }
    UIActivityViewController *activity =
        [[UIActivityViewController alloc] initWithActivityItems:@[[lines componentsJoinedByString:@"\n"]]
                                        applicationActivities:nil];
    UIPopoverPresentationController *popover = activity.popoverPresentationController;
    if (popover) {
        UIView *source = (cell && cell.window) ? cell : self.view;
        popover.sourceView = source;
        popover.sourceRect = (source == cell)
            ? cell.bounds
            : CGRectMake(source.bounds.size.width / 2.0, source.bounds.size.height / 2.0, 1, 1);
    }
    [self presentViewController:activity animated:YES completion:nil];
}

- (void)saveTapped {
    [self.view endEditing:YES];
    [self syncFieldsToProfile];
    KHSettings *settings = [KHSettings shared];
    KHProxyProfile *profile = settings.activeProfile;

    if (![profile isValid] && !settings.coreEnabled) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"配置不完整"
                                                                      message:@"请填写有效的服务器地址和端口（1–65535）。"
                                                               preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    [settings save];   // persists + publishes the runtime snapshot
    KHLogWrite(KHLogLevelInfo, @"panel", @"保存配置: 代理 %@ -> %@ %@",
                settings.enabled ? @"ON" : @"OFF", profile.typeName, [profile displayAddress]);

    // NSURLSession copies its proxy dictionary at creation time. Changing
    // type / host / port cannot retroactively update sessions the app already
    // holds, which looks like "the proxy stopped working until I restarted".
    // Explain it instead of leaving the user guessing.
    if (KHConfigChangedOnLastPublish() && !settings.socketHookEnabled) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"配置已更新"
            message:@"已建立的 NSURLSession 会继续沿用创建时的代理设置，切换代理类型 / 地址后不会即时生效。\n\n请重启应用（停用再启用插件）让会话重建；或开启「低级 Socket 重定向」——该层每次连接都读取最新配置，可即时生效。"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [KHProxyPanel dismiss];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    [KHProxyPanel dismiss];
}

- (void)closeTapped {
    [[KHSettings shared] reload]; // discard unsaved edits + republish
    [KHProxyPanel dismiss];
}

@end

#pragma mark - KHProxyPanel (window management)

@implementation KHProxyPanel

+ (void)present {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self present]; });
        return;
    }
    if (g_panelWindow) {
        KHLogDebug(@"panel already visible");
        return;
    }

    UIWindowScene *scene = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *candidate in [UIApplication sharedApplication].connectedScenes) {
            if (candidate.activationState == UISceneActivationStateForegroundActive &&
                [candidate isKindOfClass:[UIWindowScene class]]) {
                scene = (UIWindowScene *)candidate;
                break;
            }
        }
    }

    UIWindow *window;
    if (scene) {
        window = [[UIWindow alloc] initWithWindowScene:scene];
    } else {
        window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    }
    window.frame = [UIScreen mainScreen].bounds;
    window.windowLevel = UIWindowLevelAlert + 100.0;
    window.backgroundColor = [UIColor clearColor];

    KHProxyPanelViewController *controller = [[KHProxyPanelViewController alloc] init];
    UINavigationController *navigation =
        [[UINavigationController alloc] initWithRootViewController:controller];
    window.rootViewController = navigation;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    g_previousKeyWindow = [UIApplication sharedApplication].keyWindow;
#pragma clang diagnostic pop
    // Mark the window before it becomes key/visible so the gesture hook's
    // window observer can tell it apart from host windows and skip it.
    g_panelWindow = window;
    [window makeKeyAndVisible];
    KHLogWrite(KHLogLevelInfo, @"panel", @"设置面板已打开 (v%@)", KHFullVersionString());
}

+ (BOOL)isPanelWindow:(UIWindow *)window {
    return window != nil && window == g_panelWindow;
}

+ (void)dismiss {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self dismiss]; });
        return;
    }
    UIWindow *window = g_panelWindow;
    g_panelWindow = nil;
    if (!window) return;

    window.hidden = YES;
    // Restore the host app as key window without triggering our gesture hook
    // again (it is idempotent, guarded by an associated-object marker).
    UIWindow *previous = g_previousKeyWindow;
    if (previous && !previous.hidden) [previous makeKeyAndVisible];
    KHLogWrite(KHLogLevelInfo, @"panel", @"设置面板已关闭");
}

@end
