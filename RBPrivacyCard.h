// Privacy card — "who is using the camera / microphone right now".
// Data source: SpringBoard's own SBSensorActivityDataProvider. No app-process hooking needed.
// Verified against runtime headers (iOS 17/18) and maybeDazy/Tweaks on iOS 16.4.1.

#import <UIKit/UIKit.h>
#import "RBCardProtocol.h"

// Shared interaction-suppression state. Implemented in Tweak.xm.
//
// Tweak.xm is compiled as Objective-C++ (clang++) while RBPrivacyCard.m is
// plain Objective-C (clang), so these symbols MUST have C linkage on both sides.
#ifdef __cplusplus
extern "C" {
#endif
// 0.2.31: row long-press / menu is active. Tweak.xm's deactivateReachability
// hook suppresses the SYSTEM reachability dismiss while this is YES, otherwise
// a long hold on a card row collapses Reachability before the menu can be used.
extern BOOL RBPrivacyInteractionActive(void);
extern void RBPrivacyArmInteraction(void);
extern void RBPrivacyCancelInteraction(void);
// 0.6.15: every arm bumps a generation. A disarm queued by a finished tap
// captures it and only cancels if nothing armed since, so a 0.35s timer from
// tap A can no longer disarm (and close the row menu of) a newer touch B.
extern NSUInteger RBPrivacyInteractionGeneration(void);
extern void RBPrivacyCancelInteractionIfCurrent(NSUInteger generation);
// 0.6.26: collapse Reachability on purpose, then open a URL (http, tel:,
// prefs:) once the exit transaction has settled. Implemented in RBPrivacyCard.m.
extern void RBCollapseAndOpenURL(NSURL * _Nonnull url);
#ifdef __cplusplus
}
#endif

@interface RBPrivacyCard : NSObject <RBCard>

/// Called from the tweak side when sensor activity changes.
/// attributions = active + recent sources; activeAttributions = active only.
/// Passing nil clears the card.
- (void)ingestAttributions:(nullable NSSet *)attributions
         activeAttributions:(nullable NSSet *)activeAttributions;

/// When YES, system-service attributions (no bundle / isSystemService) are filtered out.
- (void)setHideSystemServices:(BOOL)hide;

/// 0.6.8: total rows available (before the collapsed/expanded windowing), used
/// by the tweak's auto-pop logic to decide whether the privacy card "has content".
- (NSUInteger)rbContentCount;

/// 0.2.19 visual style; 0.2.20 adds border. Called from the tweak when settings load/change.
/// Rebuilds the card UI on next access so changes apply without a respring.
/// opacity 0..1 (background alpha), corner 0..24pt, border 0..3pt (white outline),
/// compact toggles tighter metrics.
- (void)setStyleOpacity:(CGFloat)opacity corner:(CGFloat)corner border:(CGFloat)border compact:(BOOL)compact;

@end
