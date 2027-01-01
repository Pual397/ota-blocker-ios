#import "ViewController.h"
#import "RootSpawn.h"
#import "UpdateController.h"

@interface ViewController ()

@property (nonatomic, strong) UIView *statusCard;
@property (nonatomic, strong) UIView *statusDot;
@property (nonatomic, strong) UILabel *statusTitleLabel;
@property (nonatomic, strong) UILabel *statusDetailLabel;
@property (nonatomic, strong) UILabel *serverStatusLabel;
@property (nonatomic, strong) UILabel *serverSummaryLabel;
@property (nonatomic, copy) NSString *serverSummaryBaseText;
@property (nonatomic, assign) BOOL serverDetailsExpanded;
@property (nonatomic, strong) UIButton *disableButton;
@property (nonatomic, strong) UIButton *restoreButton;
@property (nonatomic, strong) UITextView *logTextView;
@property (nonatomic, strong) UIButton *copyLogButton;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;

@end

@implementation ViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"OTA Blocker";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];

    UIImage *trashIcon = [UIImage systemImageNamed:@"trash"];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithImage:trashIcon
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(onClearUpdateInfoTapped)];
    self.navigationItem.leftBarButtonItem.accessibilityLabel = @"清除已查询的系统更新信息";

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                             target:self
                             action:@selector(refreshStatus)];

    [self setupUI];
    [self refreshStatus];
}

