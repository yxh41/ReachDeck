#import "RDCardOrderController.h"
#import "RDBaseListController.h"
#import "RDShared.h"

// Written by rdSetValue:forKey:, which also posts the Darwin notification the
// SpringBoard side listens to, so a reorder is visible on the next (re)mount.
static NSString *const kRDOrderKey = @"cardOrder";

// Must stay in sync with each card's -rbIdentifier in the tweak. The array
// order below is also the built-in rbPriority order used by "restore default".
static NSString *const kRDCardIDs[] = {
    @"dockapps", @"quickcontrols", @"privacy", @"nowplaying", @"clipboard", @"respring"
};
static NSString *const kRDCardNames[] = {
    @"常用 App", @"快捷开关", @"隐私", @"正在播放", @"剪贴板历史", @"注销"
};
// Same symbols and colours as the root page's switches, so a card is
// recognisable at a glance on both screens.
static NSString *const kRDCardIcons[] = {
    @"square.grid.2x2.fill", @"switch.2", @"eye.fill", @"music.note", @"doc.on.clipboard.fill", @"arrow.clockwise"
};
// Prefs key of each card's on/off switch, same order as kRDCardIDs.
static NSString *const kRDCardKeys[] = {
    @"cardDockApps", @"cardQuick", @"cardPrivacy", @"cardNowPlaying", @"cardClipboard", @"cardRespring"
};
static NSUInteger const kRDCardCount = 6;

@interface RDCardOrderController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) NSMutableArray<NSString *> *order;
@end

@implementation RDCardOrderController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"卡片顺序";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"恢复默认"
                                        style:UIBarButtonItemStylePlain
                                       target:self
                                       action:@selector(rdResetOrder)];

    // Load the saved order defensively: drop unknown IDs and duplicates, then
    // append anything missing in built-in order. A stale/partial plist from an
    // upgrade therefore still yields a complete, stable list.
    NSMutableArray<NSString *> *ids = [NSMutableArray arrayWithCapacity:kRDCardCount];
    id stored = [RDBaseListController rdSettings][kRDOrderKey];
    if ([stored isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)stored) {
            if (![item isKindOfClass:[NSString class]]) continue;
            if ([self rdIndexForID:item] == NSNotFound) continue;
            if ([ids containsObject:item]) continue;
            [ids addObject:item];
        }
    }
    for (NSUInteger i = 0; i < kRDCardCount; i++) {
        if (![ids containsObject:kRDCardIDs[i]]) [ids addObject:kRDCardIDs[i]];
    }
    self.order = ids;

    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.dataSource = self;
    tv.delegate = self;
    [tv registerClass:[UITableViewCell class] forCellReuseIdentifier:@"rdOrderCell"];
    // 0.6.15: native drag handles instead of the old ↑ / ↓ buttons.
    tv.editing = YES;
    tv.allowsSelectionDuringEditing = NO;
    [self.view addSubview:tv];
    self.tableView = tv;
    [NSLayoutConstraint activateConstraints:@[
        [tv.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [tv.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [tv.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [tv.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
}

- (NSUInteger)rdIndexForID:(NSString *)ident {
    for (NSUInteger i = 0; i < kRDCardCount; i++) {
        if ([kRDCardIDs[i] isEqualToString:ident]) return i;
    }
    return NSNotFound;
}

- (NSString *)rdNameForID:(NSString *)ident {
    NSUInteger i = [self rdIndexForID:ident];
    return (i == NSNotFound) ? ident : kRDCardNames[i];
}

- (UIImage *)rdIconForID:(NSString *)ident {
    NSUInteger i = [self rdIndexForID:ident];
    if (i == NSNotFound) return nil;
    NSArray<UIColor *> *colors = @[[UIColor systemBlueColor], [UIColor systemOrangeColor],
                                   [UIColor systemGreenColor], [UIColor systemPinkColor],
                                   [UIColor systemTealColor], [UIColor systemOrangeColor]];
    return RDIconTile(kRDCardIcons[i], colors[i]);
}

- (void)rdSaveOrder {
    // Persist all six IDs, including currently-disabled cards: the tweak
    // simply ignores entries whose card is not enabled, so re-enabling a card
    // later restores its place in the user's order.
    [RDBaseListController rdSetValue:[self.order copy] forKey:kRDOrderKey];
}

- (void)rdResetOrder {
    // Removing the key makes the tweak fall back to rbPriority (upgrade-safe).
    [RDBaseListController rdSetValue:nil forKey:kRDOrderKey];
    NSMutableArray *def = [NSMutableArray arrayWithCapacity:kRDCardCount];
    for (NSUInteger i = 0; i < kRDCardCount; i++) [def addObject:kRDCardIDs[i]];
    self.order = def;
    [self.tableView reloadData];
}

#pragma mark - table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return (NSInteger)self.order.count;
}

- (BOOL)rdCardIsOn:(NSString *)ident {
    NSUInteger i = [self rdIndexForID:ident];
    if (i == NSNotFound) return YES;
    id v = [RDBaseListController rdSettings][kRDCardKeys[i]];
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : YES;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"rdOrderCell" forIndexPath:indexPath];
    NSString *ident = self.order[(NSUInteger)indexPath.row];
    BOOL on = [self rdCardIsOn:ident];

    UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
    content.image = [self rdIconForID:ident];
    content.text = [self rdNameForID:ident];
    content.secondaryText = on ? nil : @"已关闭";
    content.textProperties.color = on ? [UIColor labelColor] : [UIColor secondaryLabelColor];
    cell.contentConfiguration = content;
    cell.showsReorderControl = YES;
    return cell;
}

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView; (void)indexPath;
    return YES;
}

- (void)tableView:(UITableView *)tableView moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    (void)tableView;
    if (from.row == to.row) return;
    NSString *moved = self.order[(NSUInteger)from.row];
    [self.order removeObjectAtIndex:(NSUInteger)from.row];
    [self.order insertObject:moved atIndex:(NSUInteger)to.row];
    [self rdSaveOrder];
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView; (void)indexPath;
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)tableView shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView; (void)indexPath;
    return NO;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return @"按住右侧把手拖动排序，最上面的卡片最先显示。关闭的卡片保留位置，重新打开后回到原处。";
}

@end
