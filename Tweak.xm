#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <stdlib.h>
#import <string.h>
#import "RBCardProtocol.h"
#import "RBPrivacyCard.h"
#import "RBClipboardCard.h"
#import "RBNowPlayingCard.h"
#import "RBAppLauncherCard.h"
#import "RBQuickControlsCard.h"
#import "RBTheme.h"

// 0.6.18: a handful of lines for the swipe / dismiss path only, so a field
// report can say which side won. Read with: oslog | grep ReachDeck
// 0.6.19: also appended to ~/Documents/ReachDeck.log (= /var/mobile/Documents)
// so a field report needs only Filza, not a live terminal.
static void RDLogLine(NSString *line) {
    NSLog(@"[ReachDeck] %@", line);
    static dispatch_queue_t q;
    static NSDateFormatter *df;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("reachdeck.log", DISPATCH_QUEUE_SERIAL);
        df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss.SSS";
    });
    NSString *stamp = [df stringFromDate:[NSDate date]];
    dispatch_async(q, ^{
        NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/ReachDeck.log"];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if (!attrs || [attrs fileSize] > 256 * 1024) {
            [fm createFileAtPath:path contents:[NSData data] attributes:nil];
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) return;
        [fh seekToEndOfFile];
        [fh writeData:[[NSString stringWithFormat:@"%@ %@\n", stamp, line]
                          dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    });
}
#define RDLog(fmt, ...) RDLogLine([NSString stringWithFormat:fmt, ##__VA_ARGS__])

// ============================================================================
// ReachDeck — pluggable HUD for the Reachability window's empty half.
//
// Mount point and reachability-forcing hooks are adapted from ReachPlayer 2.6
// (nahtedetihw/ReachPlayer), which is proven on iOS 13-16.4.
// Privacy data source is SpringBoard's own SBSensorActivityDataProvider, whose
// interface was verified from runtime headers and whose presence on iOS 16.4.1
// was measured by maybeDazy/Tweaks (the six indicator UI classes are NOT there —
// do not hook them).
//
// Design rules carried over from the project's hard-won conventions:
//  - Every private class is guarded by objc_getClass() before %init.
//  - Avoid every deprecated window-access API; CI compiles with -Werror.
//  - Sensor data is read passively; we NEVER swallow _handleNewDomainData:
//    (calling %orig unconditionally) so we cannot break the native privacy dot.
//  - SAFE MODE FIX (0.0.2): %ctor only reads plain data and installs hooks.
//    No UIView / UIStackView / UILabel / UIColor / UIFont / Auto Layout object
//    may be constructed before UIApplication is ready. Cards stay state-only
//    until the first Reachability presentation builds their UI lazily.
// ============================================================================

#define RB_NOTIFY "com.zlhkf.ReachDeck.settings"

// Check the DIRECTORY, not the file: on a fresh install the plist does not exist
// yet, and probing the file would wrongly fall through to /var/jb (which is not
// the roothide jbroot and does not exist), silently losing every setting write.
#define RBPlistPath ([[NSFileManager defaultManager] fileExistsAtPath:@"/var/mobile/Library/Preferences"] ? @"/var/mobile/Library/Preferences/com.zlhkf.ReachDeck.plist" : @"/var/jb/var/mobile/Library/Preferences/com.zlhkf.ReachDeck.plist")

static RBPrivacyCard *privacyCard = nil;
static RBClipboardCard *clipboardCard = nil;
static RBNowPlayingCard *nowPlayingCard = nil;
// 0.5.1: dock apps card -- the four icons sitting in the Dock, one tap to launch.
static RBAppLauncherCard *dockAppsCard = nil;
// 0.6.0: quick controls card — flashlight / ringer / low power / dark / orient lock / lock.
static RBQuickControlsCard *quickCard = nil;
static BOOL rbEnabled = YES;
static BOOL rbCardPrivacy = YES;
static BOOL rbCardClipboard = YES;
static BOOL rbCardNowPlaying = YES;
static BOOL rbCardDockApps = YES;
static BOOL rbCardQuick = YES;
// 0.5.2: bundle IDs picked in Settings. Empty or nil means "follow the dock",
// which is why the dock path had to stay: an unconfigured install must keep
// working after the upgrade without anyone opening Settings.
static NSArray *rbCustomApps = nil;
// 0.6.6: user-defined card order — an array of rbIdentifier strings written by
// the Settings order page. Empty/nil keeps the historical rbPriority order, so
// an upgrade (or a hand-edited/partial plist) can never break the deck.
static NSArray<NSString *> *rbCardOrder = nil;
static BOOL rbHideSystemServices = NO;
static BOOL rbCardAtBottom = YES;         // 0.2.1: derived from cardAtTop (default off => bottom)
// 0.2.19 style: defaults reproduce the pre-style look exactly.
static CGFloat rbStyleOpacity = 0.72;
// 0.6.16: card material. YES (default) = frosted glass over the wallpaper,
// NO = the original flat black card. Settings key cardStyle: 0 glass, 1 solid.
static BOOL rbStyleGlass = YES;
static CGFloat rbStyleCorner = 16;
static CGFloat rbStyleBorder = 1;         // 0.2.20: white border width (0..3)
static BOOL rbStyleCompact = NO;
static NSArray<id<RBCard>> *rbCards = nil;
static UIView *rbContainer = nil;        // container mounted inside _topWallpaperEffectView
static UIView *rbStickyRow = nil;        // ReachPlayer emptyView trick: keep down/up on one view
static NSUInteger rbCurrentCardIndex = 0; // 0.3.0: deck selection
static NSArray<id<RBCard>> *rbSortedCards = nil;
// 0.6.8: privacy card auto-pop. When on, a privacy card with content takes
// over the deck no matter which card the user is on; when its content clears,
// the deck returns to the card the user last picked by hand.
static BOOL rbPrivacyAutoPop = NO;               // off by default: upgrade-safe
static NSUInteger rbUserChosenCardIndex = 0;     // last card the user selected
static BOOL rbPrivacyPopping = NO;               // currently showing the privacy takeover
static BOOL rbPrivacyPopSuspended = NO;          // user took over during this content cycle
// 0.6.2: monotonic switch token. Bumped on every card switch so a fade from a
// PREVIOUS switch cannot write alpha/transform back onto the current card when
// it finishes late. This is the core of the rapid-tap overlap/offset fix.
static NSUInteger rbSwitchGeneration = 0;
// 0.6.16: direction of the switch about to happen. 0 = the classic fade/scale
// (grabber tap, privacy pop), +1 = incoming slides in from the right (swiped
// left, "next"), -1 = from the left. Consumed and zeroed by rbShowCardAtIndex:.
static NSInteger rbSwitchSlide = 0;
// 0.3.3 card stack, "grabber + depth":
//   rear card   decorative card behind the front one (never interactive); it is
//               a plain rounded rect on purpose -- a real card view would bring
//               its own rows and hitTest and steal touches from underneath
//   rbPeekTap   the grabber pill, sitting ENTIRELY on the rear band at its left
//               edge (0.3.5: it used to straddle the shared edge, centred)
//   rbPeekLabel next card's short name inside that pill
// 0.3.5: 14 -> 22. The pill is 15pt tall and must not cross the seam, so the
// band has to be tall enough to host it with ~3.5pt of padding above and below.
static CGFloat const kRBPeekOffset = 22.0; // how far the rear card sticks out
static UIControl *rbPeekTap = nil;
static UILabel *rbPeekLabel = nil;
// 0.4.0: page dots on the band's right side. The pill only says "tap for the
// next card", which stops being enough at three cards -- you cannot tell where
// you are in the cycle, so the dots carry the position and the pill keeps the
// action. Decorative only: never tagged, never interactive.
static UIStackView *rbPeekDots = nil;
// 0.3.1: geometry the deck is allowed to occupy on the current presentation.
// Kept as statics because viewDidAppear re-measures after the reachability
// animation settles (at viewWillAppear the host is not in a window yet).
static UIStackView *rbStackView = nil;
static NSLayoutConstraint *rbStackTopConstraint = nil;
// 0.6.7: keep the center-Y constraint so a single card (quick controls, which
// grew to nine tiles) can sit lower without moving every other card.
static NSLayoutConstraint *rbStackCenterYConstraint = nil;
// 0.6.7: hitTest fires before any control's touchDown, so arming there beats
// the system's ~236ms dismiss callback. A generation token stops a stale
// release from disarming a newer interaction.
static NSUInteger rbCardArmGeneration = 0;
static void RBPrivacyArmCardRegion(void) {
    RBPrivacyArmInteraction();
    NSUInteger gen = ++rbCardArmGeneration;
    // 0.6.17: release only OUR arm. A swipe that starts on the card re-arms
    // at pan Began; the old unconditional cancel dropped that arm 0.5s into
    // the drag, and the system dismiss that followed closed Reachability.
    NSUInteger armGen = RBPrivacyInteractionGeneration();
    // 0.5s covers the system's ~236ms dismiss callback with margin, but still
    // lets a deliberate swipe-down (which starts OFF any card) close normally.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gen == rbCardArmGeneration) RBPrivacyCancelInteractionIfCurrent(armGen);
    });
}

// Rebuild the active card list from prefs. Cards are created once and reused; only
// membership changes. This keeps sensor state intact across preference toggles.
// NOTE: allocating a card is safe here (state only); its UI is built lazily.
static void RBRebuildCards(void) {
    NSMutableArray *cards = [NSMutableArray array];
    if (rbCardDockApps) {
        if (!dockAppsCard) dockAppsCard = [[RBAppLauncherCard alloc] init];
        [dockAppsCard rbSetCustomTargets:rbCustomApps];
        [cards addObject:dockAppsCard];
    }
    if (rbCardQuick) {
        if (!quickCard) quickCard = [[RBQuickControlsCard alloc] init];
        [cards addObject:quickCard];
    }
    if (rbCardPrivacy) {
        if (!privacyCard) privacyCard = [[RBPrivacyCard alloc] init];
        [privacyCard setHideSystemServices:rbHideSystemServices];
        [cards addObject:privacyCard];
    }
    if (rbCardNowPlaying) {
        if (!nowPlayingCard) nowPlayingCard = [[RBNowPlayingCard alloc] init];
        [cards addObject:nowPlayingCard];
    }
    if (rbCardClipboard) {
        if (!clipboardCard) clipboardCard = [[RBClipboardCard alloc] init];
        [cards addObject:clipboardCard];
    }
    // 0.6.15: the card object outlives its switch (statics keep state across
    // toggles), so its 2s pasteboard poll used to keep running after the card
    // or the whole tweak was turned off. Stop it whenever it cannot be shown.
    if (clipboardCard) [clipboardCard rbSetCaptureEnabled:(rbEnabled && rbCardClipboard)];
    for (id<RBCard> card in cards) {
        if ([card respondsToSelector:@selector(setStyleOpacity:corner:border:compact:)]) {
            [card setStyleOpacity:rbStyleOpacity corner:rbStyleCorner
                           border:rbStyleBorder compact:rbStyleCompact];
        }
    }
    rbCards = [cards copy];
}

