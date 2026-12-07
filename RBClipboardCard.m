#import "RBClipboardCard.h"
#import "RBTheme.h"

// 0.6.18: theme generation this card was last built for (one instance per card type).
static NSUInteger sRBThemeGen = 0;
#import "RBPrivacyCard.h"   // shared interaction suppression
#import <objc/runtime.h>    // associated object: row index

static NSInteger const kRBClipboardTag = 0x52444235; // 'RDB5': clipboard card root
static NSUInteger const kRBHistoryCap = 20;          // in-memory items, newest first
// 0.6.15: full-size images live in SpringBoard's memory, which jetsam watches
// closely. Twenty screenshots is ~100+ MB; keep only the newest few images.
static NSUInteger const kRBImageCap = 3;
static NSUInteger const kRBDefaultRowLimit = 5;      // visible rows when height unknown
// 0.6.26: pinned items sit on top, never age out and do not count toward the
// 20-item cap.
static NSUInteger const kRBPinCap = 10;
static NSInteger const kRBClipActionBase = 0x5243; // preview action buttons ('RC' + n)
// 0.6.29: preview overlay tag ('RDBV'); the window hitTest bridge returns any
// hit inside it unchanged instead of redirecting to the deck row underneath.
static NSInteger const kRBClipOverlayTag = 0x52444256;
__weak UIView *RBClipPreviewOverlay = nil;

typedef NS_ENUM(NSInteger, RBClipAction) {
    RBClipActionRestore = 0,
    RBClipActionPin,
    RBClipActionDelete,
    RBClipActionOpen,
    RBClipActionCall,
    RBClipActionCode,
};

static NSString *RBClipboardStorePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Preferences/com.zlhkf.ReachDeck.clipboard.plist"];
}

static NSString *RBClipboardSingleLine(NSString *text, NSUInteger limit) {
    if (text.length == 0) return @"";
    NSMutableString *s = [text mutableCopy];
    [s replaceOccurrencesOfString:@"\r" withString:@" " options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"\n" withString:@" " options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"\t" withString:@" " options:0 range:NSMakeRange(0, s.length)];
    if (s.length > limit) return [[s substringToIndex:limit] stringByAppendingString:@"…"];
    return s;
}

@interface RBClipboardItem : NSObject
@property (nonatomic, copy) NSString *type;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic, copy) NSString *preview;
@property (nonatomic, copy) NSString *fingerprint;
@property (nonatomic, strong) id payload;
// 0.6.26
@property (nonatomic, strong) NSDate *date;
@property (nonatomic, assign) BOOL pinned;
@property (nonatomic, strong) NSURL *openURL;   // a link found in the text
@property (nonatomic, copy) NSString *phone;    // a phone number found in the text
@property (nonatomic, copy) NSString *code;     // a verification code found in the text
@end
@implementation RBClipboardItem
@end

// 0.6.26: classify a text once, when it is captured or loaded. A text that IS
// a link / phone number gets that type; a message carrying a 4-8 digit code
// next to a code keyword becomes "验证码" and offers the bare code.
static void RBClipboardDetect(RBClipboardItem *item, NSString *text) {
    if (text.length == 0 || text.length > 4000) return;
    NSString *trim = [text stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    static NSDataDetector *det = nil;
    static NSRegularExpression *codeRe = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        det = [NSDataDetector dataDetectorWithTypes:(NSTextCheckingTypeLink | NSTextCheckingTypePhoneNumber)
                                              error:nil];
        codeRe = [NSRegularExpression regularExpressionWithPattern:@"(?<![0-9])[0-9]{4,8}(?![0-9])"
                                                           options:0 error:nil];
    });
    NSArray<NSTextCheckingResult *> *hits =
        [det matchesInString:trim options:0 range:NSMakeRange(0, trim.length)];
    for (NSTextCheckingResult *m in hits) {
        if (m.resultType == NSTextCheckingTypeLink && !item.openURL && m.URL) {
            NSString *scheme = m.URL.scheme.lowercaseString;
            if ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) {
                item.openURL = m.URL;
                if (m.range.length == trim.length) item.type = @"链接";
            }
        } else if (m.resultType == NSTextCheckingTypePhoneNumber && !item.phone && m.phoneNumber.length) {
            item.phone = m.phoneNumber;
            if (m.range.length == trim.length) item.type = @"电话";
        }
    }
    NSString *lower = trim.lowercaseString;
    BOOL keyword = NO;
    for (NSString *k in @[@"验证码", @"校验码", @"动态码", @"确认码", @"code", @"otp"]) {
        if ([lower rangeOfString:k].location != NSNotFound) { keyword = YES; break; }
    }
    if (keyword && codeRe) {
        NSTextCheckingResult *c = [codeRe firstMatchInString:trim options:0
                                                       range:NSMakeRange(0, trim.length)];
        if (c) {
            item.code = [trim substringWithRange:c.range];
            item.type = @"验证码";
            item.preview = [NSString stringWithFormat:@"%@  ·  %@", item.code,
                            RBClipboardSingleLine(trim, 48)];
        }
    }
}

static RBClipboardItem *RBClipboardTextItem(NSString *text, NSDate *date) {
    RBClipboardItem *item = [[RBClipboardItem alloc] init];
    item.type = @"文本";
    item.detail = [NSString stringWithFormat:@"%lu 字", (unsigned long)text.length];
    item.preview = RBClipboardSingleLine(text, 60);
    item.fingerprint = [@"t:" stringByAppendingString:text];
    item.payload = [text copy];
    item.date = date ?: [NSDate date];
    RBClipboardDetect(item, text);
    return item;
}

