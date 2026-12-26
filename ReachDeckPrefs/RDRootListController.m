#import "RDRootListController.h"
#import "RDAppPickerController.h"
#import "RDCardOrderController.h"
#import "RDQuickTilesController.h"
#import "RDRespringController.h"
#import "RDShared.h"

// Present on PSListController since iOS 7; declared here so the build does not
// depend on which Preferences headers the Theos checkout ships.
@interface PSListController (RDPrivate)
- (UITableView *)table;
- (PSSpecifier *)specifierAtIndexPath:(NSIndexPath *)indexPath;
- (void)reloadSpecifiers;
@end

// 0.6.15 settings polish. Everything stays on stock PSSpecifier cells (a custom
// cellClass for these rows crashed Preferences before); the look comes from
// properties Preferences already honours: iconImage, enabled, and the cell we
// get back from super in cellForRow / willDisplay.

static NSDictionary<NSString *, NSArray *> *RDRowIcons(void) {
    // id -> @[SF Symbol, colour]
    return @{
        @"enabled":            @[@"rectangle.stack.fill",      [UIColor systemIndigoColor]],
        @"rdCardOrderLink":    @[@"list.number",               [UIColor systemGrayColor]],
        @"cardDockApps":       @[@"square.grid.2x2.fill",      [UIColor systemBlueColor]],
        @"rdAppPickerLink":    @[@"checklist",                 [UIColor systemBlueColor]],
        @"cardQuick":          @[@"switch.2",                  [UIColor systemOrangeColor]],
        @"rdQuickTilesLink":   @[@"square.grid.3x3.fill",      [UIColor systemOrangeColor]],
        @"quickBrightness":    @[@"sun.max.fill",              [UIColor systemOrangeColor]],
        @"clipboardPersist":   @[@"internaldrive.fill",        [UIColor systemTealColor]],
        @"cardPrivacy":        @[@"eye.fill",                  [UIColor systemGreenColor]],
        @"hideSystemServices": @[@"gearshape.fill",            [UIColor systemGrayColor]],
        @"privacyAutoPop":     @[@"arrow.up.square.fill",      [UIColor systemGreenColor]],
        @"cardNowPlaying":     @[@"music.note",                [UIColor systemPinkColor]],
        @"cardClipboard":      @[@"doc.on.clipboard.fill",     [UIColor systemTealColor]],
        @"cardCompact":        @[@"rectangle.compress.vertical", [UIColor systemPurpleColor]],
        @"rdRespringLink":     @[@"arrow.clockwise",           [UIColor systemOrangeColor]],
    };
}

// Rows that only mean something while their parent switch is on.
static NSDictionary<NSString *, NSString *> *RDParentOf(void) {
    return @{
        @"rdAppPickerLink":    @"cardDockApps",
        @"hideSystemServices": @"cardPrivacy",
        @"privacyAutoPop":     @"cardPrivacy",
        @"rdQuickTilesLink":   @"cardQuick",
        @"quickBrightness":    @"cardQuick",
        @"clipboardPersist":   @"cardClipboard",
    };
}

static BOOL RDBoolSetting(NSDictionary *settings, NSString *key, BOOL fallback) {
    id v = settings[key];
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : fallback;
}