// 0.6.6: order the enabled cards. First come the identifiers the user placed
// in Settings' order page; anything not listed (a card switched on later, a
// partial/stale list) is appended in the original rbPriority order. That makes
// every state well-defined and keeps upgrades a no-op when cardOrder is empty.
static NSArray<id<RBCard>> *RBSortedCards(void) {
    NSMutableArray<id<RBCard>> *out = [NSMutableArray arrayWithCapacity:rbCards.count];
    if (rbCardOrder.count) {
        for (id item in rbCardOrder) {
            if (![item isKindOfClass:[NSString class]]) continue;
            for (id<RBCard> card in rbCards) {
                if ([[card rbIdentifier] isEqualToString:item]) {
                    [out addObject:card];
                    break;
                }
            }
        }
    }
    NSMutableArray<id<RBCard>> *rest = [rbCards mutableCopy];
    [rest removeObjectsInArray:out];
    [rest sortUsingComparator:^NSComparisonResult(id<RBCard> a, id<RBCard> b) {
        return [@(a.rbPriority) compare:@(b.rbPriority)];
    }];
    [out addObjectsFromArray:rest];

    return [out copy];
}

// 0.6.8: index of the privacy card in the current sorted deck (NSNotFound if
// it is disabled). Content is measured from allRows via rbContentCount, NOT the
// collapsed visible rows, so a 3-row peek still counts as "has content".
static NSUInteger RBPrivacyCardIndex(void) {
    if (!privacyCard || !rbSortedCards) return NSNotFound;
    for (NSUInteger i = 0; i < rbSortedCards.count; i++) {
        if (rbSortedCards[i] == privacyCard) return i;
    }
    return NSNotFound;
}
static BOOL RBPrivacyHasContent(void) {
    if (!privacyCard || ![privacyCard respondsToSelector:@selector(rbContentCount)]) return NO;
    return [privacyCard rbContentCount] > 0;
}

// Pure data read — safe from a dylib initializer: Foundation file I/O only,
// no UIKit and no class hooks.
static void RBReadPrefs(void) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:RBPlistPath];
    rbEnabled = d[@"enabled"] ? [d[@"enabled"] boolValue] : YES;
    rbCardPrivacy = d[@"cardPrivacy"] ? [d[@"cardPrivacy"] boolValue] : YES;
    rbCardNowPlaying = d[@"cardNowPlaying"] ? [d[@"cardNowPlaying"] boolValue] : YES;
    rbCardClipboard = d[@"cardClipboard"] ? [d[@"cardClipboard"] boolValue] : YES;
    rbCardDockApps = d[@"cardDockApps"] ? [d[@"cardDockApps"] boolValue] : YES;
    rbCardQuick = d[@"cardQuick"] ? [d[@"cardQuick"] boolValue] : YES;
    // 0.6.8: auto-pop the privacy card when it has content. Default NO so an
    // upgrade never changes an existing install's card order behaviour.
    rbPrivacyAutoPop = d[@"privacyAutoPop"] ? [d[@"privacyAutoPop"] boolValue] : NO;
    // 0.5.2: an array of bundle IDs from the app picker. Anything else (a stale
    // string from a downgrade, a plist edited by hand) is ignored rather than
    // passed on, so the card can never be handed a type it does not expect.
    id customList = d[@"cardCustomApps"];
    rbCustomApps = [customList isKindOfClass:[NSArray class]] ? [customList copy] : nil;
    // 0.6.6: card order from Settings. Only an array of strings is accepted;
    // each entry is matched against a card's rbIdentifier at sort time.
    id orderList = d[@"cardOrder"];
    rbCardOrder = [orderList isKindOfClass:[NSArray class]] ? [orderList copy] : nil;
    rbHideSystemServices = d[@"hideSystemServices"] ? [d[@"hideSystemServices"] boolValue] : NO;
    // 0.2.1: the UI switch is "cardAtTop" (off = bottom, the visible band on this
    // device). Honour the old cardAtBottom key too for users upgrading from 0.1.x.
    rbCardAtBottom = d[@"cardAtTop"] ? ![d[@"cardAtTop"] boolValue]
                   : (d[@"cardAtBottom"] ? [d[@"cardAtBottom"] boolValue] : YES);
    // 0.2.20: opacity slider now stores an INTEGER percentage (20..100). A value
    // <= 1.0 is the legacy 0.2.19 fractional format (0.72) -- migrate by treating
    // it as already-normalized. This keeps existing users' appearance identical.
    CGFloat op = d[@"cardOpacity"] ? [d[@"cardOpacity"] floatValue] : 72;
    CGFloat opFrac = (op <= 1.0) ? op : (op / 100.0);
    rbStyleOpacity = opFrac < 0.2 ? 0.2 : (opFrac > 1.0 ? 1.0 : opFrac);
    CGFloat cr = d[@"cardCorner"] ? [d[@"cardCorner"] floatValue] : 16;
    rbStyleCorner = cr < 0 ? 0 : (cr > 24 ? 24 : cr);
    CGFloat bd = d[@"cardBorder"] ? [d[@"cardBorder"] floatValue] : 1;
    rbStyleBorder = bd < 0 ? 0 : (bd > 3 ? 3 : bd);
    rbStyleCompact = d[@"cardCompact"] ? [d[@"cardCompact"] boolValue] : NO;
    rbStyleGlass = d[@"cardStyle"] ? ([d[@"cardStyle"] integerValue] == 0) : YES;
    RBThemeSetGlass(rbStyleGlass); // cards rebuild on the next RBRebuildCards
}

// Darwin callback. The Reachability view only exists while the window is up, so
// "immediate" means: next present builds from the new config. No respring needed.
// We never reach into the live view here — finding the reachability controller from
// a scene graph is fragile, and the next viewWillAppear already handles remounting.

static UIView *rbTopEffect = nil;
static id rbLiveController = nil;

// ============================================================================

// 0.6.20: swipe tracking state (driven by SBReachabilityWindow -sendEvent:).
static UITouch *rbTrackTouch = nil;
static CGPoint rbTrackStart;
static CGPoint rbTrackLastPt;
static CFAbsoluteTime rbTrackLastT = 0;
static CGFloat rbTrackVx = 0;
static BOOL rbTrackEngaged = NO;
static BOOL rbTrackVetoed = NO;
static BOOL rbDeckTouchDown = NO;      // a finger is on the deck right now
static BOOL rbSwallowControlActions = NO;
static BOOL rbTrackHasStart = NO;      // start is taken from the first move

// 0.6.15: one teardown for "the deck is gone" (disappear, disabled live, every
// card switched off live). Before, the live-disable path returned early from
// addRBContainer and left the old deck mounted until the panel closed.
static void RBUnmountDeck(void) {
    if (rbContainer) {
        // 0.6.19: who closed the panel. The top frames name the dismiss path.
        NSArray<NSString *> *st = [NSThread callStackSymbols];
        RDLog(@"deck unmount, stack:\n%@",
              [[st subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)18, st.count))]
                  componentsJoinedByString:@"\n"]);
    }
    rbStickyRow = nil;
    rbTrackTouch = nil;
    rbTrackEngaged = NO;
    rbDeckTouchDown = NO;
    rbSwallowControlActions = NO;
    rbPeekTap = nil;
    rbPeekLabel = nil;
    rbPeekDots = nil;
    rbStackView = nil;
    rbStackTopConstraint = nil;
    rbStackCenterYConstraint = nil;
    rbSortedCards = nil;
    if (rbContainer) { [rbContainer removeFromSuperview]; rbContainer = nil; }
}

static void RBReloadSettings(void) {
    RBReadPrefs();
    RBRebuildCards();
    // Rebuild in place while reachability is up; otherwise the next appear does it.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (rbLiveController && rbTopEffect) {
            [rbLiveController performSelector:@selector(addRBContainer)];
        }
    });
}

// Where the overlay lives. Three attempts settled this:
// 0.0.4/0.0.5 used _topWallpaperEffectView -> it sits at y=-749, off-screen (win=0).
// 0.0.8 borrowed the highest-level window -> another tweak's private window (1e11).
// 0.0.9 owned a window at UIWindowLevelAlert+20 -> correct card, but it outlived
// reachability, because that window has no lifecycle tie to reachability at all.
// The answer was in the 0.0.8 window dump the whole time: SBReachabilityWindow
// (level 1114) exists exactly as long as reachability does, and it is the surface
// reachability itself paints on. Mounting inside it makes show/hide automatic.
// ---- Private SpringBoard interfaces ----
@interface SBReachabilityManager : NSObject
+ (id)sharedInstance;
- (void)toggleReachability;
- (BOOL)reachabilityModeActive;
- (void)deactivateReachability;
- (void)_notifyObserversReachabilityYOffsetDidChange;
@end

@interface SBReachabilitySettings : NSObject
- (double)yOffsetFactor;
- (BOOL)allowOnAllDevices;
@end

@interface SBReachabilityBackgroundView : UIView
@end

@interface SBReachabilityWindow : UIWindow
@end

@class RBReachDeckPeekButton;

@interface SBReachabilityBackgroundViewController : UIViewController
- (void)addRBContainer;
- (void)rbPeekTouchDown:(RBReachDeckPeekButton *)sender;
- (void)rbPeekTouchUp:(RBReachDeckPeekButton *)sender;
- (void)rbPeekTouchCancel:(RBReachDeckPeekButton *)sender;
- (void)rbShowCardAtIndex:(NSUInteger)index;
- (void)rbPeekNameForIndex:(NSUInteger)index;
- (void)rbUpdatePeekDots;
- (void)rbUpdateUsableGeometry;
- (void)rbApplyCardOffset;
- (void)rbApplyPrivacyPop;
- (void)rbUserSwitchToIndex:(NSUInteger)index slide:(NSInteger)slide;
@end

// 0.6.16: owns the deck's horizontal swipe. A plain NSObject (not the hooked
// controller) so the recogniser's delegate never collides with whatever
// SpringBoard's own controller might implement.
@interface RBReachDeckSwipeHandler : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) SBReachabilityBackgroundViewController *controller;
@property (nonatomic, assign) NSUInteger startIndex;
- (void)handlePan:(UIPanGestureRecognizer *)pan;
- (void)rbSwipePhase:(NSInteger)phase tx:(CGFloat)tx vx:(CGFloat)vx host:(UIView *)host;
@end
static RBReachDeckSwipeHandler *rbSwipeHandler = nil;

// SBSensorActivityDataProvider — read-only, exact selectors we call.
@interface SBSensorActivityDataProvider : NSObject
- (NSSet *)activeCameraAndMicrophoneActivityAttributions;
- (NSSet *)activeAndRecentSensorActivityAttributions;
@end