static RBClipboardItem *RBClipboardURLItem(NSURL *url, NSDate *date) {
    RBClipboardItem *item = [[RBClipboardItem alloc] init];
    item.type = @"链接";
    item.detail = [NSString stringWithFormat:@"%lu 字符", (unsigned long)url.absoluteString.length];
    item.preview = RBClipboardSingleLine(url.absoluteString, 60);
    item.fingerprint = [@"u:" stringByAppendingString:url.absoluteString];
    item.payload = url;
    item.date = date ?: [NSDate date];
    NSString *scheme = url.scheme.lowercaseString;
    if ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) item.openURL = url;
    return item;
}

// Today: HH:mm:ss. Earlier: MM-dd HH:mm.
static NSString *RBClipboardTimeText(NSDate *date) {
    if (!date) return @"";
    static NSDateFormatter *today = nil, *older = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        today = [[NSDateFormatter alloc] init];
        today.dateFormat = @"HH:mm:ss";
        older = [[NSDateFormatter alloc] init];
        older.dateFormat = @"MM-dd HH:mm";
    });
    return [[NSCalendar currentCalendar] isDateInToday:date]
        ? [today stringFromDate:date] : [older stringFromDate:date];
}

@interface RBClipboardCard ()
@property (nonatomic, strong) UIView *view;
@property (nonatomic, strong) UIStackView *contentStack;
@property (nonatomic, strong) UILabel *countLabel;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) NSMutableArray<RBClipboardItem *> *history;
@property (nonatomic, strong) NSMutableArray<UIControl *> *rowControls;
@property (nonatomic, assign) NSInteger lastChangeCount;
@property (nonatomic, assign) BOOL historyReady;
@property (nonatomic, assign) BOOL suppressCapture;
@property (nonatomic, assign) CGFloat availableHeight;
@property (nonatomic, assign) CGFloat styleOpacity;
@property (nonatomic, assign) CGFloat styleCorner;
@property (nonatomic, assign) CGFloat styleBorder;
@property (nonatomic, assign) BOOL styleCompact;
@property (nonatomic, strong) dispatch_source_t pollTimer;
@property (nonatomic, strong) UIView *previewOverlay;
@property (nonatomic, strong) RBClipboardItem *previewItem; // identity, not index: the poll can insert while open
@property (nonatomic, assign) BOOL persistEnabled;
@property (nonatomic, assign) BOOL saveScheduled;
@property (nonatomic, strong) UIButton *clearButton;
@property (nonatomic, assign) BOOL clearArmed;
- (void)buildView;
- (void)rbStartPolling;
- (void)rbPollPasteboard;
- (BOOL)rbCaptureCurrent;
- (NSUInteger)rbEffectiveRowLimit;
- (void)rbRenderRows;
- (void)rbRestoreAtIndex:(NSUInteger)index;
- (void)rbTouchDown:(UIControl *)sender;
- (void)rbScheduleDisarm;
- (void)rbRowLongPress:(UILongPressGestureRecognizer *)gesture;
- (void)rbShowPreviewAtIndex:(NSUInteger)index;
- (void)rbDismissPreview:(BOOL)animated;
- (void)rbPreviewTapped:(UITapGestureRecognizer *)gesture;
- (void)rbPreviewBackdrop:(UIControl *)sender;
- (void)rbLoadHistory;
- (void)rbScheduleSave;
- (void)rbNormalizeHistory;
- (NSUInteger)rbPinnedCount;
- (void)rbPreviewAction:(UIButton *)sender;
- (void)rbClearTapped:(UIButton *)sender;
- (void)rbUpdateClearButton;
@end

@implementation RBClipboardCard

- (instancetype)init {
    self = [super init];
    if (self) {
        _styleOpacity = 0.72;
        _styleCorner = 16;
        _styleBorder = 1;
        _styleCompact = NO;
        _history = [NSMutableArray arrayWithCapacity:kRBHistoryCap];
        _rowControls = [NSMutableArray array];
        _lastChangeCount = -1;
        _persistEnabled = YES;
        [self rbLoadHistory];
        [self rbStartPolling];
    }
    return self;
}

- (void)dealloc {
    if (_pollTimer) {
        dispatch_source_cancel(_pollTimer);
        _pollTimer = nil;
    }
}

#pragma mark - RBCard

- (NSInteger)rbPriority { return 200; }
- (NSString *)rbIdentifier { return @"clipboard"; }
- (BOOL)rbWantsPin { return YES; }
- (NSString *)rbRailImageName { return @"doc.on.clipboard.fill"; }
- (NSString *)rbRailTitle { return @"剪贴板历史"; }

- (UIView *)rbView {
    if (!self.view) {
        [self buildView];
        [self rbCaptureCurrent];
        [self rbRenderRows];
    }
    return self.view;
}

- (void)rbRefresh {
    [self rbCaptureCurrent];
    [self rbRenderRows];
}

- (void)rbWillUnmount {
    // A preview overlay lives on the window, not on this card; drop it so it
    // cannot outlive the deck when the user switches cards or dismisses it.
    [self rbDismissPreview:NO];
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
        sRBThemeGen == RBThemeGeneration()) return;
    sRBThemeGen = RBThemeGeneration();
    _styleOpacity = opacity;
    _styleCorner = corner;
    _styleBorder = border;
    _styleCompact = compact;

    self.view = nil;
    self.contentStack = nil;
    self.countLabel = nil;
    self.hintLabel = nil;
    self.clearButton = nil;
    [self.rowControls removeAllObjects];
}