- (void)setupUI {
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;

    // Status Card
    self.statusCard = [[UIView alloc] init];
    self.statusCard.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusCard.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    self.statusCard.layer.cornerRadius = 16.0;
    [self.view addSubview:self.statusCard];

    self.statusDot = [[UIView alloc] init];
    self.statusDot.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusDot.layer.cornerRadius = 7.0;
    self.statusDot.backgroundColor = [UIColor systemGrayColor];
    [self.statusCard addSubview:self.statusDot];

    self.statusTitleLabel = [[UILabel alloc] init];
    self.statusTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusTitleLabel.font = [UIFont systemFontOfSize:20.0 weight:UIFontWeightSemibold];
    self.statusTitleLabel.textColor = [UIColor labelColor];
    self.statusTitleLabel.text = @"正在检测状态...";
    [self.statusCard addSubview:self.statusTitleLabel];

    self.statusDetailLabel = [[UILabel alloc] init];
    self.statusDetailLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusDetailLabel.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightRegular];
    self.statusDetailLabel.textColor = [UIColor secondaryLabelColor];
    self.statusDetailLabel.numberOfLines = 0;
    [self.statusCard addSubview:self.statusDetailLabel];

    UIView *divider = [[UIView alloc] init];
    divider.translatesAutoresizingMaskIntoConstraints = NO;
    divider.backgroundColor = [UIColor separatorColor];
    [self.statusCard addSubview:divider];

    UIStackView *serverStack = [[UIStackView alloc] init];
    serverStack.translatesAutoresizingMaskIntoConstraints = NO;
    serverStack.axis = UILayoutConstraintAxisVertical;
    serverStack.spacing = 6.0;
    [self.statusCard addSubview:serverStack];

    self.serverSummaryBaseText = @"更新服务器连通性：正在检测...";
    self.serverDetailsExpanded = NO;

    self.serverSummaryLabel = [[UILabel alloc] init];
    self.serverSummaryLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.serverSummaryLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    self.serverSummaryLabel.textColor = [UIColor secondaryLabelColor];
    self.serverSummaryLabel.numberOfLines = 0;
    self.serverSummaryLabel.userInteractionEnabled = YES;
    self.serverSummaryLabel.text = [NSString stringWithFormat:@"%@ ▸", self.serverSummaryBaseText];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleServerDetails)];
    [self.serverSummaryLabel addGestureRecognizer:tap];
    [serverStack addArrangedSubview:self.serverSummaryLabel];

    self.serverStatusLabel = [[UILabel alloc] init];
    self.serverStatusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.serverStatusLabel.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightRegular];
    self.serverStatusLabel.textColor = [UIColor secondaryLabelColor];
    self.serverStatusLabel.numberOfLines = 0;
    self.serverStatusLabel.text = @"mesu.apple.com: 检测中...\ngdmf.apple.com: 检测中...";
    self.serverStatusLabel.hidden = YES;
    [serverStack addArrangedSubview:self.serverStatusLabel];

    // Disable Button
    self.disableButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.disableButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.disableButton setTitle:@"禁止系统更新" forState:UIControlStateNormal];
    self.disableButton.titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
    [self.disableButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.disableButton.backgroundColor = [UIColor systemRedColor];
    self.disableButton.layer.cornerRadius = 14.0;
    [self.disableButton addTarget:self action:@selector(onDisableTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.disableButton];

    // Restore Button
    self.restoreButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.restoreButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.restoreButton setTitle:@"恢复系统更新" forState:UIControlStateNormal];
    self.restoreButton.titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
    [self.restoreButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.restoreButton.backgroundColor = [UIColor systemBlueColor];
    self.restoreButton.layer.cornerRadius = 14.0;
    [self.restoreButton addTarget:self action:@selector(onRestoreTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.restoreButton];

    // Spinner
    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.spinner.hidesWhenStopped = YES;
    [self.view addSubview:self.spinner];

    // Log Output
    UILabel *logHeader = [[UILabel alloc] init];
    logHeader.translatesAutoresizingMaskIntoConstraints = NO;
    logHeader.text = @"执行日志";
    logHeader.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    logHeader.textColor = [UIColor secondaryLabelColor];
    [self.view addSubview:logHeader];

    self.copyLogButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.copyLogButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.copyLogButton setImage:[UIImage systemImageNamed:@"doc.on.doc"] forState:UIControlStateNormal];
    [self.copyLogButton setTitle:@" 复制" forState:UIControlStateNormal];
    self.copyLogButton.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    self.copyLogButton.tintColor = [UIColor systemBlueColor];
    [self.copyLogButton addTarget:self action:@selector(onCopyLogTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.copyLogButton];

    self.logTextView = [[UITextView alloc] init];
    self.logTextView.translatesAutoresizingMaskIntoConstraints = NO;
    self.logTextView.editable = NO;
    self.logTextView.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    self.logTextView.textColor = [UIColor labelColor];
    self.logTextView.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightRegular];
    self.logTextView.layer.cornerRadius = 12.0;
    self.logTextView.textContainerInset = UIEdgeInsetsMake(12, 12, 12, 12);
    self.logTextView.text = @"就绪。请点击上方按钮禁止或恢复系统更新。";
    [self.view addSubview:self.logTextView];

    [NSLayoutConstraint activateConstraints:@[
        [self.statusCard.topAnchor constraintEqualToAnchor:safe.topAnchor constant:20.0],
        [self.statusCard.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20.0],
        [self.statusCard.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20.0],

        [self.statusDot.leadingAnchor constraintEqualToAnchor:self.statusCard.leadingAnchor constant:16.0],
        [self.statusDot.centerYAnchor constraintEqualToAnchor:self.statusTitleLabel.centerYAnchor],
        [self.statusDot.widthAnchor constraintEqualToConstant:14.0],
        [self.statusDot.heightAnchor constraintEqualToConstant:14.0],

        [self.statusTitleLabel.topAnchor constraintEqualToAnchor:self.statusCard.topAnchor constant:18.0],
        [self.statusTitleLabel.leadingAnchor constraintEqualToAnchor:self.statusDot.trailingAnchor constant:10.0],
        [self.statusTitleLabel.trailingAnchor constraintEqualToAnchor:self.statusCard.trailingAnchor constant:-16.0],

        [self.statusDetailLabel.topAnchor constraintEqualToAnchor:self.statusTitleLabel.bottomAnchor constant:8.0],
        [self.statusDetailLabel.leadingAnchor constraintEqualToAnchor:self.statusCard.leadingAnchor constant:16.0],
        [self.statusDetailLabel.trailingAnchor constraintEqualToAnchor:self.statusCard.trailingAnchor constant:-16.0],

        [divider.topAnchor constraintEqualToAnchor:self.statusDetailLabel.bottomAnchor constant:12.0],
        [divider.leadingAnchor constraintEqualToAnchor:self.statusCard.leadingAnchor constant:16.0],
        [divider.trailingAnchor constraintEqualToAnchor:self.statusCard.trailingAnchor constant:-16.0],
        [divider.heightAnchor constraintEqualToConstant:0.5],

        [serverStack.topAnchor constraintEqualToAnchor:divider.bottomAnchor constant:10.0],
        [serverStack.leadingAnchor constraintEqualToAnchor:self.statusCard.leadingAnchor constant:16.0],
        [serverStack.trailingAnchor constraintEqualToAnchor:self.statusCard.trailingAnchor constant:-16.0],
        [serverStack.bottomAnchor constraintEqualToAnchor:self.statusCard.bottomAnchor constant:-16.0],

        [self.disableButton.topAnchor constraintEqualToAnchor:self.statusCard.bottomAnchor constant:20.0],
        [self.disableButton.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20.0],
        [self.disableButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20.0],
        [self.disableButton.heightAnchor constraintEqualToConstant:52.0],

        [self.restoreButton.topAnchor constraintEqualToAnchor:self.disableButton.bottomAnchor constant:12.0],
        [self.restoreButton.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20.0],
        [self.restoreButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20.0],
        [self.restoreButton.heightAnchor constraintEqualToConstant:52.0],

        [logHeader.topAnchor constraintEqualToAnchor:self.restoreButton.bottomAnchor constant:24.0],
        [logHeader.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24.0],

        [self.copyLogButton.centerYAnchor constraintEqualToAnchor:logHeader.centerYAnchor],
        [self.copyLogButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24.0],

        [self.spinner.centerYAnchor constraintEqualToAnchor:logHeader.centerYAnchor],
        [self.spinner.trailingAnchor constraintEqualToAnchor:self.copyLogButton.leadingAnchor constant:-10.0],

        [self.logTextView.topAnchor constraintEqualToAnchor:logHeader.bottomAnchor constant:8.0],
        [self.logTextView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20.0],
        [self.logTextView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20.0],
        [self.logTextView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-20.0],
    ]];
}

- (void)refreshStatus {
    NSString *detail = nil;
    OTAUpdateState state = [UpdateController currentUpdateState:&detail];
    switch (state) {
        case OTAUpdateStateDisabled:
            self.statusDot.backgroundColor = [UIColor systemGreenColor];
            self.statusTitleLabel.text = @"已禁止系统更新";
            break;
        case OTAUpdateStateEnabled:
            self.statusDot.backgroundColor = [UIColor systemOrangeColor];
            self.statusTitleLabel.text = @"未禁止系统更新";
            break;
        default:
            self.statusDot.backgroundColor = [UIColor systemGrayColor];
            self.statusTitleLabel.text = @"状态未知";
            break;
    }
    self.statusDetailLabel.text = [NSString stringWithFormat:@"路径: /var/MobileSoftwareUpdate/MobileAsset/AssetsV2\n%@", detail ?: @""];
    [self refreshServerConnectivity];
}

- (void)updateServerSummaryDisplay {
    NSString *arrow = self.serverDetailsExpanded ? @"▾" : @"▸";
    self.serverSummaryLabel.text = [NSString stringWithFormat:@"%@ %@", self.serverSummaryBaseText ?: @"", arrow];
}

- (void)toggleServerDetails {
    self.serverDetailsExpanded = !self.serverDetailsExpanded;
    [self updateServerSummaryDisplay];
    [UIView animateWithDuration:0.2 animations:^{
        self.serverStatusLabel.hidden = !self.serverDetailsExpanded;
        [self.view layoutIfNeeded];
    }];
}

- (void)refreshServerConnectivity {
    self.serverSummaryBaseText = @"更新服务器连通性：正在检测...";
    self.serverSummaryLabel.textColor = [UIColor secondaryLabelColor];
    [self updateServerSummaryDisplay];
    self.serverStatusLabel.text = @"mesu.apple.com: 检测中...\ngdmf.apple.com: 检测中...";

    __weak typeof(self) weakSelf = self;
    [UpdateController checkUpdateServersWithCompletion:^(NSString *mesuStatus, BOOL mesuBlocked, NSString *gdmfStatus, BOOL gdmfBlocked) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;

        strongSelf.serverStatusLabel.text = [NSString stringWithFormat:@"mesu.apple.com: %@\ngdmf.apple.com: %@", mesuStatus, gdmfStatus];
        if (mesuBlocked && gdmfBlocked) {
            strongSelf.serverSummaryBaseText = @"提示：设备已屏蔽更新服务器链接";
            strongSelf.serverSummaryLabel.textColor = [UIColor systemGreenColor];
        } else if (mesuBlocked || gdmfBlocked) {
            strongSelf.serverSummaryBaseText = @"提示：仅部分更新服务器已屏蔽";
            strongSelf.serverSummaryLabel.textColor = [UIColor systemOrangeColor];
        } else {
            strongSelf.serverSummaryBaseText = @"提示：未屏蔽更新服务器链接（可直连）";
            strongSelf.serverSummaryLabel.textColor = [UIColor systemOrangeColor];
        }
        [strongSelf updateServerSummaryDisplay];
    }];
}