// ============================================================================
#pragma mark - Card container

// 0.3.2: card-stack presentation. The card behind the front one only shows an
// 18pt sliver along the top edge; that sliver IS the switcher. It reuses the
// 'RDB4' tag the 0.3.0 rail used, so the hitTest bridge needs no new entry.
@interface RBReachDeckPeekButton : UIControl
@end
@implementation RBReachDeckPeekButton
@end

// 0.3.5: the front card's drop shadow.
// It cannot live on the card's own layer: every card root is clipsToBounds with
// a corner radius, so layer.shadow* is clipped away outright. A separate shadow
// HOST view would be worse -- it paints a blurred copy of the whole path,
// interior included, and at 20% card opacity that reads as the ghost rectangle
// 0.3.4 spent a build killing. So the shadow is drawn only where it is visible:
// a top-down dark gradient confined to the rear band, sitting between the band
// and the front card. Backing layer is the gradient itself, so it resizes with
// the view and no layoutSubviews bookkeeping is needed.
@interface RBReachDeckShadowView : UIView
@end
@implementation RBReachDeckShadowView
+ (Class)layerClass {
    return [CAGradientLayer class];
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.opaque = NO;
        CAGradientLayer *g = (CAGradientLayer *)self.layer;
        g.colors = @[
            (id)[[UIColor blackColor] colorWithAlphaComponent:0.00].CGColor,
            (id)[[UIColor blackColor] colorWithAlphaComponent:0.09].CGColor,
            (id)[[UIColor blackColor] colorWithAlphaComponent:0.20].CGColor,
            (id)[[UIColor blackColor] colorWithAlphaComponent:0.33].CGColor,
        ];
        g.locations = @[ @0.0, @0.42, @0.74, @1.0 ];
        g.startPoint = CGPointMake(0.5, 0.0);
        g.endPoint = CGPointMake(0.5, 1.0);
    }
    return self;
}
@end

// 0.6.17: the card peeking out behind. Field report: with the border on, the
// old layer border drew a closed rectangle -- its bottom edge ran along the
// seam and showed THROUGH the translucent front card, and its 0.5pt hairline
// never matched the front card's border width. The outline is now an open
// path (left side, top arc, right side) at the front card's width, so the
// band reads as the top of a real card tucked behind.
// 0.6.20: field report -- with glass on, the outline and the blur did not
// line up: the blur used CALayer's continuous corner, the outline circular
// arcs, inset by half a line. Fill and outline now come from ONE rounded-rect
// function, so they share the exact same curve.
@interface RBReachDeckRearView : UIView
@property (nonatomic, assign) CGFloat outlineRadius;
@property (nonatomic, assign) CGFloat outlineWidth;
@property (nonatomic, strong) UIColor *outlineColor;
/// How far the side lines run past the band's bottom so they meet the front
/// card's curved border instead of stopping in mid-air above it.
@property (nonatomic, assign) CGFloat outlineExtend;
@property (nonatomic, assign) BOOL useGlass;
@property (nonatomic, strong) UIColor *tintFill;
/// The front card's corner radius and how far the band is inset from it.
@property (nonatomic, assign) CGFloat frontRadius;
@property (nonatomic, assign) CGFloat frontInset;
@end
@implementation RBReachDeckRearView {
    UIView *_fill;
    UIView *_tint;
    CAShapeLayer *_fillMask;
    CAShapeLayer *_outline;
    CAShapeLayer *_outlineMask;
}
// Top-rounded rect with plain circular arcs. No implicit clamping: the caller
// passes the same radius family for fill and outline, so both curves agree.
static UIBezierPath *RBRearPath(CGRect r, CGFloat radius) {
    CGFloat x0 = CGRectGetMinX(r), y0 = CGRectGetMinY(r);
    CGFloat x1 = CGRectGetMaxX(r), y1 = CGRectGetMaxY(r);
    radius = MAX(0.0, MIN(radius, CGRectGetWidth(r) * 0.5));
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(x0, y1)];
    [p addLineToPoint:CGPointMake(x0, y0 + radius)];
    [p addArcWithCenter:CGPointMake(x0 + radius, y0 + radius) radius:radius
             startAngle:M_PI endAngle:M_PI * 1.5 clockwise:YES];
    [p addLineToPoint:CGPointMake(x1 - radius, y0)];
    [p addArcWithCenter:CGPointMake(x1 - radius, y0 + radius) radius:radius
             startAngle:M_PI * 1.5 endAngle:0 clockwise:YES];
    [p addLineToPoint:CGPointMake(x1, y1)];
    [p closePath];
    return p;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    CGFloat w = CGRectGetWidth(b), h = CGRectGetHeight(b);
    if (w < 1.0 || h < 1.0) return;
    self.backgroundColor = [UIColor clearColor];
    self.clipsToBounds = NO;

    // 0.6.20b: field report -- glass leaked at the two side seams. The band
    // stopped flat at the front card's top line, but the front card's corners
    // curve away there, leaving a sliver of band (or an empty notch) beside
    // each corner. Fill and outline now run down past the seam and are cut by
    // the front card's own silhouette, so they end exactly on its edge.
    CGFloat inset = MAX(self.frontInset, 0.0);
    CGFloat frontTop = h - 0.5; // the band overlaps the card by 0.5pt
    CGFloat fr = MAX(self.frontRadius, 0.0);
    CGFloat H = frontTop + MAX(fr, 4.0) + 2.0;
    UIBezierPath *front = [UIBezierPath bezierPathWithRoundedRect:
        CGRectMake(-inset, frontTop, w + inset * 2.0, H + fr + 40.0) cornerRadius:fr];
    CGRect area = CGRectMake(0, 0, w, H);

    if (!_fill) {
        if (self.useGlass) {
            _fill = [[UIVisualEffectView alloc] initWithEffect:
                [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        } else {
            _fill = [[UIView alloc] initWithFrame:CGRectZero];
        }
        _fill.userInteractionEnabled = NO;
        _tint = [[UIView alloc] initWithFrame:CGRectZero];
        _tint.userInteractionEnabled = NO;
        [self insertSubview:_fill atIndex:0];
        [self insertSubview:_tint aboveSubview:_fill];
        _fillMask = [CAShapeLayer layer];
        _fill.layer.mask = _fillMask;
    }
    _fill.frame = area;
    _tint.frame = area;
    _tint.backgroundColor = self.tintFill ?: [UIColor colorWithWhite:0 alpha:0.6];
    UIBezierPath *fillPath = RBRearPath(area, self.outlineRadius);
    [fillPath appendPath:front];
    fillPath.usesEvenOddFillRule = YES;
    _fillMask.frame = area;
    _fillMask.fillRule = kCAFillRuleEvenOdd;
    _fillMask.path = fillPath.CGPath;
    // The tint shares the exact shape (one layer can't mask two views).
    CAShapeLayer *tm = [CAShapeLayer layer];
    tm.frame = area;
    tm.fillRule = kCAFillRuleEvenOdd;
    tm.path = fillPath.CGPath;
    _tint.layer.mask = tm;

    if (self.outlineWidth <= 0.01) { [_outline removeFromSuperlayer]; _outline = nil; return; }
    if (!_outline) {
        _outline = [CAShapeLayer layer];
        _outline.fillColor = [UIColor clearColor].CGColor;
        _outlineMask = [CAShapeLayer layer];
        _outline.mask = _outlineMask;
        [self.layer addSublayer:_outline];
    }
    CGFloat lw = self.outlineWidth;
    CGFloat ins = lw * 0.5;
    _outline.frame = area;
    _outline.lineWidth = lw;
    _outline.strokeColor = (self.outlineColor ?: [UIColor whiteColor]).CGColor;
    // Concentric with the fill's edge, so the stroke sits right on the blur.
    _outline.path = RBRearPath(CGRectMake(ins, ins, w - lw, H), self.outlineRadius - ins).CGPath;
    // Everything except the front card: the sides stop on its border and the
    // closing bottom edge (inside the card) disappears.
    UIBezierPath *om = [UIBezierPath bezierPathWithRect:CGRectInset(area, -lw * 2.0, -lw * 2.0)];
    [om appendPath:front];
    _outlineMask.frame = area;
    _outlineMask.fillRule = kCAFillRuleEvenOdd;
    _outlineMask.path = om.CGPath;
}
@end

// The container spans the whole Reachability band, but only explicitly tagged
// card rows ('RDB1'), the long-press menu/overlay ('RDB2'), the show-all /
// collapse footer ('RDB3'), the card-stack sliver ('RDB4'), the clipboard card
// root ('RDB5'), the now-playing transport buttons ('RDB6'), the now-playing
// scrubber ('RDB7') and the empty-state "open music" button ('RDB8') consume
// touches. Everything else returns nil so Reachability gestures still pass
// through.
@interface RBReachDeckContainerView : UIView
@end
@implementation RBReachDeckContainerView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (!hit || hit == self) return nil;
    // 0.6.7: the system fires -deactivateReachability ~236ms after touch begin.
    // Only tagged controls armed the suppress flag before, so a tap on the
    // card's header/padding (still inside the visible card, no tag) let the
    // panel collapse. Arm on ANY touch landing inside the current card view;
    // the 0.5s TTL releases it well before a deliberate swipe-down gesture.
    id<RBCard> live = (rbCurrentCardIndex < rbSortedCards.count)
        ? rbSortedCards[rbCurrentCardIndex] : nil;
    UIView *liveView = live ? [live rbView] : nil;
    BOOL onLiveCard = liveView && (hit == liveView || [hit isDescendantOfView:liveView]);
    if (onLiveCard) {
        RBPrivacyArmCardRegion();
    }
    for (UIView *v = hit; v && v != self; v = v.superview) {
        // 'RDB1' row; 'RDB2' menu/overlay; 'RDB3' expand footer;
        // 'RDB4' card-stack sliver; 'RDB5' clipboard card root;
        // 'RDB6' now-playing transport button; 'RDB7' now-playing scrubber;
        // 'RDB8'..'RDB=' the empty-state music app buttons ('RDB8' + index, the
        // card caps them at four, the band leaves room for six);
        // 'RDBA'..'RDBK' the dock-apps card root ('RDBA') and its ten tiles
        // (0.5.5 raised the cap from eight to ten, so the range grew with it);
        // 'RDBL'..'RDBU' the quick-controls card root and its nine tiles
        // (0.6.4 raised the count from six to nine, so the range grew with it).
        if (v.tag == 0x52444231 || v.tag == 0x52444232 ||
            v.tag == 0x52444233 || v.tag == 0x52444234 ||
            v.tag == 0x52444235 || v.tag == 0x52444236 ||
            v.tag == 0x52444237 ||
            (v.tag >= 0x52444238 && v.tag <= 0x5244423D) ||
            (v.tag >= 0x52444241 && v.tag <= 0x5244424B) ||
            (v.tag >= 0x5244424C && v.tag <= 0x52444255)) return hit;
    }
    // 0.6.16: with two or more cards, an untagged spot on the live card (its
    // header, padding, an empty row) is still the card: keep the touch so a
    // swipe can start there. It was already armed above, so the system did
    // not dismiss on it before either.
    if (onLiveCard && rbSortedCards.count >= 2) return hit;
    return nil;
}
@end