@implementation RDRootListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        NSDictionary *icons = RDRowIcons();
        // The link rows are PSButtonCells: Preferences only routes a tap to us
        // when the specifier carries an action, so it is bound here rather than
        // in the plist (an action selector in XML cannot name our class).
        for (PSSpecifier *spec in _specifiers) {
            NSString *ident = [spec propertyForKey:@"id"];
            NSArray *icon = ident ? icons[ident] : nil;
            if (icon) [spec setProperty:RDIconTile(icon[0], icon[1]) forKey:@"iconImage"];
            if ([ident isEqualToString:@"rdAppPickerLink"]) {
                [spec setButtonAction:@selector(rdOpenAppPicker)];
                self.rdPickerLink = spec;
            } else if ([ident isEqualToString:@"rdCardOrderLink"]) {
                [spec setButtonAction:@selector(rdOpenCardOrder)];
                self.rdOrderLink = spec;
            } else if ([ident isEqualToString:@"rdQuickTilesLink"]) {
                [spec setButtonAction:@selector(rdOpenQuickTiles)];
                self.rdTilesLink = spec;
            } else if ([ident isEqualToString:@"rdRespringLink"]) {
                [spec setButtonAction:@selector(rdOpenRespring)];
            } else if ([ident isEqualToString:@"rdResetLink"]) {
                [spec setButtonAction:@selector(rdConfirmReset)];
            }
        }
        [self rdApplyDependencies:NO];
    }
    return _specifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self rdInstallHeader];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Coming back from the picker / order pages: their values changed on disk.
    [self rdApplyDependencies:YES];
    if (self.rdPickerLink) [self reloadSpecifier:self.rdPickerLink animated:NO];
    if (self.rdOrderLink) [self reloadSpecifier:self.rdOrderLink animated:NO];
    if (self.rdTilesLink) [self reloadSpecifier:self.rdTilesLink animated:NO];
}

#pragma mark - header

- (void)rdInstallHeader {
    UITableView *table = [self respondsToSelector:@selector(table)] ? [self table] : nil;
    if (![table isKindOfClass:[UITableView class]]) return;

    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, CGRectGetWidth(table.bounds), 168)];
    header.autoresizingMask = UIViewAutoresizingFlexibleWidth;

    UIImageView *badge = [[UIImageView alloc] initWithImage:
                          [self rdBadgeImageWithSide:64]];
    badge.translatesAutoresizingMaskIntoConstraints = NO;
    badge.layer.shadowColor = [UIColor systemIndigoColor].CGColor;
    badge.layer.shadowOpacity = 0.28;
    badge.layer.shadowRadius = 10;
    badge.layer.shadowOffset = CGSizeMake(0, 4);
    [header addSubview:badge];

    UILabel *title = [[UILabel alloc] init];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = @"ReachDeck";
    title.font = [UIFont systemFontOfSize:26 weight:UIFontWeightBold];
    title.textColor = [UIColor labelColor];
    [header addSubview:title];

    NSString *ver = [[NSBundle bundleForClass:[self class]]
                     objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    UILabel *sub = [[UILabel alloc] init];
    sub.translatesAutoresizingMaskIntoConstraints = NO;
    sub.text = ver.length ? [NSString stringWithFormat:@"便捷访问卡片 · v%@", ver] : @"便捷访问卡片";
    sub.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    sub.textColor = [UIColor secondaryLabelColor];
    [header addSubview:sub];

    [NSLayoutConstraint activateConstraints:@[
        [badge.topAnchor constraintEqualToAnchor:header.topAnchor constant:18],
        [badge.centerXAnchor constraintEqualToAnchor:header.centerXAnchor],
        [badge.widthAnchor constraintEqualToConstant:64],
        [badge.heightAnchor constraintEqualToConstant:64],
        [title.topAnchor constraintEqualToAnchor:badge.bottomAnchor constant:12],
        [title.centerXAnchor constraintEqualToAnchor:header.centerXAnchor],
        [sub.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:2],
        [sub.centerXAnchor constraintEqualToAnchor:header.centerXAnchor],
    ]];
    table.tableHeaderView = header;
}

// Indigo-to-purple rounded square with two stacked "cards", echoing the
// deck itself. Drawn in code: no image resources to ship or scale.
- (UIImage *)rdBadgeImageWithSide:(CGFloat)side {
    UIGraphicsImageRenderer *r =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        UIBezierPath *bg = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, side, side)
                                                      cornerRadius:side * 0.225];
        CGContextSaveGState(c);
        [bg addClip];
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        NSArray *colors = @[(id)[UIColor systemIndigoColor].CGColor,
                            (id)[UIColor systemPurpleColor].CGColor];
        CGGradientRef g = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)colors, NULL);
        CGContextDrawLinearGradient(c, g, CGPointZero, CGPointMake(side, side), 0);
        CGGradientRelease(g);
        CGColorSpaceRelease(cs);
        CGContextRestoreGState(c);

        CGFloat w = side * 0.56, h = side * 0.34, x = (side - w) / 2.0;
        [[UIColor colorWithWhite:1.0 alpha:0.45] setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(x + side * 0.05, side * 0.24,
                                                            w - side * 0.10, h)
                                    cornerRadius:side * 0.07] fill];
        [[UIColor whiteColor] setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(x, side * 0.36, w, h)
                                    cornerRadius:side * 0.08] fill];
    }];
}