- (void)setBusy:(BOOL)busy {
    self.disableButton.enabled = !busy;
    self.restoreButton.enabled = !busy;
    self.navigationItem.leftBarButtonItem.enabled = !busy;
    self.navigationItem.rightBarButtonItem.enabled = !busy;
    self.disableButton.alpha = busy ? 0.5 : 1.0;
    self.restoreButton.alpha = busy ? 0.5 : 1.0;
    if (busy) {
        [self.spinner startAnimating];
    } else {
        [self.spinner stopAnimating];
    }
}

- (void)runRootAction:(NSString *)action title:(NSString *)title {
    [self setBusy:YES];
    self.logTextView.text = [NSString stringWithFormat:@"正在执行: %@...\n", title];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *stdOut = nil;
        NSString *stdErr = nil;
        int rc = spawnSelfAsRoot(@[@"--root-action", action], &stdOut, &stdErr);

        NSMutableString *output = [NSMutableString string];
        if (stdOut.length > 0) {
            [output appendString:stdOut];
        }
        if (stdErr.length > 0) {
            if (output.length > 0) [output appendString:@"\n"];
            [output appendString:stdErr];
        }
        if (output.length == 0) {
            [output appendFormat:@"退出码: %d", rc];
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBusy:NO];
            self.logTextView.text = output;
            [self refreshStatus];

            NSString *alertTitle = (rc == 0) ? @"操作成功" : @"操作失败";
            NSString *alertMsg = (rc == 0)
                ? [NSString stringWithFormat:@"%@已完成。", title]
                : [NSString stringWithFormat:@"%@失败 (退出码 %d)，请查看下方日志。", title, rc];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:alertTitle
                                                                           message:alertMsg
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        });
    });
}