// 0.6.18: reset SpringBoard's own reachability recognisers (the manager keeps
// them in ivars). Toggling enabled cancels one that is already tracking the
// finger, so a swipe that we have claimed can no longer turn into a dismiss.
static void RBCancelSystemReachabilityGestures(void) {
    Class mc = objc_getClass("SBReachabilityManager");
    id mgr = [mc respondsToSelector:@selector(sharedInstance)] ? [mc sharedInstance] : nil;
    if (!mgr) return;
    static BOOL logged = NO;
    for (Class c = object_getClass(mgr); c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned int n = 0;
        Ivar *ivars = class_copyIvarList(c, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;
            id val = object_getIvar(mgr, ivars[i]);
            if (![val isKindOfClass:[UIGestureRecognizer class]]) continue;
            UIGestureRecognizer *gr = (UIGestureRecognizer *)val;
            if (!logged) RDLog(@"system gesture ivar %s = %@ state=%ld",
                               ivar_getName(ivars[i]), NSStringFromClass([gr class]), (long)gr.state);
            if (gr.enabled) { gr.enabled = NO; gr.enabled = YES; }
        }
        free(ivars);
    }
    logged = YES;
}

static UIView *RBLiveCardView(void) {
    if (rbCurrentCardIndex >= rbSortedCards.count) return nil;
    return [rbSortedCards[rbCurrentCardIndex] rbView];
}

@implementation RBReachDeckSwipeHandler

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch {
    (void)g;
    if (rbSortedCards.count < 2) return NO;
    UIView *live = RBLiveCardView();
    UIView *tv = touch.view;
    if (!live || !tv || !(tv == live || [tv isDescendantOfView:live])) return NO;
    RDLog(@"swipe touch on %@", NSStringFromClass([tv class]));
    for (UIView *v = tv; v && v != live.superview; v = v.superview) {
        // The now-playing scrubber tracks horizontal drags itself, and an open
        // row menu owns its touches: never steal either.
        if (v.tag == 0x52444237 || v.tag == 0x52444232) return NO;
        if ([v isKindOfClass:[UISlider class]]) return NO;
    }
    return YES;
}

// 0.6.17 FIX (field: a left swipe closed Reachability and nothing moved).
// SpringBoard's own dismiss recogniser sits on the reachability window, i.e.
// above our container, so for a touch on the card both recognisers compete
// and the system one won, cancelled our pan and called deactivate. Make every
// recogniser OUTSIDE the deck wait for ours: a horizontal drag on the card is
// ours, anything else fails our shouldBegin at once and the system proceeds
// exactly as before (swipe up still dismisses).
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
    shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)other {
    (void)g;
    UIView *ov = other.view;
    if (!ov || !rbContainer) return NO;
    return !(ov == rbContainer || [ov isDescendantOfView:rbContainer]);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    (void)g; (void)other;
    return NO;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return YES;
    CGPoint v = [(UIPanGestureRecognizer *)g velocityInView:g.view];
    // Clearly horizontal only; anything vertical belongs to Reachability.
    return fabs(v.x) > fabs(v.y) * 1.3;
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIView *host = pan.view;
    if (!host) return;
    [self rbSwipePhase:pan.state
                    tx:[pan translationInView:host].x
                    vx:[pan velocityInView:host].x
                  host:host];
}

// 0.6.20: phases use UIGestureRecognizerState values, but the driver is now
// the window's own touch stream (see SBReachabilityWindow -sendEvent:), not a
// recogniser: the 0.6.19 log showed the pan receiving the touch and never
// beginning, because recognisers are gathered per window and the deck lives
// outside the window that owns the touch.
- (void)rbSwipePhase:(NSInteger)phase tx:(CGFloat)tx vx:(CGFloat)vx host:(UIView *)host {
    UIView *live = RBLiveCardView();
    if (!live || !host) return;
    CGFloat width = MAX(CGRectGetWidth(host.bounds), 1.0);

    switch (phase) {
        case UIGestureRecognizerStateBegan:
            RDLog(@"swipe began idx=%lu", (unsigned long)rbCurrentCardIndex);
            RBPrivacyArmInteraction();
            RBCancelSystemReachabilityGestures();
            self.startIndex = rbCurrentCardIndex;
            [live.layer removeAllAnimations];
            break;
        case UIGestureRecognizerStateChanged: {
            if (!RBPrivacyInteractionActive()) RBPrivacyArmInteraction(); // a long, slow drag
            if (rbCurrentCardIndex != self.startIndex) break; // switched under us (privacy pop)
            live.transform = CGAffineTransformMakeTranslation(tx, 0);
            live.alpha = MAX(0.35, 1.0 - fabs(tx) / width * 0.9);
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            BOOL fling = fabs(vx) > 600.0 && ((vx < 0) == (tx < 0));
            BOOL commit = phase == UIGestureRecognizerStateEnded &&
                          rbCurrentCardIndex == self.startIndex &&
                          (fabs(tx) > 55.0 || fling);
            NSUInteger count = rbSortedCards.count;
            RDLog(@"swipe end state=%ld tx=%.0f vx=%.0f commit=%d",
                  (long)phase, tx, vx, commit);
            if (commit && count >= 2) {
                NSInteger dir = (tx < 0) ? 1 : -1; // left = next
                NSUInteger next = (dir > 0) ? (self.startIndex + 1) % count
                                            : (self.startIndex + count - 1) % count;
                UISelectionFeedbackGenerator *tick = [[UISelectionFeedbackGenerator alloc] init];
                [tick selectionChanged];
                NSUInteger gen = rbSwitchGeneration;
                __weak typeof(self) weakSelf = self;
                [UIView animateWithDuration:0.14
                                      delay:0
                                    options:UIViewAnimationOptionCurveEaseIn |
                                            UIViewAnimationOptionBeginFromCurrentState
                                 animations:^{
                    live.transform = CGAffineTransformMakeTranslation(-dir * width * 0.6, 0);
                    live.alpha = 0.0;
                } completion:^(BOOL finished) {
                    (void)finished;
                    __strong typeof(self) strongSelf = weakSelf;
                    // Something else switched meanwhile: it already reset the cards.
                    if (!strongSelf || gen != rbSwitchGeneration || !rbContainer) return;
                    [strongSelf.controller rbUserSwitchToIndex:next slide:dir];
                }];
            } else {
                [UIView animateWithDuration:0.32
                                      delay:0
                     usingSpringWithDamping:0.82
                      initialSpringVelocity:0
                                    options:UIViewAnimationOptionBeginFromCurrentState |
                                            UIViewAnimationOptionAllowUserInteraction
                                 animations:^{
                    live.transform = CGAffineTransformIdentity;
                    live.alpha = 1.0;
                } completion:nil];
            }
            NSUInteger armGen = RBPrivacyInteractionGeneration();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                RBPrivacyCancelInteractionIfCurrent(armGen);
            });
            break;
        }
        default:
            break;
    }
}

@end

%group RBContainer

%hook SBReachabilityBackgroundViewController

- (void)viewWillAppear:(BOOL)animated {
    %orig;

    rbLiveController = self;
    // THE missing step in 0.0.4-0.1.4, copied verbatim from ReachPlayer 2.6:
    // without this notification _topWallpaperEffectView stays at y == -749
    // (off-screen), so a correctly laid out card inside it is never visible.
    SBReachabilityManager *mgr = [%c(SBReachabilityManager) sharedInstance];
    if ([mgr respondsToSelector:@selector(_notifyObserversReachabilityYOffsetDidChange)]) {
        [mgr _notifyObserversReachabilityYOffsetDidChange];
    }
    [self addRBContainer];
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (!rbContainer) {  [self addRBContainer]; }
    // 0.3.1: first moment the host is guaranteed to be inside a window, so the
    // safe-area conversion is meaningful. The 0.45s re-measure after mount only
    // runs from addRBContainer, which may have fired before the animation.
    [self rbUpdateUsableGeometry];
}

- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    // 0.2.31: clear the suppress flag on teardown so a menu left open from the
    // previous presentation cannot block a legitimate later deactivation.
    RBPrivacyCancelInteraction();
    // 0.2.34: session-only card state (e.g. the expanded row list) resets here.
    for (id<RBCard> card in rbCards) {
        if ([card respondsToSelector:@selector(rbWillUnmount)]) [card rbWillUnmount];
    }
    rbCurrentCardIndex = 0;
    // 0.6.8: a new presentation starts non-popping; a fresh content cycle is
    // allowed to pop again. rbUserChosenCardIndex is kept on purpose so the
    // deck can restore "the card I was on" across presentations.
    rbPrivacyPopping = NO;
    rbPrivacyPopSuspended = NO;
    rbLiveController = nil;
    rbTopEffect = nil;
    // 0.2.9: sticky row is a retained pointer into the container; cleared in
    // RBUnmountDeck together with every other pointer into the deck.
    RBUnmountDeck();
}