- (void)rbSetAvailableHeight:(CGFloat)height {
    if (height <= 0) return;
    if (fabs(height - self.availableHeight) < 1.0) return;
    NSUInteger before = [self rbEffectiveRowLimit];
    self.availableHeight = height;
    NSUInteger after = [self rbEffectiveRowLimit];

    if (before == after) return;
    [self rbRenderRows];
}

#pragma mark - storage (0.6.26)

- (void)rbSetPersistEnabled:(BOOL)enabled {
    if (_persistEnabled == enabled) return;
    _persistEnabled = enabled;
    if (enabled) {
        [self rbScheduleSave];
    } else {
        [[NSFileManager defaultManager] removeItemAtPath:RBClipboardStorePath() error:nil];
    }
}

- (void)rbLoadHistory {
    NSArray *list = [NSArray arrayWithContentsOfFile:RBClipboardStorePath()];
    if (![list isKindOfClass:[NSArray class]]) return;
    for (id obj in list) {
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *d = obj;
        NSString *kind = d[@"k"], *value = d[@"v"];
        if (![kind isKindOfClass:[NSString class]] || ![value isKindOfClass:[NSString class]] ||
            value.length == 0) continue;
        NSDate *date = [d[@"d"] isKindOfClass:[NSDate class]] ? d[@"d"] : nil;
        RBClipboardItem *item = nil;
        if ([kind isEqualToString:@"u"]) {
            NSURL *u = [NSURL URLWithString:value];
            if (u) item = RBClipboardURLItem(u, date);
        } else {
            item = RBClipboardTextItem(value, date);
        }
        if (!item) continue;
        item.pinned = [d[@"p"] respondsToSelector:@selector(boolValue)] && [d[@"p"] boolValue];
        [self.history addObject:item];
    }
    [self rbNormalizeHistory];
}

// Coalesce bursts of changes into one write, off the main thread.
- (void)rbScheduleSave {
    if (!self.persistEnabled || self.saveScheduled) return;
    self.saveScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.saveScheduled = NO;
        if (!strongSelf.persistEnabled) return;
        NSMutableArray *out = [NSMutableArray array];
        for (RBClipboardItem *item in strongSelf.history) {
            NSString *k = nil, *v = nil;
            if ([item.payload isKindOfClass:[NSString class]]) { k = @"t"; v = item.payload; }
            else if ([item.payload isKindOfClass:[NSURL class]]) { k = @"u"; v = [item.payload absoluteString]; }
            if (!k || v.length == 0) continue;   // images stay in memory only
            [out addObject:@{ @"k": k, @"v": v, @"p": @(item.pinned),
                              @"d": item.date ?: [NSDate date] }];
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSString *path = RBClipboardStorePath();
            if ([out writeToFile:path atomically:YES]) {
                [[NSFileManager defaultManager] setAttributes:@{ NSFilePosixPermissions: @0600 }
                                                 ofItemAtPath:path error:nil];
            }
        });
    });
}

// Pinned first (keeping their order), then the rest; enforce both caps and
// the image cap.
- (void)rbNormalizeHistory {
    NSMutableArray *pins = [NSMutableArray array], *rest = [NSMutableArray array];
    for (RBClipboardItem *item in self.history) {
        if (item.pinned && ![item.payload isKindOfClass:[UIImage class]]) {
            if (pins.count < kRBPinCap) [pins addObject:item];
            else { item.pinned = NO; [rest addObject:item]; }
        } else {
            item.pinned = NO;
            [rest addObject:item];
        }
    }
    while (rest.count > kRBHistoryCap) [rest removeLastObject];
    NSUInteger images = 0;
    for (NSInteger i = 0; i < (NSInteger)rest.count; i++) {
        if (![[rest[(NSUInteger)i] payload] isKindOfClass:[UIImage class]]) continue;
        if (++images > kRBImageCap) { [rest removeObjectAtIndex:(NSUInteger)i]; i--; }
    }
    [self.history removeAllObjects];
    [self.history addObjectsFromArray:pins];
    [self.history addObjectsFromArray:rest];
}

- (NSUInteger)rbPinnedCount {
    NSUInteger n = 0;
    for (RBClipboardItem *item in self.history) if (item.pinned) n++;
    return n;
}

#pragma mark - capture

// 0.6.9: SpringBoard never receives cross-process UIPasteboard notifications,
// so a low-frequency timer polls changeCount. Reading changeCount is a single
// integer read; the clipboard payload is only touched when it actually changed.
- (void)rbSetCaptureEnabled:(BOOL)enabled {
    if (enabled) {
        if (!self.pollTimer) {
            // Re-baseline so whatever was copied while paused is not recorded
            // as if it had just been copied.
            self.historyReady = NO;
            [self rbStartPolling];
        }
    } else if (self.pollTimer) {
        dispatch_source_cancel(self.pollTimer);
        self.pollTimer = nil;
    }
}

