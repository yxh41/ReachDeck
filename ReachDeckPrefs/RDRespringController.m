#import "RDRespringController.h"

#import <fcntl.h>
#import <spawn.h>
#import <sys/wait.h>
#import <unistd.h>

@interface PSListController (RDRespringPrivate)
- (PSSpecifier *)specifierAtIndexPath:(NSIndexPath *)indexPath;
- (void)reloadSpecifiers;
@end

// Run a command with stdout/stderr silenced; returns YES only on exit status 0.
static BOOL RDRunCommand(const char *const argv[]) {
    posix_spawn_file_actions_t fa;
    if (posix_spawn_file_actions_init(&fa) != 0) return NO;
    posix_spawn_file_actions_addopen(&fa, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    pid_t pid = 0;
    int rc = posix_spawn(&pid, argv[0], &fa, NULL, (char *const *)argv, NULL);
    posix_spawn_file_actions_destroy(&fa);
    if (rc != 0) return NO;
    int status = 0;
    if (waitpid(pid, &status, 0) < 0) return NO;
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

@implementation RDRespringController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"RDRespring" target:self];
        for (PSSpecifier *spec in _specifiers) {
            NSString *ident = [spec propertyForKey:@"id"];
            if ([ident isEqualToString:@"rdRespringAction"]) {
                [spec setButtonAction:@selector(rdConfirmRespring)];
            } else if ([ident isEqualToString:@"rdHardRespringAction"]) {
                [spec setButtonAction:@selector(rdConfirmHardRespring)];
            }
        }
    }
    return _specifiers;
}

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell
forRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([PSListController instancesRespondToSelector:_cmd]) {
        [super tableView:tableView willDisplayCell:cell forRowAtIndexPath:indexPath];
    }
    PSSpecifier *spec = [self respondsToSelector:@selector(specifierAtIndexPath:)]
        ? [self specifierAtIndexPath:indexPath] : nil;
    NSString *ident = [spec propertyForKey:@"id"];
    if ([ident isEqualToString:@"rdRespringAction"] ||
        [ident isEqualToString:@"rdHardRespringAction"]) {
        cell.textLabel.textColor = [UIColor systemRedColor];
        cell.textLabel.textAlignment = NSTextAlignmentCenter;
    }
}

#pragma mark - actions

- (void)rdConfirmRespring {
    [self rdConfirmWithTitle:@"注销（Respring）？"
                     message:@"会重启桌面并重新加载系统服务，正在运行的 App 不受影响，已保存的设置不会丢失。"
                      action:@"注销"
                    commands:@[
        @[@"/usr/bin/launchctl", @"reboot", @"userspace"],
        @[@"/usr/bin/killall", @"-9", @"SpringBoard"],
    ]];
}

- (void)rdConfirmHardRespring {
    [self rdConfirmWithTitle:@"强制重启 SpringBoard？"
                     message:@"只结束 SpringBoard 进程并由 launchd 拉起，比注销更直接。注销失败或桌面卡住时使用。"
                      action:@"强制重启"
                    commands:@[
        @[@"/usr/bin/killall", @"-9", @"SpringBoard"],
    ]];
}

- (void)rdConfirmWithTitle:(NSString *)title
                   message:(NSString *)message
                    action:(NSString *)actionTitle
                  commands:(NSArray<NSArray<NSString *> *> *)commands {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:title
                                            message:message
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:actionTitle
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        (void)action;
        [weakSelf rdPerformCommands:commands];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    UIPopoverPresentationController *pop = alert.popoverPresentationController;
    if (pop) {
        pop.sourceView = self.view;
        pop.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds),
                                    CGRectGetMaxY(self.view.bounds) - 80, 1, 1);
    }
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)rdPerformCommands:(NSArray<NSArray<NSString *> *> *)commands {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL ok = NO;
        for (NSArray<NSString *> *cmd in commands) {
            const char *argv[8];
            NSUInteger n = MIN(cmd.count, (NSUInteger)7);
            for (NSUInteger i = 0; i < n; i++) argv[i] = [cmd[i] UTF8String];
            argv[n] = NULL;
            if (RDRunCommand(argv)) {
                ok = YES;
                break;
            }
        }
        if (!ok) {
            dispatch_async(dispatch_get_main_queue(), ^{
                UIAlertController *fail =
                    [UIAlertController alertControllerWithTitle:@"注销失败"
                                                        message:@"无法执行系统命令，请确认当前越狱环境允许设置面板重启桌面。"
                                                 preferredStyle:UIAlertControllerStyleAlert];
                [fail addAction:[UIAlertAction actionWithTitle:@"好"
                                                       style:UIAlertActionStyleDefault
                                                     handler:nil]];
                [self presentViewController:fail animated:YES completion:nil];
            });
        }
    });
}

@end