%new
- (void)addRBContainer {
    if (!rbCards) RBRebuildCards();
    if (!rbEnabled || rbCards.count == 0) {
        // Switched off (or every card off) while the panel is up: take the
        // deck down now instead of leaving the previous one mounted.
        RBUnmountDeck();
        return;
    }

    UIView *bg = self.view;
    if (![bg isKindOfClass:[UIView class]]) {  return; }

    // Exact mount point from ReachPlayer 2.6: _topWallpaperEffectView. It is the
    // surface that fills the exposed band; bg / windows / self-made windows are not.
    UIView *topEffect = MSHookIvar<UIView *>(bg, "_topWallpaperEffectView");

    if (!topEffect) {  return; }
    rbTopEffect = topEffect;
    // The wallpaper effect host is normally non-interactive; without this the
    // window hitTest bridge below cannot reach our card rows.
    topEffect.userInteractionEnabled = YES;

    // 0.2.9: sticky row is a retained pointer into the container. Clear it on
    // teardown too, otherwise collapsing the sheet can leave a dangling pointer
    // that the next hitTest message-sends (SpringBoard crash / Safe Mode).
    rbStickyRow = nil;
    if (rbContainer) { [rbContainer removeFromSuperview]; rbContainer = nil; }

    // ReachPlayer: frame = host.bounds + four equal edge constraints.
    RBReachDeckContainerView *container = [[RBReachDeckContainerView alloc] initWithFrame:topEffect.bounds];
    container.backgroundColor = [UIColor clearColor];
    container.userInteractionEnabled = YES;  // custom hitTest only accepts tagged rows
    [topEffect addSubview:container];
    container.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [container.topAnchor constraintEqualToAnchor:topEffect.topAnchor],
        [container.bottomAnchor constraintEqualToAnchor:topEffect.bottomAnchor],
        [container.leadingAnchor constraintEqualToAnchor:topEffect.leadingAnchor],
        [container.trailingAnchor constraintEqualToAnchor:topEffect.trailingAnchor],
    ]];

    // 0.6.6: honour the order set in Settings; rbPriority is the fallback for
    // cards the list does not mention (or when the list is empty after upgrade).
    NSArray<id<RBCard>> *sorted = RBSortedCards();
    rbSortedCards = sorted;
    if (rbCurrentCardIndex >= sorted.count) rbCurrentCardIndex = 0;
    // 0.3.2/0.3.3 presentation rule (approved design):
    //   1 card  -> single card
    //   2+ cards -> CARD STACK: only the front card is laid out, the next one
    //               is drawn behind it with a grabber pill on the shared edge,
    //               and tapping the pill cycles. Vertical swipes stay reserved
    //               for the system Reachability dismiss; nothing is ever tiled.
    BOOL showPeek = (sorted.count >= 2);

    // 0.3.3/0.3.4/0.3.5 card stack, "grabber + depth":
    //   - the card behind is drawn as a BAND ONLY (22pt tall, inset 8pt, radius
    //     +2). Depth is geometry, never an alpha difference;
    //   - 0.3.5: the 1pt light line on the front card's top edge is GONE -- the
    //     band now carries a gradient shadow cast by the front card instead;
    //   - 0.3.5: an 88x15 grabber pill sits ENTIRELY on that band, flush with
    //     its left edge (it used to straddle the seam, centred), and carries a
    //     chevron plus the NEXT card's name.
    // 🔴 0.3.4 field report: at low card opacity the rear card used to be a FULL
    // card painted behind the front one, so it bled through the translucent card
    // and read as a ghost rectangle inside it -- worst with the border at 0,
    // where the card has no silhouette to separate the two planes. A band that
    // never extends behind the front card cannot bleed through at all.
    // The rear card is deliberately NOT a real card view: a real one brings its
    // own rows and hitTest and would steal touches from underneath.
    UIView *rear = nil;
    if (showPeek) {
        rear = [[RBReachDeckRearView alloc] initWithFrame:CGRectZero];
        rear.translatesAutoresizingMaskIntoConstraints = NO;
        rear.userInteractionEnabled = NO;
        // SAME alpha as the card on purpose: depth comes from the inset + the
        // offset + the light line, so the stack survives any opacity setting
        // (a "dimmer behind" vanishes exactly when the card gets more lucent).
        RBReachDeckRearView *rv = (RBReachDeckRearView *)rear;
        rv.useGlass = rbStyleGlass;
        // Same material as the cards, a shade darker so it sits behind.
        rv.tintFill = rbStyleGlass
            ? [[UIColor blackColor] colorWithAlphaComponent:MIN(rbStyleOpacity * 0.5 + 0.12, 1.0)]
            : [UIColor colorWithWhite:0.0 alpha:rbStyleOpacity];
        rv.outlineRadius = MIN(rbStyleCorner + 2.0, 24.0);
        // Follow the user's border setting, at the front card's own colour.
        rv.outlineWidth = (rbStyleBorder > 0.01) ? MIN(rbStyleBorder, 1.0) : 0.0;
        rv.outlineColor = [[UIColor whiteColor] colorWithAlphaComponent:(rbStyleGlass ? 0.20 : 0.40)];
        rv.frontRadius = rbStyleCorner;
        rv.frontInset = 8.0; // matches the band's leading/trailing constraints
        [container addSubview:rear];
    }

    // Content is centred like ReachPlayer.
    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.alignment = UIStackViewAlignmentFill;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:stack];
    // 0.2.34: keep the proven centred placement, but let a tall expanded card
    // slide up instead of growing past the home indicator. Center is high (750),
    // so normal content stays exactly where it was; the top/bottom clamps only
    // kick in when the expanded list would overflow.
    // 0.3.2: the 52pt lift that compensated for a tiled second card is gone --
    // a card stack only ever lays out one card.
    NSLayoutConstraint *stackCenterY =
        [stack.centerYAnchor constraintEqualToAnchor:container.centerYAnchor
                                            constant:(rbCardAtBottom ? 140.0 : -110.0)];
    stackCenterY.priority = UILayoutPriorityDefaultHigh; // 750
    rbStackCenterYConstraint = stackCenterY; // 0.6.7: per-card vertical offset
    // 0.3.1: the top clamp is REQUIRED and its constant is replaced at
    // viewDidAppear with the real safe-area line (see rbUpdateUsableGeometry).
    // 60 is only the pre-measurement placeholder. The bottom clamp drops to 999
    // so a card that still cannot fit overflows the band slightly instead of
    // ever sliding up under the notch.
    rbStackTopConstraint =
        [stack.topAnchor constraintGreaterThanOrEqualToAnchor:container.topAnchor constant:60.0];
    NSLayoutConstraint *stackBottom =
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:container.bottomAnchor constant:-16];
    stackBottom.priority = 999;
    NSMutableArray<NSLayoutConstraint *> *stackConstraints = [NSMutableArray arrayWithObjects:
        [stack.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-16],
        stackCenterY,
        stackBottom,
        rbStackTopConstraint,
        nil];
    [NSLayoutConstraint activateConstraints:stackConstraints];
    rbStackView = stack;

    // 0.3.3: the shadow + grabber are created AFTER the stack so they render
    // above the card (a sibling added earlier would be covered by it).
    if (showPeek && rear) {
        // 0.3.5: the 1pt light line is gone. The front card now casts a shadow
        // down onto the rear band, so the two planes separate by shading
        // instead of by a hard hairline that fought the card's own border.
        RBReachDeckShadowView *shade = [[RBReachDeckShadowView alloc] initWithFrame:CGRectZero];
        shade.translatesAutoresizingMaskIntoConstraints = NO;
        shade.layer.cornerRadius = MIN(rbStyleCorner + 2.0, 24.0);
        shade.layer.cornerCurve = kCACornerCurveContinuous;
        shade.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
        shade.layer.masksToBounds = YES;
        // 0.6.17: on glass the gradient muddied the blur; the darker band tint
        // already separates the planes there.
        shade.hidden = rbStyleGlass;
        [container addSubview:shade];

        RBReachDeckPeekButton *tap = [[RBReachDeckPeekButton alloc] initWithFrame:CGRectZero];
        tap.translatesAutoresizingMaskIntoConstraints = NO;
        tap.tag = 0x52444234; // 'RDB4': accepted by the hitTest bridge
        tap.userInteractionEnabled = YES;
        tap.accessibilityTraits = UIAccessibilityTraitButton;
        // A handle has to stay tangible: at 20% card opacity "+0.15" would make
        // the pill as lucent as everything else and it stopped reading as a
        // control, so it keeps a floor of 0.55.
        CGFloat pillAlpha = MIN(MAX(rbStyleOpacity + 0.15, 0.55), 1.0);
        tap.backgroundColor = rbStyleGlass ? [UIColor colorWithWhite:1.0 alpha:0.16]
                                           : [UIColor colorWithWhite:0.0 alpha:pillAlpha];
        tap.layer.cornerRadius = 7.5;
        tap.layer.cornerCurve = kCACornerCurveContinuous;
        tap.layer.borderWidth = 0.5;
        tap.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.45].CGColor;
        [tap addTarget:self action:@selector(rbPeekTouchDown:)
      forControlEvents:UIControlEventTouchDown];
        [tap addTarget:self action:@selector(rbPeekTouchUp:)
      forControlEvents:UIControlEventTouchUpInside];
        [tap addTarget:self action:@selector(rbPeekTouchCancel:)
      forControlEvents:(UIControlEventTouchCancel |
                        UIControlEventTouchUpOutside |
                        UIControlEventTouchDragExit)];
        [container addSubview:tap];
        rbPeekTap = tap;

        UIImageView *chevron = [[UIImageView alloc] initWithImage:
                                [UIImage systemImageNamed:@"chevron.up"]];
        chevron.translatesAutoresizingMaskIntoConstraints = NO;
        chevron.contentMode = UIViewContentModeScaleAspectFit;
        chevron.tintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.60];
        chevron.userInteractionEnabled = NO;
        [tap addSubview:chevron];

        UILabel *name = [[UILabel alloc] init];
        name.translatesAutoresizingMaskIntoConstraints = NO;
        name.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
        name.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.85];
        name.textAlignment = NSTextAlignmentLeft;
        name.lineBreakMode = NSLineBreakByTruncatingTail;
        name.userInteractionEnabled = NO;
        [tap addSubview:name];
        rbPeekLabel = name;

        [NSLayoutConstraint activateConstraints:@[
            // rear band: 8pt inset, kRBPeekOffset higher, and ONLY the band --
            // the 0.5pt tail into the card just hides the anti-aliased seam.
            [rear.leadingAnchor constraintEqualToAnchor:stack.leadingAnchor constant:8],
            [rear.trailingAnchor constraintEqualToAnchor:stack.trailingAnchor constant:-8],
            [rear.topAnchor constraintEqualToAnchor:stack.topAnchor constant:-kRBPeekOffset],
            [rear.heightAnchor constraintEqualToConstant:(kRBPeekOffset + 0.5)],
            // shadow: exactly the band, ending on the front card's top edge so
            // the darkest stop sits against the seam (top corners only, which is
            // why it can be anchored to the band's own box).
            [shade.leadingAnchor constraintEqualToAnchor:rear.leadingAnchor],
            [shade.trailingAnchor constraintEqualToAnchor:rear.trailingAnchor],
            [shade.topAnchor constraintEqualToAnchor:rear.topAnchor],
            [shade.bottomAnchor constraintEqualToAnchor:stack.topAnchor],
            // 0.3.5 grabber: entirely ON the rear band, flush with its left edge.
            // centreY is measured from the seam upwards so the pill can never
            // creep over the front card whatever the band height is. The 14pt
            // inset keeps the pill clear of the band's own top-left arc (radius
            // corner+2 curls ~7pt inwards at this height).
            [tap.leadingAnchor constraintEqualToAnchor:rear.leadingAnchor constant:14],
            [tap.centerYAnchor constraintEqualToAnchor:stack.topAnchor
                                             constant:-(kRBPeekOffset * 0.5)],
            [tap.widthAnchor constraintEqualToConstant:84],
            [tap.heightAnchor constraintEqualToConstant:15],
            [chevron.leadingAnchor constraintEqualToAnchor:tap.leadingAnchor constant:10],
            [chevron.centerYAnchor constraintEqualToAnchor:tap.centerYAnchor],
            [chevron.widthAnchor constraintEqualToConstant:10],
            [chevron.heightAnchor constraintEqualToConstant:10],
            [name.leadingAnchor constraintEqualToAnchor:chevron.trailingAnchor constant:5],
            [name.trailingAnchor constraintEqualToAnchor:tap.trailingAnchor constant:-8],
            [name.centerYAnchor constraintEqualToAnchor:tap.centerYAnchor],
        ]];

        // Self-evidence for the 0.3.5 geometry: these are the exact values the
        // band, the shade and the pill were built with, so a report can be
        // checked without guessing what the sliders were set to.

        // 0.4.0: page dots on the right of the band, mirroring the pill on the
        // left. The pill says what the next tap does; the dots say where in the
        // cycle you already are, which the pill alone cannot express once the
        // deck holds three cards. Capped at 5 so a long deck cannot overflow.
        NSUInteger dotCount = MIN(sorted.count, (NSUInteger)5);
        UIStackView *dots = [[UIStackView alloc] init];
        dots.axis = UILayoutConstraintAxisHorizontal;
        dots.spacing = 4.0;
        dots.alignment = UIStackViewAlignmentCenter;
        dots.translatesAutoresizingMaskIntoConstraints = NO;
        dots.userInteractionEnabled = NO;
        for (NSUInteger i = 0; i < dotCount; i++) {
            UIView *dot = [[UIView alloc] initWithFrame:CGRectZero];
            dot.translatesAutoresizingMaskIntoConstraints = NO;
            dot.userInteractionEnabled = NO;
            dot.layer.cornerRadius = 2.0;
            [dot.widthAnchor constraintEqualToConstant:4.0].active = YES;
            [dot.heightAnchor constraintEqualToConstant:4.0].active = YES;
            [dots addArrangedSubview:dot];
        }
        [container addSubview:dots];
        rbPeekDots = dots;
        [NSLayoutConstraint activateConstraints:@[
            [dots.trailingAnchor constraintEqualToAnchor:rear.trailingAnchor constant:-14],
            [dots.centerYAnchor constraintEqualToAnchor:stack.topAnchor
                                           constant:-(kRBPeekOffset * 0.5)],
        ]];

        // Name of the card sitting behind, so the pill says what it switches to.
        NSUInteger nextIdx = (rbCurrentCardIndex + 1) % sorted.count;
        [self rbPeekNameForIndex:nextIdx];
        [self rbUpdatePeekDots];
    } else {
        rbPeekTap = nil;
        rbPeekLabel = nil;
        rbPeekDots = nil;
    }

    for (NSUInteger i = 0; i < sorted.count; i++) {
        id<RBCard> card = sorted[i];
        // 0.6.15: only the front card refreshes at mount. Hidden cards used to
        // run their full refresh too (MediaRemote queries, quick-control state
        // reads, dock walk) on every presentation; rbShowCardAtIndex: refreshes
        // a card the moment it comes to the front, so nothing is lost.
        BOOL front = !showPeek || i == rbCurrentCardIndex;
        if (front && [card respondsToSelector:@selector(rbRefresh)]) [card rbRefresh];
        UIView *v = card.rbView;
        if (!v) continue;
        // 0.6.2: a remount (viewDidAppear fires twice on the reachability
        // spring) can catch a card mid-fade from the previous presentation.
        // Start every card from one known, untransformed state so a leftover
        // alpha/scale can never make its rows or icons look missing.
        [v.layer removeAllAnimations];
        v.alpha = 1.0;
        v.transform = CGAffineTransformIdentity;
        v.translatesAutoresizingMaskIntoConstraints = NO;
        // Card stack: exactly one card is laid out at a time.
        if (showPeek) v.hidden = (i != rbCurrentCardIndex);
        [stack addArrangedSubview:v];
    }

    rbContainer = container;
    [topEffect bringSubviewToFront:container];

    // 0.6.16: horizontal swipe on the card switches cards (left = next,
    // right = previous, wrapping). Vertical movement is never claimed, so the
    // system's swipe-up dismiss is untouched; the grabber pill still works.
    if (showPeek) {
        if (!rbSwipeHandler) rbSwipeHandler = [[RBReachDeckSwipeHandler alloc] init];
        rbSwipeHandler.controller = self;
        // 0.6.20: no recogniser any more -- the window's sendEvent: drives it.
    }

    // 0.6.7: apply the per-card vertical offset before measuring, so the
    // nine-tile card's measured geometry reflects its actual (lower) position.
    [self rbApplyCardOffset];
    // 0.6.8: apply privacy takeover at mount so a fresh presentation opens
    // straight onto the privacy card when it has content and the switch is on.
    [self rbApplyPrivacyPop];
    // 0.3.1 diagnostic: measure the usable band immediately (works when we
    // remount while already on screen) and once more after the presentation
    // animation settles, so a report carries real numbers instead of guesses.
    [self rbUpdateUsableGeometry];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf rbUpdateUsableGeometry];
    });
}