// 0.6.15: pasteboard types password managers and the system set on secrets
// (nspasteboard.org convention). Such items must never enter the history.
static BOOL RBClipboardIsConcealed(UIPasteboard *pb) {
    static NSSet<NSString *> *secret = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        secret = [NSSet setWithArray:@[
            @"org.nspasteboard.ConcealedType",
            @"org.nspasteboard.TransientType",
            @"org.nspasteboard.AutoGeneratedType",
            @"com.agilebits.onepassword",
        ]];
    });
    for (NSString *t in pb.pasteboardTypes) {
        if ([secret containsObject:t]) return YES;
    }
    return NO;
}

- (void)rbStartPolling {
    if (self.pollTimer) return;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    self.pollTimer = timer;
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC, 1 * NSEC_PER_SEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        __strong typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf rbPollPasteboard];
    });
    dispatch_resume(timer);
}

- (void)rbPollPasteboard {
    BOOL added = [self rbCaptureCurrent];
    if (added) [self rbRenderRows];
}

- (BOOL)rbCaptureCurrent {
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    NSInteger cc = pb.changeCount;
    if (self.historyReady && cc == self.lastChangeCount) return NO;
    self.historyReady = YES;
    self.lastChangeCount = cc;
    if (self.suppressCapture) {
        self.suppressCapture = NO;
        return NO;
    }
    if (RBClipboardIsConcealed(pb)) return NO;

    RBClipboardItem *item = nil;
    if (pb.hasStrings) {
        NSString *text = pb.string;
        if (text.length > 0) item = RBClipboardTextItem(text, nil);
    } else if (pb.hasImages) {
        UIImage *image = pb.image;
        if (image) {
            item = [[RBClipboardItem alloc] init];
            item.type = @"图片";
            CGFloat w = image.size.width * image.scale;
            CGFloat h = image.size.height * image.scale;
            item.detail = [NSString stringWithFormat:@"%.0f × %.0f", w, h];
            item.preview = @"图片内容";
            // An image has no cheap stable hash; size + pixel count is enough
            // to collapse consecutive duplicates of the same screenshot.
            item.fingerprint = [NSString stringWithFormat:@"i:%.0fx%.0f:%lu",
                                w, h, (unsigned long)(w * h)];
            item.payload = image;
            item.date = [NSDate date];
        }
    } else if (pb.hasURLs) {
        NSURL *url = pb.URL;
        if (url.absoluteString.length > 0) item = RBClipboardURLItem(url, nil);
    }
    if (!item.fingerprint) return NO;

    // 0.6.26: the same content anywhere in the list moves to the front of
    // the unpinned part (a pinned one just refreshes its time) instead of
    // being listed twice.
    for (NSUInteger i = 0; i < self.history.count; i++) {
        RBClipboardItem *old = self.history[i];
        if (![old.fingerprint isEqualToString:item.fingerprint]) continue;
        old.date = [NSDate date];
        if (!old.pinned) {
            [self.history removeObjectAtIndex:i];
            [self.history insertObject:old atIndex:[self rbPinnedCount]];
        }
        [self rbScheduleSave];
        return YES;
    }

    [self.history insertObject:item atIndex:[self rbPinnedCount]];
    [self rbNormalizeHistory];
    [self rbScheduleSave];
    return YES;
}

#pragma mark - rows

// height(N) = pad*2 + headerH + gap + N*rowH + (N-1)*gap.
- (NSUInteger)rbEffectiveRowLimit {
    NSUInteger total = self.history.count;
    if (total == 0) return 0;
    if (self.availableHeight <= 0) return MIN(total, kRBDefaultRowLimit);
    CGFloat pad = _styleCompact ? 9.0 : 12.0;
    CGFloat gap = _styleCompact ? 5.0 : 7.0;
    CGFloat rowH = _styleCompact ? 40.0 : 46.0;
    CGFloat headerH = _styleCompact ? 13.0 : 14.0;
    CGFloat fixed = pad * 2 + headerH + gap;
    CGFloat room = self.availableHeight - fixed;
    if (room <= 0) return 1;
    NSUInteger cap = (NSUInteger)floor((room + gap) / (rowH + gap));
    if (cap < 1) cap = 1;
    if (cap > kRBDefaultRowLimit) cap = kRBDefaultRowLimit;
    return MIN(total, cap);
}

- (void)rbRenderRows {
    if (!self.contentStack) return;
    for (UIControl *c in self.rowControls) {
        [c removeFromSuperview];
    }
    [self.rowControls removeAllObjects];

    if (self.history.count == 0) {
        if (!self.hintLabel) {
            self.hintLabel = [[UILabel alloc] init];
            self.hintLabel.numberOfLines = 1;
            self.hintLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            self.hintLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.52];
            self.hintLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
            self.hintLabel.userInteractionEnabled = NO;
        }
        self.hintLabel.text = @"复制内容后会显示在这里，点按任一历史即可回填";
        [self.contentStack addArrangedSubview:self.hintLabel];
    } else {
        if (self.hintLabel.superview == self.contentStack) {
            [self.hintLabel removeFromSuperview];
        }
        NSUInteger limit = [self rbEffectiveRowLimit];
        for (NSUInteger i = 0; i < limit; i++) {
            RBClipboardItem *item = self.history[i];
            UIControl *row = [self rbRowForItem:item index:i];
            [self.contentStack addArrangedSubview:row];
            [self.rowControls addObject:row];
        }
    }
    self.countLabel.text = self.history.count
        ? [NSString stringWithFormat:@"%lu 条", (unsigned long)self.history.count]
        : @"";
    [self rbUpdateClearButton];
}

