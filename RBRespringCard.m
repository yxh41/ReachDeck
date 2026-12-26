#import "RBRespringCard.h"
#import "RBTheme.h"

#import <fcntl.h>
#import <signal.h>
#import <spawn.h>
#import <sys/wait.h>
#import <unistd.h>

extern char **environ;

// Tags in the container's hitTest whitelist (0x52444257..0x52444259).
static NSInteger const kRBRRootTag = 0x52444257;
static NSInteger const kRBRRespringTag = 0x52444258;
static NSInteger const kRBRHardTag = 0x52444259;
static NSTimeInterval const kRBRConfirmWindow = 3.0;

// Run a command with stdout/stderr silenced; returns YES only on exit status 0.
// The card runs inside SpringBoard, whose sandbox may refuse spawning helpers;
// pass environ explicitly (roothide's /var/jb/usr/bin/* needs a real envp).
static BOOL RBRRunCommand(const char *const argv[]) {
    posix_spawn_file_actions_t fa;
    if (posix_spawn_file_actions_init(&fa) != 0) return NO;
    posix_spawn_file_actions_addopen(&fa, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    pid_t pid = 0;
    int rc = posix_spawn(&pid, argv[0], &fa, NULL, (char *const *)argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    if (rc != 0) return NO;
    int status = 0;
    if (waitpid(pid, &status, 0) < 0) return NO;
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

// Every path is tried in order; if none can spawn, SIGKILL our own SpringBoard
// process. launchd immediately relaunches it, which is exactly what respring
// does — and a process can always kill itself, even under a strict sandbox.
static void RBRPerformCommands(NSArray<NSArray<NSString *> *> *commands,
                               void (^onFailure)(void)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL ok = NO;
        for (NSArray<NSString *> *cmd in commands) {
            const char *argv[8];
            NSUInteger n = MIN(cmd.count, (NSUInteger)7);
            for (NSUInteger i = 0; i < n; i++) argv[i] = [cmd[i] UTF8String];
            argv[n] = NULL;
            if (RBRRunCommand(argv)) {
                ok = YES;
                break;
            }
        }
        if (!ok) {
            kill(getpid(), SIGKILL);
            // Only reachable if SIGKILL itself failed, which cannot happen.
            dispatch_async(dispatch_get_main_queue(), onFailure);
        }
    });
}

@interface RBRespringCard ()
@property (nonatomic, strong) UIView *view;
@property (nonatomic, strong) UIControl *primaryBtn;
@property (nonatomic, strong) UIControl *secondaryBtn;
@property (nonatomic, strong) UILabel *primaryLabel;
@property (nonatomic, strong) UILabel *secondaryLabel;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) NSTimer *disarmTimer;
@property (nonatomic, assign) NSInteger armedTag;
@property (nonatomic, assign) CGFloat styleOpacity;
@property (nonatomic, assign) CGFloat styleCorner;
@property (nonatomic, assign) CGFloat styleBorder;
@property (nonatomic, assign) BOOL styleCompact;
@property (nonatomic, assign) NSUInteger styleGen;
@end

@implementation RBRespringCard

- (NSInteger)rbPriority { return 250; }
- (NSString *)rbIdentifier { return @"respring"; }
- (NSString *)rbRailImageName { return @"arrow.clockwise"; }
- (NSString *)rbRailTitle { return @"注销"; }

- (UIView *)rbView {
    if (!self.view) {
        [self buildView];
    }
    return self.view;
}

- (void)rbRefresh {
    // Nothing dynamic to refresh; the two-step arming state is transient.
}

- (void)rbWillUnmount {
    [self rbDisarm];
}

- (void)setStyleOpacity:(CGFloat)opacity corner:(CGFloat)corner border:(CGFloat)border compact:(BOOL)compact {
    if (opacity < 0.2) opacity = 0.2;
    if (opacity > 1.0) opacity = 1.0;
    if (corner < 0) corner = 0;
    if (corner > 24) corner = 24;
    if (border < 0) border = 0;
    if (border > 3) border = 3;
    if (_styleOpacity == opacity && _styleCorner == corner &&
        _styleBorder == border && _styleCompact == compact &&
        _styleGen == RBThemeGeneration()) return;
    [self rbDisarm];
    _styleGen = RBThemeGeneration();
    _styleOpacity = opacity;
    _styleCorner = corner;
    _styleBorder = border;
    _styleCompact = compact;
    self.view = nil;
    self.primaryBtn = nil;
    self.secondaryBtn = nil;
    self.primaryLabel = nil;
    self.secondaryLabel = nil;
    self.hintLabel = nil;
}

#pragma mark - two-step confirmation

- (void)rbDisarm {
    [self.disarmTimer invalidate];
    self.disarmTimer = nil;
    self.armedTag = 0;
    self.primaryLabel.text = @"注销（Respring）";
    self.secondaryLabel.text = @"强制重启 SpringBoard";
    UIColor *fill = RBThemeTileFill();
    self.primaryBtn.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.20];
    self.secondaryBtn.backgroundColor = fill;
}

- (void)rbArm:(NSInteger)tag {
    [self.disarmTimer invalidate];
    self.armedTag = tag;
    if (tag == kRBRRespringTag) {
        self.primaryLabel.text = @"再点一次确认注销";
        self.secondaryLabel.text = @"强制重启 SpringBoard";
        self.primaryBtn.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.55];
        self.secondaryBtn.backgroundColor = RBThemeTileFill();
    } else {
        self.primaryLabel.text = @"注销（Respring）";
        self.secondaryLabel.text = @"再点一次确认强制重启";
        self.primaryBtn.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.20];
        self.secondaryBtn.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.45];
    }
    __weak typeof(self) weakSelf = self;
    self.disarmTimer = [NSTimer scheduledTimerWithTimeInterval:kRBRConfirmWindow
                                                      repeats:NO
                                                        block:^(NSTimer *timer) {
        (void)timer;
        [weakSelf rbDisarm];
    }];
}