%new
// 0.6.7: nine-tile quick controls is taller than the rest, so with a shared
// center-Y it reads noticeably higher. Nudge ONLY that card down via the
// saved center constraint; every other card keeps the proven placement.
- (void)rbApplyCardOffset {
    if (!rbStackCenterYConstraint) return;
    CGFloat extra = 0.0;
    id<RBCard> current = (rbCurrentCardIndex < rbSortedCards.count)
        ? rbSortedCards[rbCurrentCardIndex] : nil;
    NSString *ident = current ? [current rbIdentifier] : nil;
    if ([ident isEqualToString:@"quickcontrols"]) extra = 30.0;
    rbStackCenterYConstraint.constant = (rbCardAtBottom ? 140.0 : -110.0) + extra;
}

%new
// 0.6.8: privacy takeover state machine. Called on mount, on sensor content
// change and on settings reload. Only ever MOVES the deck when the desired
// visibility actually differs, so the high-frequency sensor feed cannot stack
// up switch animations.
- (void)rbApplyPrivacyPop {
    NSUInteger pIdx = RBPrivacyCardIndex();
    BOOL has = RBPrivacyHasContent();
    BOOL wantPop = rbPrivacyAutoPop && (pIdx != NSNotFound) && has && !rbPrivacyPopSuspended;

    // Content just cleared: end the suppression cycle so the NEXT content
    // appearance can pop again (user takeover only lasts one content cycle).
    if (!has && rbPrivacyPopSuspended) {
        rbPrivacyPopSuspended = NO;
    }

    if (wantPop && !rbPrivacyPopping) {
        // Entering takeover. rbUserChosenCardIndex is ONLY updated when the
        // user actually taps the grabber (see rbPeekTouchUp), so it survives a
        // whole presentation cycle and correctly restores "the card I was on".
        rbPrivacyPopping = YES;
        [self rbShowCardAtIndex:pIdx];
    } else if (!wantPop && rbPrivacyPopping) {
        // Leaving takeover (content gone / switch off / user took over): return
        // to the last card the user chose, clamped to the current deck.
        rbPrivacyPopping = NO;
        NSUInteger back = rbUserChosenCardIndex;
        if (back >= rbSortedCards.count || back == pIdx) {
            // User choice is stale or IS the privacy card: fall back to the
            // first non-privacy card instead of bouncing straight back in.
            back = NSNotFound;
            for (NSUInteger i = 0; i < rbSortedCards.count; i++) {
                if (i != pIdx) { back = i; break; }
            }
            if (back == NSNotFound) back = rbCurrentCardIndex; // privacy-only deck: stay put
        }
        [self rbShowCardAtIndex:back];
    } else if (wantPop && rbPrivacyPopping && rbCurrentCardIndex != pIdx) {
        // Deck was rebuilt/reordered while popping: stay on the privacy card.
        [self rbShowCardAtIndex:pIdx];
    }
}

%new
- (void)rbUpdateUsableGeometry {
    // 0.3.1: the notch / Dynamic Island is a hard physical boundary, and a
    // hardcoded inset (the old +60) is wrong on every other device. Ask the
    // window for the real safe-area line and convert it into container space:
    // the wallpaper host is translated during the reachability animation, and
    // convertRect: bakes that translation in, so the result is correct even
    // though the container itself spans the full 844pt host.
    if (!rbContainer || !rbStackView) return;
    UIView *win = rbContainer.window;
    if (!win) {  return; }

    CGRect containerInWindow = [rbContainer convertRect:rbContainer.bounds toView:nil];
    UIEdgeInsets insets = win.safeAreaInsets;
    // Some overlay windows report a zero safe area even on notched hardware. A
    // zero top inset would put the card straight back under the sensor housing,
    // so fall back to the screen class's real top inset and say so in the log.
    CGFloat safeTop = insets.top;
    if (safeTop <= 0.5) {
        safeTop = (CGRectGetHeight(win.bounds) > 730.0) ? 47.0 : 20.0;
    }
    CGFloat notchBottom = safeTop - CGRectGetMinY(containerInWindow);
    // 0.3.3: the rear card sticks out kRBPeekOffset above the front card, so the
    // whole deck starts that much lower and stays below the notch.
    // 0.6.6: quick controls grew 6 -> 9 tiles in 0.6.4 (two rows -> three), so
    // the 750 center-Y constraint pulled stack.top higher and the rear band
    // (stack.top - kRBPeekOffset) ended up only ~12pt below the notch -- its
    // rounded top was visibly clipped. Widen the clearance to ~26pt by raising
    // both the notch pad (10 -> 16) and the peek reserve (+2 -> +10). This also
    // nudges the whole deck down, which is the "card sits too high" complaint.
    CGFloat peekReserve = (rbSortedCards.count >= 2) ? (kRBPeekOffset + 10.0) : 0.0;
    CGFloat topLimit = notchBottom + 16.0 + peekReserve;
    if (topLimit < 10.0) topLimit = 10.0;
    CGFloat maxTop = CGRectGetHeight(rbContainer.bounds) * 0.45;
    if (topLimit > maxTop) {
        topLimit = maxTop;
    }
    CGFloat bottomLimit = CGRectGetHeight(rbContainer.bounds) - 16.0;
    CGFloat avail = bottomLimit - topLimit;

    if (avail < 120.0) {  return; }

    rbStackTopConstraint.constant = topLimit;
    // Tell every card how much room it really has. The privacy card re-windows
    // its expanded row list from this instead of assuming 8 rows fit.
    for (id<RBCard> card in rbSortedCards) {
        if ([card respondsToSelector:@selector(rbSetAvailableHeight:)]) {
            [card rbSetAvailableHeight:avail];
        }
    }
}

%new
- (void)rbPeekNameForIndex:(NSUInteger)index {
    if (index >= rbSortedCards.count) return;
    id<RBCard> card = rbSortedCards[index];
    NSString *title = [card respondsToSelector:@selector(rbRailTitle)] ? card.rbRailTitle : nil;
    if (rbPeekLabel) rbPeekLabel.text = title.length ? title : @"";
    if (rbPeekTap) {
        rbPeekTap.accessibilityLabel = title.length
            ? [NSString stringWithFormat:@"切换到%@", title]
            : @"切换卡片";
    }
}