#pragma mark - rows

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    NSString *key = specifier.properties[@"key"];
    if ([key isEqualToString:@"enabled"] || [RDParentOf().allValues containsObject:key]) {
        [self rdApplyDependencies:YES];
    }
}

// Grey out what cannot take effect: every row while ReachDeck is off, and a
// card's sub-options while that card is off. Values are left untouched.
- (void)rdApplyDependencies:(BOOL)reload {
    NSDictionary *settings = [[self class] rdSettings];
    BOOL master = RDBoolSetting(settings, @"enabled", YES);
    NSDictionary *parents = RDParentOf();
    for (PSSpecifier *spec in _specifiers) {
        NSString *ident = [spec propertyForKey:@"id"];
        if (!ident.length || [ident isEqualToString:@"enabled"] ||
            [ident isEqualToString:@"rdRespringLink"] ||
            [ident isEqualToString:@"rdResetLink"]) continue;
        // Slider rows are a custom cell that ignores `enabled`; leave them.
        if ([spec propertyForKey:@"cellClass"]) continue;
        BOOL on = master;
        NSString *parent = parents[ident];
        if (on && parent) on = RDBoolSetting(settings, parent, YES);
        NSNumber *old = [spec propertyForKey:@"enabled"];
        if (old && old.boolValue == on) continue;
        [spec setProperty:@(on) forKey:@"enabled"];
        if (reload) [self reloadSpecifier:spec animated:YES];
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];
    PSSpecifier *spec = [self respondsToSelector:@selector(specifierAtIndexPath:)]
        ? [self specifierAtIndexPath:indexPath] : nil;
    NSString *ident = [spec propertyForKey:@"id"];
    if ([ident isEqualToString:@"rdAppPickerLink"] || [ident isEqualToString:@"rdCardOrderLink"] ||
        [ident isEqualToString:@"rdQuickTilesLink"]) {
        cell.accessoryView = [self rdAccessoryWithValue:[self rdValueTextForLink:ident]];
    } else if ([ident isEqualToString:@"rdRespringLink"]) {
        cell.accessoryView = [self rdAccessoryWithValue:@""];
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell
forRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([PSListController instancesRespondToSelector:_cmd]) {
        [super tableView:tableView willDisplayCell:cell forRowAtIndexPath:indexPath];
    }
    PSSpecifier *spec = [self respondsToSelector:@selector(specifierAtIndexPath:)]
        ? [self specifierAtIndexPath:indexPath] : nil;
    NSString *ident = [spec propertyForKey:@"id"];
    // PSButtonCell paints its title in the tint colour; the two link rows read
    // as navigation (plain title + chevron), reset reads as destructive.
    if ([ident isEqualToString:@"rdResetLink"]) {
        cell.textLabel.textColor = [UIColor systemRedColor];
        cell.textLabel.textAlignment = NSTextAlignmentCenter;
    } else if ([ident isEqualToString:@"rdAppPickerLink"] || [ident isEqualToString:@"rdCardOrderLink"] ||
        [ident isEqualToString:@"rdQuickTilesLink"] || [ident isEqualToString:@"rdRespringLink"]) {
        NSNumber *enabled = [spec propertyForKey:@"enabled"];
        BOOL on = !enabled || enabled.boolValue;
        cell.textLabel.textColor = on ? [UIColor labelColor] : [UIColor tertiaryLabelColor];
    }
}

- (NSString *)rdValueTextForLink:(NSString *)ident {
    NSDictionary *settings = [[self class] rdSettings];
    if ([ident isEqualToString:@"rdAppPickerLink"]) {
        id list = settings[@"cardCustomApps"];
        NSUInteger count = [list isKindOfClass:[NSArray class]] ? [(NSArray *)list count] : 0;
        return count ? [NSString stringWithFormat:@"%lu 个", (unsigned long)count] : @"跟随 Dock";
    }
    if ([ident isEqualToString:@"rdQuickTilesLink"]) {
        id hid = settings[@"quickHidden"];
        NSUInteger off = [hid isKindOfClass:[NSArray class]] ? [(NSArray *)hid count] : 0;
        return [NSString stringWithFormat:@"%lu 个", (unsigned long)(off >= 9 ? 0 : 9 - off)];
    }
    // Card order: how many cards are switched on right now.
    NSUInteger on = 0;
    for (NSString *k in @[@"cardDockApps", @"cardQuick", @"cardPrivacy", @"cardNowPlaying", @"cardClipboard"]) {
        if (RDBoolSetting(settings, k, YES)) on++;
    }
    return [NSString stringWithFormat:@"已开 %lu 张", (unsigned long)on];
}

- (UIView *)rdAccessoryWithValue:(NSString *)value {
    UILabel *label = [[UILabel alloc] init];
    label.text = value;
    label.font = [UIFont systemFontOfSize:17];
    label.textColor = [UIColor secondaryLabelColor];
    [label sizeToFit];

    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIFontWeightSemibold];
    UIImageView *chev = [[UIImageView alloc] initWithImage:
                         [UIImage systemImageNamed:@"chevron.right" withConfiguration:cfg]];
    chev.tintColor = [UIColor tertiaryLabelColor];
    [chev sizeToFit];

    CGFloat gap = 8;
    CGFloat h = MAX(CGRectGetHeight(label.bounds), CGRectGetHeight(chev.bounds));
    UIView *box = [[UIView alloc] initWithFrame:
                   CGRectMake(0, 0, CGRectGetWidth(label.bounds) + gap + CGRectGetWidth(chev.bounds), h)];
    box.userInteractionEnabled = NO;
    label.frame = CGRectMake(0, (h - CGRectGetHeight(label.bounds)) / 2.0,
                             CGRectGetWidth(label.bounds), CGRectGetHeight(label.bounds));
    chev.frame = CGRectMake(CGRectGetMaxX(label.frame) + gap, (h - CGRectGetHeight(chev.bounds)) / 2.0,
                            CGRectGetWidth(chev.bounds), CGRectGetHeight(chev.bounds));
    [box addSubview:label];
    [box addSubview:chev];
    return box;
}