// Each row deliberately reuses 'RDB5' so the container's hitTest whitelist and
// 0.6.7's card-region touch arming cover it with no change to Tweak.xm.
- (UIControl *)rbRowForItem:(RBClipboardItem *)item index:(NSUInteger)index {
    UIControl *row = [[UIControl alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.tag = kRBClipboardTag;
    row.userInteractionEnabled = YES;
    row.backgroundColor = RBThemeTileFill();
    row.layer.cornerRadius = 7;
    row.layer.cornerCurve = kCACornerCurveContinuous;
    [row addTarget:self action:@selector(rbTouchDown:) forControlEvents:UIControlEventTouchDown];
    [row addTarget:self action:@selector(rbRowTapped:)
          forControlEvents:UIControlEventTouchUpInside];
    [row addTarget:self action:@selector(rbScheduleDisarm)
          forControlEvents:(UIControlEventTouchCancel | UIControlEventTouchUpOutside)];

    // 0.6.10: long-press opens a full-content preview. The recognizer keeps its
    // default cancelsTouchesInView=YES, so a fired long-press cancels the
    // UIControl tracking and the row cannot also fire its restore action.
    UILongPressGestureRecognizer *press =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(rbRowLongPress:)];
    press.minimumPressDuration = 0.45;
    press.allowableMovement = 12.0;
    [row addGestureRecognizer:press];

    UILabel *typeL = [[UILabel alloc] init];
    typeL.font = [UIFont systemFontOfSize:(_styleCompact ? 10 : 11) weight:UIFontWeightSemibold];
    typeL.adjustsFontSizeToFitWidth = YES;
    typeL.minimumScaleFactor = 0.7;
    // 0.6.26: a pinned row shows a pin in the card's accent colour.
    if (item.pinned) {
        NSTextAttachment *pin = [[NSTextAttachment alloc] init];
        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:(_styleCompact ? 10 : 11)
                                                            weight:UIFontWeightSemibold];
        pin.image = [[UIImage systemImageNamed:@"pin.fill" withConfiguration:cfg]
                     imageWithTintColor:[UIColor systemTealColor]
                          renderingMode:UIImageRenderingModeAlwaysOriginal];
        typeL.attributedText = pin.image
            ? [NSAttributedString attributedStringWithAttachment:pin]
            : [[NSAttributedString alloc] initWithString:@"置顶"];
        typeL.textColor = [UIColor systemTealColor];
    } else {
        typeL.text = item.type;
        typeL.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.66];
    }
    typeL.textAlignment = NSTextAlignmentCenter;
    [typeL setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [typeL setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *previewL = [[UILabel alloc] init];
    previewL.text = item.preview;
    previewL.numberOfLines = 1;
    previewL.lineBreakMode = NSLineBreakByTruncatingTail;
    previewL.font = [UIFont systemFontOfSize:(_styleCompact ? 12 : 13) weight:UIFontWeightRegular];
    previewL.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.94];

    UILabel *timeL = [[UILabel alloc] init];
    timeL.text = RBClipboardTimeText(item.date);
    timeL.font = [UIFont systemFontOfSize:10 weight:UIFontWeightRegular];
    timeL.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.50];
    [timeL setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *line = [[UIStackView alloc] initWithArrangedSubviews:@[typeL, previewL, timeL]];
    line.axis = UILayoutConstraintAxisHorizontal;
    line.alignment = UIStackViewAlignmentCenter;
    line.spacing = 8;
    line.translatesAutoresizingMaskIntoConstraints = NO;
    line.userInteractionEnabled = NO;
    [row addSubview:line];

    CGFloat inset = _styleCompact ? 8.0 : 10.0;
    [NSLayoutConstraint activateConstraints:@[
        [line.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:inset],
        [line.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-inset],
        [line.topAnchor constraintEqualToAnchor:row.topAnchor constant:4],
        [line.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-4],
        [typeL.widthAnchor constraintEqualToConstant:(_styleCompact ? 30 : 34)],
    ]];
    [row setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [row setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    objc_setAssociatedObject(row, "rbIndex", @(index), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return row;
}

#pragma mark - restore

- (void)rbRestoreAtIndex:(NSUInteger)index {
    if (index >= self.history.count) return;
    RBClipboardItem *item = self.history[index];
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    if ([item.payload isKindOfClass:[NSString class]]) {
        pb.string = (NSString *)item.payload;
    } else if ([item.payload isKindOfClass:[UIImage class]]) {
        pb.image = (UIImage *)item.payload;
    } else if ([item.payload isKindOfClass:[NSURL class]]) {
        pb.URL = (NSURL *)item.payload;
    }
    self.suppressCapture = YES;
    self.lastChangeCount = pb.changeCount;

    [self rbScheduleDisarm];
}

- (void)rbRowTapped:(UIControl *)sender {
    NSNumber *n = objc_getAssociatedObject(sender, "rbIndex");
    if (n) [self rbRestoreAtIndex:n.unsignedIntegerValue];
}

#pragma mark - preview

- (void)rbRowLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    NSNumber *n = objc_getAssociatedObject(gesture.view, "rbIndex");
    if (!n) return;
    [self rbShowPreviewAtIndex:n.unsignedIntegerValue];
}

// The overlay is mounted on the host window rather than the Reachability
// container: the container's hitTest only forwards whitelisted tags, so a
// preview living inside it would swallow nothing and the tap-to-close gesture
// would fall through to the deck.
- (void)rbShowPreviewAtIndex:(NSUInteger)index {
    if (index >= self.history.count) return;
    UIWindow *win = self.view.window;
    if (!win) { return; }
    RBClipboardItem *item = self.history[index];
    [self rbDismissPreview:NO];
    RBPrivacyArmInteraction();

    // 0.6.29: a UIControl backdrop instead of a tap recognizer; recognizers do
    // not start in this window, control tracking does.
    UIControl *overlay = [[UIControl alloc] initWithFrame:win.bounds];
    overlay.tag = kRBClipOverlayTag;
    overlay.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.userInteractionEnabled = YES;
    [overlay addTarget:self action:@selector(rbPreviewBackdrop:) forControlEvents:UIControlEventTouchUpInside];

    // 0.6.12: pin the panel to the top of the usable area. Under Reachability
    // the whole interface is shifted down, so the top of the screen is empty
    // wallpaper -- the safest place for a preview, since the deck and the
    // bottom edge can never cover it. The panel grows downward from here and
    // scrolls internally if the content is taller than the remaining room.
    UIEdgeInsets safe = win.safeAreaInsets;
    if (safe.top < 1.0 && self.view.safeAreaInsets.top > 1.0) safe = self.view.safeAreaInsets;
    if (safe.top < 1.0) safe.top = 44.0;
    if (safe.bottom < 1.0) safe.bottom = 20.0;
    CGFloat panelTop = safe.top + 6.0;
    CGFloat panelBottomLimit = win.bounds.size.height - safe.bottom - 8.0;
    CGFloat availH = MAX(panelBottomLimit - panelTop, 180.0);
    CGFloat maxW = win.bounds.size.width - 56.0;
    if (maxW < 200.0) maxW = win.bounds.size.width - 24.0;
    CGFloat pad = 16.0;
    CGFloat contentY = 12.0 + 20.0 + 10.0;
    CGFloat contentW = maxW - pad * 2;
    // 0.6.26: an action bar sits under the content.
    CGFloat barH = 34.0, barGap = 12.0;
    CGFloat imgMaxH = MAX(availH * 0.55 - barH - barGap, 80.0);
    CGFloat textMaxH = MAX(availH * 0.70 - barH - barGap, 60.0);

    UIView *panel = [[UIView alloc] initWithFrame:CGRectZero];
    panel.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.98];
    panel.layer.cornerRadius = 20.0;
    panel.layer.cornerCurve = kCACornerCurveContinuous;
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.22].CGColor;
    panel.clipsToBounds = YES;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(pad, 12.0, contentW, 20.0)];
    title.text = [NSString stringWithFormat:@"%@%@ · %@", item.pinned ? @"置顶 · " : @"",
                  item.type, RBClipboardTimeText(item.date)];
    title.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    title.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.66];
    [panel addSubview:title];

    CGFloat panelH = contentY + pad;
    UIImage *image = ([item.payload isKindOfClass:[UIImage class]]) ? (UIImage *)item.payload : nil;
    if (image) {
        CGFloat iw = image.size.width * image.scale;
        CGFloat ih = image.size.height * image.scale;
        if (iw < 1) iw = 1;
        if (ih < 1) ih = 1;
        CGFloat scale = MIN(contentW / iw, imgMaxH / ih);
        CGSize fit = CGSizeMake(iw * scale, ih * scale);
        UIImageView *iv = [[UIImageView alloc] initWithImage:image];
        iv.contentMode = UIViewContentModeScaleAspectFit;
        iv.frame = CGRectMake(pad + (contentW - fit.width) / 2.0, contentY,
                              fit.width, fit.height);
        [panel addSubview:iv];
        panelH = contentY + fit.height + pad;
    } else {
        NSString *text = nil;
        if ([item.payload isKindOfClass:[NSString class]]) {
            text = (NSString *)item.payload;
        } else if ([item.payload isKindOfClass:[NSURL class]]) {
            text = [(NSURL *)item.payload absoluteString];
        }
        text = text ?: @"";
        UIFont *font = [UIFont systemFontOfSize:15];
        CGRect r = [text boundingRectWithSize:CGSizeMake(contentW, CGFLOAT_MAX)
                                      options:NSStringDrawingUsesLineFragmentOrigin
                                   attributes:@{NSFontAttributeName: font}
                                      context:nil];
        CGFloat rawH = ceil(r.size.height) + 6.0;
        CGFloat textH = MIN(MAX(rawH, 30.0), textMaxH);
        UITextView *tv = [[UITextView alloc] initWithFrame:CGRectMake(pad, contentY, contentW, textH)];
        tv.backgroundColor = [UIColor clearColor];
        tv.textColor = [UIColor whiteColor];
        tv.font = font;
        tv.editable = NO;
        tv.selectable = NO;
        tv.scrollEnabled = (rawH > textMaxH);
        tv.textContainerInset = UIEdgeInsetsZero;
        tv.textContainer.lineFragmentPadding = 0;
        tv.text = text;
        [panel addSubview:tv];
        panelH = contentY + textH + pad;
    }

    // 0.6.26: action bar. Contextual actions first, then the usual three.
    NSMutableArray<NSNumber *> *acts = [NSMutableArray array];
    if (item.code.length) [acts addObject:@(RBClipActionCode)];
    if (item.openURL) [acts addObject:@(RBClipActionOpen)];
    if (item.phone.length) [acts addObject:@(RBClipActionCall)];
    [acts addObject:@(RBClipActionRestore)];
    if (![item.payload isKindOfClass:[UIImage class]]) [acts addObject:@(RBClipActionPin)];
    [acts addObject:@(RBClipActionDelete)];
    UIStackView *bar = [[UIStackView alloc] initWithFrame:
                        CGRectMake(pad, panelH - pad + barGap, contentW, barH)];
    bar.axis = UILayoutConstraintAxisHorizontal;
    bar.distribution = UIStackViewDistributionFillEqually;
    bar.spacing = 6.0;
    for (NSNumber *a in acts) {
        RBClipAction act = (RBClipAction)a.integerValue;
        NSString *t = @"";
        switch (act) {
            case RBClipActionRestore: t = @"回填"; break;
            case RBClipActionPin:     t = item.pinned ? @"取消置顶" : @"置顶"; break;
            case RBClipActionDelete:  t = @"删除"; break;
            case RBClipActionOpen:    t = @"打开链接"; break;
            case RBClipActionCall:    t = @"拨打"; break;
            case RBClipActionCode:    t = @"复制验证码"; break;
        }
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.tag = kRBClipActionBase + act;
        [b setTitle:t forState:UIControlStateNormal];
        UIColor *fg = (act == RBClipActionDelete) ? [UIColor systemRedColor] : [UIColor whiteColor];
        [b setTitleColor:fg forState:UIControlStateNormal];
        [b setTitleColor:[fg colorWithAlphaComponent:0.5] forState:UIControlStateHighlighted];
        b.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        b.titleLabel.adjustsFontSizeToFitWidth = YES;
        b.titleLabel.minimumScaleFactor = 0.75;
        b.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
        b.layer.cornerRadius = 9.0;
        b.layer.cornerCurve = kCACornerCurveContinuous;
        [b addTarget:self action:@selector(rbPreviewAction:) forControlEvents:UIControlEventTouchUpInside];
        [bar addArrangedSubview:b];
    }
    [panel addSubview:bar];
    panelH += barGap + barH;
    self.previewItem = item;

    if (panelH > availH) panelH = availH;
    panel.frame = CGRectMake((win.bounds.size.width - maxW) / 2.0, panelTop,
                             maxW, panelH);
    [overlay addSubview:panel];
    [win addSubview:overlay];
    self.previewOverlay = overlay;
    RBClipPreviewOverlay = overlay;

    overlay.alpha = 0.0;
    panel.transform = CGAffineTransformMakeScale(0.94, 0.94);
    [UIView animateWithDuration:0.18
                          delay:0
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        overlay.alpha = 1.0;
        panel.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)rbPreviewAction:(UIButton *)sender {
    RBClipAction act = (RBClipAction)(sender.tag - kRBClipActionBase);
    RBClipboardItem *item = self.previewItem;
    self.previewItem = nil;
    [self rbDismissPreview:YES];
    NSUInteger index = item ? [self.history indexOfObjectIdenticalTo:item] : NSNotFound;
    if (index == NSNotFound) return;
    switch (act) {
        case RBClipActionRestore:
            [self rbRestoreAtIndex:index];
            break;
        case RBClipActionCode: {
            UIPasteboard *pb = [UIPasteboard generalPasteboard];
            pb.string = item.code;
            self.suppressCapture = YES;
            self.lastChangeCount = pb.changeCount;
            break;
        }
        case RBClipActionPin:
            if (!item.pinned && [self rbPinnedCount] >= kRBPinCap) break;
            item.pinned = !item.pinned;
            [self.history removeObjectAtIndex:index];
            // Newly pinned goes to the top; unpinned goes to the top of the rest.
            [self.history insertObject:item atIndex:(item.pinned ? 0 : [self rbPinnedCount])];
            [self rbNormalizeHistory];
            [self rbScheduleSave];
            [self rbRenderRows];
            break;
        case RBClipActionDelete:
            [self.history removeObjectAtIndex:index];
            [self rbScheduleSave];
            [self rbRenderRows];
            break;
        case RBClipActionOpen:
            RBCollapseAndOpenURL(item.openURL);
            break;
        case RBClipActionCall: {
            NSCharacterSet *keep = [NSCharacterSet characterSetWithCharactersInString:@"+0123456789"];
            NSString *digits = [[item.phone componentsSeparatedByCharactersInSet:keep.invertedSet]
                                componentsJoinedByString:@""];
            NSURL *u = digits.length ? [NSURL URLWithString:[@"tel:" stringByAppendingString:digits]] : nil;
            if (u) RBCollapseAndOpenURL(u);
            break;
        }
    }
}