%new
- (void)rbUpdatePeekDots {
    if (!rbPeekDots) return;
    NSUInteger i = 0;
    NSUInteger on = rbCurrentCardIndex;
    for (UIView *dot in rbPeekDots.arrangedSubviews) {
        CGFloat alpha = (i == on) ? 0.88 : 0.26;
        dot.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:alpha];
        i++;
    }

}

%new
- (void)rbPeekTouchDown:(RBReachDeckPeekButton *)sender {
    (void)sender;
    // Same rule as the expand footer and the old rail: arm the dismiss
    // suppression on touchDown, because SpringBoard's dismiss callback can
    // arrive before touchUpInside.
    RBPrivacyCancelInteraction();
    RBPrivacyArmInteraction();
}

%new
- (void)rbShowCardAtIndex:(NSUInteger)index {
    if (index >= rbSortedCards.count) return;
    // 0.6.15 FIX: this is THE place a switch happens, so it owns the index.
    // Before, only the grabber tap wrote rbCurrentCardIndex; a privacy auto-pop
    // left it stale, which (a) re-fired the takeover fade on every sensor
    // callback, (b) put the dots / quick-controls offset on the wrong card and
    // (c) made hitTest arm against the wrong card so taps collapsed the panel.
    rbCurrentCardIndex = index;

    // 0.6.2 FIX: make a switch DETERMINISTIC. Rapid taps used to stack several
    // 0.24s animations -- the caller animated UIStackView's hidden change while
    // this method faded each incoming card -- so an outgoing card kept having
    // its alpha/transform driven by an in-flight animation. That is what read
    // as overlapping / offset cards and "lost" icons (the icons are set
    // synchronously; the VIEW was sitting at alpha ~0 / a scaled transform).
    // Bump the generation first: a stale fade's completion becomes a no-op.
    NSUInteger gen = ++rbSwitchGeneration;

    // 1) Kill every in-flight animation, reset EVERY card to a known state.
    for (id<RBCard> card in rbSortedCards) {
        UIView *v = card.rbView;
        if (!v) continue;
        [v.layer removeAllAnimations];
        if (v.alpha < 0.999 || !CGAffineTransformIsIdentity(v.transform)) {
            [UIView performWithoutAnimation:^{
                v.alpha = 1.0;
                v.transform = CGAffineTransformIdentity;
            }];
        }
    }

    // 2) Commit membership + layout with NO animation. UIStackView must never
    //    animate a hidden-flag change on its arrangedSubviews: that was the
    //    source of cards sliding into each other's positions on fast taps.
    [UIView performWithoutAnimation:^{
        for (NSUInteger i = 0; i < rbSortedCards.count; i++) {
            id<RBCard> card = rbSortedCards[i];
            UIView *v = card.rbView;
            v.hidden = (i != index);
            if (i != index && [card respondsToSelector:@selector(rbWillUnmount)]) {
                [card rbWillUnmount];
            }
        }
        id<RBCard> target = rbSortedCards[index];
        if ([target respondsToSelector:@selector(rbRefresh)]) [target rbRefresh];
        // 0.6.7: re-apply the per-card offset (quick controls sits lower) while
        // still inside performWithoutAnimation, so a fast switch cannot animate
        // the center constraint and fight the incoming card's fade.
        [self rbApplyCardOffset];
        [rbContainer layoutIfNeeded];
    }];

    // 3) Exactly ONE self-contained fade for the incoming card. The completion
    //    re-pins identity only when we are still the newest switch, so a late
    //    older fade can never corrupt the card that is showing now.
    id<RBCard> target = rbSortedCards[index];
    UIView *incoming = target.rbView;
    if (incoming) {
        [incoming.layer removeAllAnimations];
        NSInteger slide = rbSwitchSlide;
        rbSwitchSlide = 0;
        [UIView performWithoutAnimation:^{
            incoming.alpha = 0.0;
            incoming.transform = (slide != 0)
                ? CGAffineTransformMakeTranslation(slide * 56.0, 0)
                : CGAffineTransformMakeScale(0.965, 0.965);
        }];
        __weak typeof(self) weakSelf = self;
        [UIView animateWithDuration:0.24
                              delay:0
                            options:UIViewAnimationOptionCurveEaseOut |
                                    UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            incoming.alpha = 1.0;
            incoming.transform = CGAffineTransformIdentity;
        } completion:^(BOOL finished) {
            (void)finished;
            __strong typeof(self) strongSelf = weakSelf;
            if (!strongSelf || rbSwitchGeneration != gen) return;
            [UIView performWithoutAnimation:^{
                incoming.alpha = 1.0;
                incoming.transform = CGAffineTransformIdentity;
            }];
        }];
    }

    // Keep the grabber pill pointing at the NEW card behind it.
    if (rbSortedCards.count > 1) {
        [self rbPeekNameForIndex:((index + 1) % rbSortedCards.count)];
    }
    [self rbUpdatePeekDots];
}

%new
- (void)rbPeekTouchUp:(RBReachDeckPeekButton *)sender {
    (void)sender;
    if (rbSortedCards.count < 2) {
        RBPrivacyCancelInteraction();
        return;
    }
    NSUInteger next = (rbCurrentCardIndex + 1) % rbSortedCards.count;
    // 0.6.2: NO outer animateWithDuration. rbShowCardAtIndex: commits the
    // hidden / height change with performWithoutAnimation and runs exactly one
    // self-contained fade.
    [self rbUserSwitchToIndex:next slide:0];

    __weak typeof(self) weakSelf = self;
    NSUInteger gen = RBPrivacyInteractionGeneration();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(self) strongSelf = weakSelf;
        if (strongSelf) RBPrivacyCancelInteractionIfCurrent(gen);
    });
}

%new
- (void)rbUserSwitchToIndex:(NSUInteger)index slide:(NSInteger)slide {
    if (index >= rbSortedCards.count) return;
    // 0.6.8: a grabber tap (0.6.16: or a swipe) is an explicit user choice.
    // Record it as the card to restore after a future privacy takeover, and if
    // we were popping, stand down for this content cycle so we don't yank back.
    rbUserChosenCardIndex = index;
    if (rbPrivacyPopping) {
        rbPrivacyPopping = NO;
        rbPrivacyPopSuspended = YES;
    }
    rbSwitchSlide = slide;
    [self rbShowCardAtIndex:index];
}

%new
- (void)rbPeekTouchCancel:(RBReachDeckPeekButton *)sender {
    (void)sender;
    RBPrivacyCancelInteraction();
}

%end
%end

%group RBReachability

// 0.6.15: every forcing hook below defers to the system when ReachDeck is
// switched off. Before, "启用 ReachDeck = 关" still pinned reachabilityEnabled
// to YES, so the system Accessibility switch could not turn Reachability off.
%hook SBReachabilitySettings
- (double)yOffsetFactor { return rbEnabled ? 0.4 : %orig; }
- (BOOL)allowOnAllDevices { return rbEnabled ? YES : %orig; }
- (void)setYOffsetFactor:(double)v { %orig(rbEnabled ? 0.4 : v); }
- (void)setAllowOnAllDevices:(BOOL)v { %orig(rbEnabled ? YES : v); }
%end

%hook SBReachabilityManager
+ (BOOL)reachabilitySupported { return rbEnabled ? YES : %orig; }
- (BOOL)reachabilityEnabled { return rbEnabled ? YES : %orig; }
- (void)setReachabilityEnabled:(BOOL)v { %orig(rbEnabled ? YES : v); }
// 0.2.31 FIX: field log 0.2.30 proved the SYSTEM dismiss gesture calls this
// ~236ms after longpress Began, while the finger is still held on a card row
// and before our menu ever appears. That collapses Reachability under a normal
// long-press. While a row interaction is active, swallow the deactivation so
// the menu can be shown/used. Our OWN launch path clears the flag before it
// calls deactivateReachability, so "open app" still collapses normally.
- (void)deactivateReachability {
    if (rbEnabled && RBPrivacyInteractionActive()) {
        RDLog(@"deactivateReachability swallowed (card interaction)");
        return;
    }
    if (rbEnabled && rbContainer) {
        NSArray<NSString *> *st = [NSThread callStackSymbols];
        RDLog(@"deactivateReachability passed through, stack:\n%@",
              [[st subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)14, st.count))]
                  componentsJoinedByString:@"\n"]);
    }

    %orig;
}
// 0.6.18 FIX: the manager is the delegate of SpringBoard's own reachability
// recognisers. While a finger is on a card (armed by hitTest / the swipe),
// none of them may start, so a horizontal swipe on the card can never turn
// into the system "slide away" dismiss. Off the card nothing changes.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    // 0.6.20: only while a finger is actually on the deck (0.6.19 used the
    // 0.5s arm and the log showed it also blocking a real dismiss swipe and
    // the screen-edge pan after the finger had left), and never edge pans.
    if (rbEnabled && rbContainer && rbDeckTouchDown &&
        ![NSStringFromClass([g class]) containsString:@"ScreenEdge"]) {
        RDLog(@"blocked system gesture %@", NSStringFromClass([g class]));
        return NO;
    }
    return %orig;
}
%end

%hook SBApplication
- (BOOL)isReachabilitySupported { return rbEnabled ? YES : %orig; }
- (void)setReachabilitySupported:(BOOL)v { %orig(rbEnabled ? YES : v); }
%end

%hook SBAppSwitcherController
- (BOOL)_shouldRespondToReachability { return rbEnabled ? YES : %orig; }
%end

%hook SBIconController
- (BOOL)_shouldRespondToReachability { return rbEnabled ? YES : %orig; }
%end

%hook SpringBoard
- (void)_setReachabilitySupported:(BOOL)v { %orig(rbEnabled ? YES : v); }
%end

%end

// ============================================================================
#pragma mark - Sensor activity (passive read, never blocks native indicator)

%group RBSensor

%hook SBSensorActivityDataProvider

- (void)_handleNewDomainData:(id)data {
    // ALWAYS call orig first — never suppress. This keeps the native dot intact.
    %orig;

    // 0.2.3: read both sources. "active" is the ground truth for 正在使用;
    // "all" (active+recent) is the display source so recently used apps can be
    // shown as 最近使用 instead of being silently dropped or mislabelled.
    NSSet *active = nil;
    if ([self respondsToSelector:@selector(activeCameraAndMicrophoneActivityAttributions)]) {
        active = [self activeCameraAndMicrophoneActivityAttributions];
    }
    NSSet *all = nil;
    if ([self respondsToSelector:@selector(activeAndRecentSensorActivityAttributions)]) {
        all = [self activeAndRecentSensorActivityAttributions];
    }
    NSSet *attrs = all ?: active;
    if (privacyCard) [privacyCard ingestAttributions:attrs activeAttributions:active];

    // 0.6.8: content changed — re-evaluate the privacy takeover while the deck
    // is actually on screen. When it is not, the next mount applies the state.
    if (rbLiveController && rbContainer) {
        [rbLiveController performSelector:@selector(rbApplyPrivacyPop)];
    }
}

