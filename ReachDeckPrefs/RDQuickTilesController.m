#import "RDQuickTilesController.h"
#import "RDBaseListController.h"
#import "RDShared.h"

// Must match kRBQIds in RBQuickControlsCard.m (and its built-in order).
static NSString *const kRDTileIDs[] = {
    @"flashlight", @"ringer", @"lowpower", @"dark", @"orient", @"lock",
    @"record", @"mediamute", @"location"
};
static NSString *const kRDTileNames[] = {
    @"手电筒", @"静音", @"低电量", @"深浅模式", @"方向锁", @"锁屏",
    @"录屏", @"媒体静音", @"定位"
};
static NSString *const kRDTileIcons[] = {
    @"flashlight.on.fill", @"bell.slash.fill", @"battery.100.bolt",
    @"moon.fill", @"lock.rotation", @"power",
    @"record.circle", @"speaker.slash.fill", @"location.fill"
};
static NSUInteger const kRDTileCount = 9;

@interface RDQuickTilesController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) NSMutableArray<NSString *> *order;
@property (nonatomic, strong) NSMutableSet<NSString *> *hidden;
@end

@implementation RDQuickTilesController

- (NSUInteger)rdIndexForID:(NSString *)ident {
    for (NSUInteger i = 0; i < kRDTileCount; i++) {
        if ([kRDTileIDs[i] isEqualToString:ident]) return i;
    }
    return NSNotFound;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"快捷开关";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"恢复默认"
                                        style:UIBarButtonItemStylePlain
                                       target:self
                                       action:@selector(rdReset)];

    NSDictionary *settings = [RDBaseListController rdSettings];
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    id stored = settings[@"quickOrder"];
    if ([stored isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)stored) {
            if (![item isKindOfClass:[NSString class]]) continue;
            if ([self rdIndexForID:item] == NSNotFound || [ids containsObject:item]) continue;
            [ids addObject:item];
        }
    }
    for (NSUInteger i = 0; i < kRDTileCount; i++) {
        if (![ids containsObject:kRDTileIDs[i]]) [ids addObject:kRDTileIDs[i]];
    }
    self.order = ids;
    self.hidden = [NSMutableSet set];
    id hid = settings[@"quickHidden"];
    if ([hid isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)hid) {
            if ([item isKindOfClass:[NSString class]] && [self rdIndexForID:item] != NSNotFound) {
                [self.hidden addObject:item];
            }
        }
    }

    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.dataSource = self;
    tv.delegate = self;
    [tv registerClass:[UITableViewCell class] forCellReuseIdentifier:@"rdTileCell"];
    tv.editing = YES;
    tv.allowsSelectionDuringEditing = YES;
    [self.view addSubview:tv];
    self.tableView = tv;
    [NSLayoutConstraint activateConstraints:@[
        [tv.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [tv.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [tv.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [tv.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
}

- (void)rdSave {
    [RDBaseListController rdSetValue:[self.order copy] forKey:@"quickOrder"];
    NSArray *hid = [[self.hidden allObjects] sortedArrayUsingSelector:@selector(compare:)];
    [RDBaseListController rdSetValue:(hid.count ? hid : nil) forKey:@"quickHidden"];
}

- (void)rdReset {
    [RDBaseListController rdSetValue:nil forKey:@"quickOrder"];
    [RDBaseListController rdSetValue:nil forKey:@"quickHidden"];
    NSMutableArray *def = [NSMutableArray array];
    for (NSUInteger i = 0; i < kRDTileCount; i++) [def addObject:kRDTileIDs[i]];
    self.order = def;
    [self.hidden removeAllObjects];
    [self.tableView reloadData];
}

#pragma mark - table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return (NSInteger)self.order.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"rdTileCell" forIndexPath:indexPath];
    NSString *ident = self.order[(NSUInteger)indexPath.row];
    NSUInteger i = [self rdIndexForID:ident];
    BOOL on = ![self.hidden containsObject:ident];

    UIListContentConfiguration *content = [UIListContentConfiguration cellConfiguration];
    content.image = RDIconTile(kRDTileIcons[i], on ? [UIColor systemOrangeColor] : [UIColor systemGrayColor]);
    content.text = kRDTileNames[i];
    content.textProperties.color = on ? [UIColor labelColor] : [UIColor secondaryLabelColor];
    cell.contentConfiguration = content;
    cell.showsReorderControl = YES;
    cell.editingAccessoryType = on ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *ident = self.order[(NSUInteger)indexPath.row];
    if ([self.hidden containsObject:ident]) [self.hidden removeObject:ident];
    else [self.hidden addObject:ident];
    [self rdSave];
    [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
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
    [self rdSave];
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
    return @"点按勾选或取消，按住右侧把手拖动排序。卡片每行三个，按这里的顺序排列。";
}

@end