#pragma mark - actions

- (void)rdOpenAppPicker {
    RDAppPickerController *picker = [[RDAppPickerController alloc] init];
    [self.navigationController pushViewController:picker animated:YES];
}

- (void)rdOpenCardOrder {
    RDCardOrderController *order = [[RDCardOrderController alloc] init];
    [self.navigationController pushViewController:order animated:YES];
}

- (void)rdOpenQuickTiles {
    RDQuickTilesController *tiles = [[RDQuickTilesController alloc] init];
    [self.navigationController pushViewController:tiles animated:YES];
}

- (void)rdOpenRespring {
    RDRespringController *respring = [[RDRespringController alloc] init];
    [self.navigationController pushViewController:respring animated:YES];
}

- (void)rdConfirmReset {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"恢复默认设置？"
                                            message:@"所有开关、样式、卡片顺序和自选 App 都会还原。剪贴板历史不受影响。"
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"恢复默认"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        (void)action;
        [weakSelf rdResetAll];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    // iPad: an action sheet needs an anchor.
    UIPopoverPresentationController *pop = alert.popoverPresentationController;
    if (pop) {
        pop.sourceView = self.view;
        pop.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMaxY(self.view.bounds) - 80, 1, 1);
    }
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)rdResetAll {
    [@{} writeToFile:RDPlistPath atomically:YES];
    RDPostSettingsChanged();
    // Rebuild every row (sliders included) from the now-empty plist.
    _specifiers = nil;
    self.rdPickerLink = nil;
    self.rdOrderLink = nil;
    self.rdTilesLink = nil;
    [self reloadSpecifiers];
}

@end