- (void)onDisableTapped {
    [self runRootAction:@"disable" title:@"禁止系统更新"];
}

- (void)onRestoreTapped {
    [self runRootAction:@"restore" title:@"恢复系统更新"];
}

- (void)onCopyLogTapped {
    NSString *text = self.logTextView.text ?: @"";
    [UIPasteboard generalPasteboard].string = text;

    [self.copyLogButton setImage:[UIImage systemImageNamed:@"checkmark"] forState:UIControlStateNormal];
    [self.copyLogButton setTitle:@" 已复制" forState:UIControlStateNormal];
    self.copyLogButton.tintColor = [UIColor systemGreenColor];

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf.copyLogButton setImage:[UIImage systemImageNamed:@"doc.on.doc"] forState:UIControlStateNormal];
        [strongSelf.copyLogButton setTitle:@" 复制" forState:UIControlStateNormal];
        strongSelf.copyLogButton.tintColor = [UIColor systemBlueColor];
    });
}

- (void)onClearUpdateInfoTapped {
    UIAlertController *confirm = [UIAlertController
        alertControllerWithTitle:@"清除系统更新信息"
                         message:@"将清除「设置 → 通用 → 软件更新」已查询到的新系统信息、更新缓存、红点提示，以及设置首页 iCloud 下方的“更新到...”横幅提示。\n\n• 自动更新开关将保持全部关闭\n• 若当前已禁止更新，清理后将自动保持禁止状态\n• 执行期间会自动关闭「设置」应用"
                  preferredStyle:UIAlertControllerStyleAlert];

    [confirm addAction:[UIAlertAction actionWithTitle:@"取消"
                                                style:UIAlertActionStyleCancel
                                              handler:nil]];
    __weak typeof(self) weakSelf = self;
    [confirm addAction:[UIAlertAction actionWithTitle:@"确认清除"
                                                style:UIAlertActionStyleDestructive
                                              handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf runRootAction:@"clear-cache" title:@"清除系统更新信息"];
    }]];
    [self presentViewController:confirm animated:YES completion:nil];
}

@end