// 0.6.26: header "清空" clears everything but pinned items. First tap arms
// ("确认清空"), a second tap within 2.5s clears.
- (void)rbClearTapped:(UIButton *)sender {
    (void)sender;
    if (!self.clearArmed) {
        self.clearArmed = YES;
        [self.clearButton setTitle:@"确认清空" forState:UIControlStateNormal];
        [self.clearButton setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(self) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.clearArmed) return;
            strongSelf.clearArmed = NO;
            [strongSelf rbUpdateClearButton];
        });
    } else {
        self.clearArmed = NO;
        NSIndexSet *drop = [self.history indexesOfObjectsPassingTest:
                            ^BOOL(RBClipboardItem *it, NSUInteger i, BOOL *stop) {
            (void)i; (void)stop;
            return !it.pinned;
        }];
        [self.history removeObjectsAtIndexes:drop];
        [self rbScheduleSave];
        [self rbRenderRows];
    }
    [self rbScheduleDisarm];
}

- (void)rbUpdateClearButton {
    if (!self.clearButton) return;
    BOOL any = (self.history.count > [self rbPinnedCount]);
    self.clearButton.hidden = !any;
    if (!self.clearArmed) {
        [self.clearButton setTitle:@"清空" forState:UIControlStateNormal];
        [self.clearButton setTitleColor:[[UIColor whiteColor] colorWithAlphaComponent:0.62]
                               forState:UIControlStateNormal];
    }
}