- (void)rbPrimaryTapped {
    if (self.armedTag == kRBRRespringTag) {
        [self rbDisarm];
        [self rbRespring];
    } else {
        [self rbArm:kRBRRespringTag];
    }
}

- (void)rbSecondaryTapped {
    if (self.armedTag == kRBRHardTag) {
        [self rbDisarm];
        [self rbHardRespring];
    } else {
        [self rbArm:kRBRHardTag];
    }
}

- (void)rbRespring {
    __weak typeof(self) weakSelf = self;
    RBRPerformCommands(@[
        @[@"/var/jb/usr/bin/launchctl", @"reboot", @"userspace"],
        @[@"/usr/bin/launchctl", @"reboot", @"userspace"],
        @[@"/var/jb/usr/bin/killall", @"-9", @"SpringBoard"],
        @[@"/usr/bin/killall", @"-9", @"SpringBoard"],
    ], ^{
        [weakSelf rbShowFailure];
    });
}

- (void)rbHardRespring {
    __weak typeof(self) weakSelf = self;
    RBRPerformCommands(@[
        @[@"/var/jb/usr/bin/killall", @"-9", @"SpringBoard"],
        @[@"/usr/bin/killall", @"-9", @"SpringBoard"],
    ], ^{
        [weakSelf rbShowFailure];
    });
}

- (void)rbShowFailure {
    self.hintLabel.text = @"注销失败，请检查越狱环境";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self.hintLabel.text = @"设置改动即时生效，一般无需注销";
    });
}

#pragma mark - view

- (UIControl *)rbMakeButtonWithTag:(NSInteger)tag title:(NSString *)title {
    UIControl *btn = [[UIControl alloc] initWithFrame:CGRectZero];
    btn.tag = tag;
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.userInteractionEnabled = YES;
    btn.layer.cornerRadius = 11.0;
    btn.layer.cornerCurve = kCACornerCurveContinuous;
    btn.backgroundColor = (tag == kRBRRespringTag)
        ? [[UIColor systemRedColor] colorWithAlphaComponent:0.20] : RBThemeTileFill();

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.text = title;
    label.font = [UIFont systemFontOfSize:(self.styleCompact ? 13.0 : 15.0)
                                   weight:UIFontWeightSemibold];
    label.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.95];
    label.textAlignment = NSTextAlignmentCenter;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.userInteractionEnabled = NO;
    [btn addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.centerXAnchor constraintEqualToAnchor:btn.centerXAnchor],
        [label.centerYAnchor constraintEqualToAnchor:btn.centerYAnchor],
    ]];
    if (tag == kRBRRespringTag) self.primaryLabel = label;
    else self.secondaryLabel = label;
    return btn;
}

- (void)buildView {
    CGFloat pad = self.styleCompact ? 8.0 : 11.0;
    CGFloat gap = self.styleCompact ? 7.0 : 9.0;
    CGFloat primaryH = self.styleCompact ? 42.0 : 48.0;
    CGFloat secondaryH = self.styleCompact ? 34.0 : 38.0;

    UIControl *root = [[UIControl alloc] initWithFrame:CGRectZero];
    root.translatesAutoresizingMaskIntoConstraints = NO;
    RBThemeStyleCardRoot(root, self.styleOpacity, self.styleCorner, self.styleBorder);
    root.tag = kRBRRootTag;
    root.userInteractionEnabled = YES;

    UILabel *header = [[UILabel alloc] initWithFrame:CGRectZero];
    RBThemeStyleHeader(header, @"注销", @"arrow.clockwise",
                       [UIColor systemOrangeColor], self.styleCompact);
    header.translatesAutoresizingMaskIntoConstraints = NO;

    UIControl *primary = [self rbMakeButtonWithTag:kRBRRespringTag title:@"注销（Respring）"];
    [primary addTarget:self action:@selector(rbPrimaryTapped)
      forControlEvents:UIControlEventTouchUpInside];
    [root addSubview:primary];
    self.primaryBtn = primary;

    UIControl *secondary = [self rbMakeButtonWithTag:kRBRHardTag title:@"强制重启 SpringBoard"];
    [secondary addTarget:self action:@selector(rbSecondaryTapped)
       forControlEvents:UIControlEventTouchUpInside];
    [root addSubview:secondary];
    self.secondaryBtn = secondary;

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectZero];
    hint.text = @"设置改动即时生效，一般无需注销";
    hint.font = [UIFont systemFontOfSize:11.0];
    hint.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    hint.textAlignment = NSTextAlignmentCenter;
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:hint];
    self.hintLabel = hint;

    [root addSubview:header];
    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:root.topAnchor constant:pad],
        [header.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:pad + 1.0],
        [header.trailingAnchor constraintLessThanOrEqualToAnchor:root.trailingAnchor constant:-(pad + 1.0)],
        [primary.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:gap + 3.0],
        [primary.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:pad],
        [primary.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-pad],
        [primary.heightAnchor constraintEqualToConstant:primaryH],
        [secondary.topAnchor constraintEqualToAnchor:primary.bottomAnchor constant:gap],
        [secondary.leadingAnchor constraintEqualToAnchor:primary.leadingAnchor],
        [secondary.trailingAnchor constraintEqualToAnchor:primary.trailingAnchor],
        [secondary.heightAnchor constraintEqualToConstant:secondaryH],
        [hint.topAnchor constraintEqualToAnchor:secondary.bottomAnchor constant:gap - 2.0],
        [hint.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:pad],
        [hint.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-pad],
        [hint.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-pad],
    ]];
    self.view = root;
}

@end