%end
%end

// ============================================================================
#pragma mark - Touch bridge

// ReachPlayer hook: SBReachabilityWindow does not route touches in the exposed
// band to _topWallpaperEffectView by itself. Bridge only when the inner hitTest
// lands on one of OUR tagged rows; every other touch keeps the original result,
// so Reachability gestures are untouched.
static UIView *RBWindowHit(UIWindow *win, CGPoint point, UIEvent *event, UIView *candidate) {
    if (!rbTopEffect || !rbContainer) return candidate;

    // 0.2.7 FIX: ReachPlayer's emptyView trick. During the reachability slide the
    // window coordinate system moves (logs show down at y=-178 on our row, then
    // the matching up at y=0 on SBReachabilityBackgroundView). UIKit cancels a
    // gesture when down/up hit different views. Alternate a sticky row so the
    // next hitTest reuses the view chosen on the previous call.
    if (rbStickyRow && [rbStickyRow isDescendantOfView:rbContainer]) {
        UIView *sticky = rbStickyRow;
        rbStickyRow = nil;

        return sticky;
    }
    rbStickyRow = nil;

    if (candidate && [candidate isDescendantOfView:rbContainer]) return candidate;

    CGPoint local = [rbTopEffect convertPoint:point fromView:win];
    UIView *inner = [rbTopEffect hitTest:local withEvent:event];
    if (inner && [inner isDescendantOfView:rbContainer]) {
        rbStickyRow = inner;

        return inner;
    }
    return candidate;
}

// ---------------------------------------------------------------------------
// 0.6.20: swipe driven straight from the touch stream.

static BOOL RBSwipeEligibleView(UIView *tv) {
    if (rbSortedCards.count < 2 || !rbSwipeHandler) return NO;
    UIView *live = RBLiveCardView();
    if (!live || !tv || !(tv == live || [tv isDescendantOfView:live])) return NO;
    for (UIView *v = tv; v && v != live.superview; v = v.superview) {
        // The now-playing scrubber tracks horizontal drags itself, and an open
        // row menu owns its touches: never steal either.
        if (v.tag == 0x52444237 || v.tag == 0x52444232) return NO;
        if ([v isKindOfClass:[UISlider class]]) return NO;
    }
    return YES;
}

static void RBTrackReset(void) {
    rbTrackTouch = nil;
    rbTrackEngaged = NO;
    rbTrackVetoed = NO;
    rbTrackVx = 0;
}

static void RBTrackTouches(UIEvent *event) {
    if (event.type != UIEventTypeTouches || !rbContainer) return;
    for (UITouch *t in event.allTouches) {
        UIView *tv = t.view;
        BOOL onDeck = tv && [tv isDescendantOfView:rbContainer];
        switch (t.phase) {
            case UITouchPhaseBegan:
                if (onDeck) rbDeckTouchDown = YES;
                if (onDeck) RDLog(@"track began on %@ win=%@ eligible=%d cards=%lu handler=%d",
                                  NSStringFromClass([tv class]), NSStringFromClass([t.window class]),
                                  RBSwipeEligibleView(tv), (unsigned long)rbSortedCards.count,
                                  rbSwipeHandler != nil);
                if (!rbTrackTouch && RBSwipeEligibleView(tv)) {
                    rbTrackTouch = t;
                    rbTrackEngaged = NO;
                    rbTrackVetoed = NO;
                    // 0.6.22: the 0.6.21 log showed every first move "vetoed"
                    // with dy equal to the touch's own window y (-150..-210):
                    // the Began location converted into the deck (another
                    // window) was off by that much. Measure in the touch's own
                    // window instead, and anchor on the first move.
                    rbTrackHasStart = NO;
                    rbTrackVx = 0;
                }
                break;
            case UITouchPhaseMoved: {
                if (t != rbTrackTouch || rbTrackVetoed) break;
                CGPoint p = [t locationInView:nil];
                CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                if (!rbTrackHasStart) {
                    CGPoint prev = [t previousLocationInView:nil];
                    // Use the previous sample when it is sane (same window,
                    // close by); otherwise this first move is the anchor.
                    BOOL prevOK = fabs(prev.x - p.x) < 40.0 && fabs(prev.y - p.y) < 40.0;
                    rbTrackStart = prevOK ? prev : p;
                    rbTrackLastPt = rbTrackStart;
                    rbTrackLastT = now;
                    rbTrackHasStart = YES;
                }
                CGFloat dx = p.x - rbTrackStart.x, dy = p.y - rbTrackStart.y;
                CFAbsoluteTime dt = now - rbTrackLastT;
                if (dt > 0.001) {
                    CGFloat inst = (p.x - rbTrackLastPt.x) / dt;
                    rbTrackVx = rbTrackVx * 0.4 + inst * 0.6; // light smoothing
                    rbTrackVx = MAX(-4000.0, MIN(4000.0, rbTrackVx));
                }
                rbTrackLastPt = p;
                rbTrackLastT = now;
                if (!rbTrackEngaged) {
                    if (fabs(dy) > 14.0 && fabs(dy) > fabs(dx) * 1.2) {
                        rbTrackVetoed = YES;
                        RDLog(@"track vetoed (vertical) dx=%.0f dy=%.0f", dx, dy);
                        break;
                    }
                    if (fabs(dx) > 10.0 && fabs(dx) > fabs(dy) * 1.2) {
                        rbTrackEngaged = YES;
                        RDLog(@"track engaged dx=%.0f dy=%.0f", dx, dy);
                        rbSwallowControlActions = YES;
                        // The tile under the finger must not fire on lift.
                        for (UIView *v = tv; v && v != rbContainer; v = v.superview) {
                            if ([v isKindOfClass:[UIControl class]] && [(UIControl *)v isTracking]) {
                                [(UIControl *)v cancelTrackingWithEvent:event];
                            }
                        }
                        [rbSwipeHandler rbSwipePhase:UIGestureRecognizerStateBegan
                                                  tx:dx vx:rbTrackVx host:rbContainer];
                    }
                }
                if (rbTrackEngaged) {
                    [rbSwipeHandler rbSwipePhase:UIGestureRecognizerStateChanged
                                              tx:dx vx:rbTrackVx host:rbContainer];
                }
                break;
            }
            case UITouchPhaseEnded:
            case UITouchPhaseCancelled: {
                if (onDeck || t == rbTrackTouch) rbDeckTouchDown = NO;
                if (t != rbTrackTouch) break;
                RDLog(@"track end phase=%ld engaged=%d vetoed=%d", (long)t.phase, rbTrackEngaged, rbTrackVetoed);
                if (rbTrackEngaged) {
                    CGPoint p = [t locationInView:nil];
                    CFAbsoluteTime idle = CFAbsoluteTimeGetCurrent() - rbTrackLastT;
                    CGFloat vx = (idle > 0.08) ? 0 : rbTrackVx; // finger stopped before lift
                    NSInteger phase = (t.phase == UITouchPhaseEnded)
                        ? UIGestureRecognizerStateEnded : UIGestureRecognizerStateCancelled;
                    [rbSwipeHandler rbSwipePhase:phase tx:(p.x - rbTrackStart.x)
                                              vx:vx host:rbContainer];
                    // Keep swallowing until this touch's own TouchUp has gone out.
                    dispatch_async(dispatch_get_main_queue(), ^{ rbSwallowControlActions = NO; });
                }
                RBTrackReset();
                break;
            }
            default:
                break;
        }
    }
}

%group RBHitTest

%hook SBReachabilityWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *candidate = %orig;
    UIView *r = RBWindowHit(self, point, event, candidate);
    // 0.6.19: one line per touch (throttled), so the log shows where a touch
    // on the band actually went.
    if (rbContainer) {
        static CFAbsoluteTime last = 0;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - last > 0.3) {
            last = now;
            RDLog(@"window hit (%.0f,%.0f) orig=%@ -> %@ inDeck=%d",
                  point.x, point.y, NSStringFromClass([candidate class]),
                  NSStringFromClass([r class]), (int)(r && [r isDescendantOfView:rbContainer]));
        }
    }
    return r;
}

%end

%hook UIApplication
// 0.6.20b: the 0.6.20 log showed no touch phases at all from the reachability
// window's sendEvent:, so tap the stream one level up, where every touch event
// in SpringBoard passes whatever window it is routed to.
- (void)sendEvent:(UIEvent *)event {
    if (rbContainer) RBTrackTouches(event);
    %orig;
}
%end

%hook UIControl
// 0.6.20: a swipe that started on a tile must not also press it.
- (void)sendAction:(SEL)action to:(id)target forEvent:(UIEvent *)event {
    if (rbSwallowControlActions && rbContainer && [self isDescendantOfView:rbContainer]) {
        RDLog(@"swallowed tile action after swipe");
        return;
    }
    %orig;
}
%end
%end

// ============================================================================

%ctor {
    @autoreleasepool {
        // SpringBoard-only: the data source lives here; no app-process injection needed.
        NSString *proc = [[[NSProcessInfo processInfo] arguments][0] lastPathComponent];
        if (![proc isEqualToString:@"SpringBoard"]) return;

        // Data only. RBRebuildCards()/card.rbView are deliberately NOT called here:
        // constructing UIKit objects during dyld initialization is what caused the
        // SpringBoard Safe Mode crash in 0.0.1.
        RBReadPrefs();

        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), NULL,
            (CFNotificationCallback)RBReloadSettings, CFSTR(RB_NOTIFY), NULL,
            CFNotificationSuspensionBehaviorCoalesce);

        // Guard every private-class group independently. A class absent on this iOS
        // build must install nothing, never fail at load time.
        if (objc_getClass("SBReachabilityBackgroundViewController")) { %init(RBContainer); }
        if (objc_getClass("SBReachabilityWindow")) { %init(RBHitTest); }

        // Reachability-forcing hooks live in one group; these are long-stable SpringBoard
        // classes (also used unguarded by ReachPlayer), but guard the group entry anyway.
        if (objc_getClass("SBReachabilityManager") ||
            objc_getClass("SBReachabilitySettings") ||
            objc_getClass("SBApplication") ||
            objc_getClass("SBAppSwitcherController") ||
            objc_getClass("SBIconController") ||
            objc_getClass("SpringBoard")) { %init(RBReachability);  }

        // The privacy provider is the one class measured present on iOS 16.4.1.
        // Guard it too so a hypothetical future rename is inert rather than fatal.
        if (objc_getClass("SBSensorActivityDataProvider")) { %init(RBSensor);  }

    }
}