- (void)rbPreviewBackdrop:(UIControl *)sender {
    (void)sender;
    [self rbDismissPreview:YES];
}

- (void)rbPreviewTapped:(UITapGestureRecognizer *)gesture {
    (void)gesture;
    [self rbDismissPreview:YES];
}

- (void)rbDismissPreview:(BOOL)animated {
    UIView *overlay = self.previewOverlay;
    if (!overlay) return;
    self.previewOverlay = nil;
    if (RBClipPreviewOverlay == overlay) RBClipPreviewOverlay = nil;
    if (!animated) {
        [overlay removeFromSuperview];

        return;
    }
    [UIView animateWithDuration:0.15
                     animations:^{ overlay.alpha = 0.0; }
                     completion:^(BOOL finished) {
        (void)finished;
        [overlay removeFromSuperview];
    }];

    [self rbScheduleDisarm];
}

#pragma mark - interaction

- (void)rbTouchDown:(UIControl *)sender {
    (void)sender;
    RBPrivacyArmInteraction();
}

- (void)rbScheduleDisarm {
    __weak typeof(self) weakSelf = self;
    NSUInteger gen = RBPrivacyInteractionGeneration();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        // A long-press preview arms suppression, then the release fires
        // TouchCancel -> this method. Without re-arming, the panel would close
        // ~0.35s later while the preview is still up, so keep the flag alive
        // and check again until the overlay is gone.
        if (strongSelf.previewOverlay) {
            RBPrivacyArmInteraction();
            [strongSelf rbScheduleDisarm];
            return;
        }
        RBPrivacyCancelInteractionIfCurrent(gen);
    });
}

#pragma mark - view

- (void)buildView {
    CGFloat pad = _styleCompact ? 9 : 12;
    CGFloat gap = _styleCompact ? 5 : 7;

    UIView *root = [[UIView alloc] initWithFrame:CGRectZero];
    root.translatesAutoresizingMaskIntoConstraints = NO;
    // 0.6.18: surface comes from the shared theme (glass or flat).
    RBThemeStyleCardRoot(root, _styleOpacity, _styleCorner, _styleBorder);
    root.tag = kRBClipboardTag;
    root.userInteractionEnabled = YES;
    [root setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [root setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    self.view = root;

    self.contentStack = [[UIStackView alloc] init];
    self.contentStack.axis = UILayoutConstraintAxisVertical;
    self.contentStack.spacing = gap;
    self.contentStack.alignment = UIStackViewAlignmentFill;
    self.contentStack.translatesAutoresizingMaskIntoConstraints = NO;
    self.contentStack.userInteractionEnabled = YES;
    [root addSubview:self.contentStack];

    [NSLayoutConstraint activateConstraints:@[
        [self.contentStack.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:pad],
        [self.contentStack.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-pad],
        [self.contentStack.topAnchor constraintEqualToAnchor:root.topAnchor constant:pad],
        [root.heightAnchor constraintEqualToAnchor:self.contentStack.heightAnchor constant:pad * 2],
        [self.contentStack.heightAnchor constraintGreaterThanOrEqualToConstant:36],
    ]];

    UIStackView *headerRow = [[UIStackView alloc] init];
    headerRow.axis = UILayoutConstraintAxisHorizontal;
    headerRow.alignment = UIStackViewAlignmentCenter;
    headerRow.spacing = 8;
    headerRow.userInteractionEnabled = YES;

    UILabel *header = [[UILabel alloc] init];
    RBThemeStyleHeader(header, @"剪贴板历史", @"doc.on.clipboard.fill", [UIColor systemTealColor], _styleCompact);
    [header setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [headerRow addArrangedSubview:header];

    self.countLabel = [[UILabel alloc] init];
    self.countLabel.textAlignment = NSTextAlignmentRight;
    self.countLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.62];
    self.countLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
    [self.countLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                     forAxis:UILayoutConstraintAxisHorizontal];
    [headerRow addArrangedSubview:self.countLabel];

    // 0.6.26: clear button. 'RDB5' so the container's hitTest lets it through.
    UIButton *clear = [UIButton buttonWithType:UIButtonTypeCustom];
    clear.tag = kRBClipboardTag;
    clear.titleLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    [clear setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [clear setContentCompressionResistancePriority:UILayoutPriorityRequired
                                           forAxis:UILayoutConstraintAxisHorizontal];
    [clear addTarget:self action:@selector(rbTouchDown:) forControlEvents:UIControlEventTouchDown];
    [clear addTarget:self action:@selector(rbClearTapped:) forControlEvents:UIControlEventTouchUpInside];
    [clear addTarget:self action:@selector(rbScheduleDisarm)
    forControlEvents:(UIControlEventTouchCancel | UIControlEventTouchUpOutside)];
    [headerRow addArrangedSubview:clear];
    self.clearButton = clear;
    self.clearArmed = NO;
    [self rbUpdateClearButton];
    [self.contentStack addArrangedSubview:headerRow];
}

@end
