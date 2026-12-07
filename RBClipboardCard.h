// Clipboard history card — keeps a short list of recent clipboard items
// (text / image / link) and restores any of them with a single tap.
// 0.6.26: text and link items can be saved to a 0600 plist in SpringBoard's
// home so they survive a respring (setting "clipboardPersist", default on).
// Images stay in memory only. Concealed / password-manager items are never
// captured at all. Nothing is ever logged.

#import <UIKit/UIKit.h>
#import "RBCardProtocol.h"

// 0.6.30: the open clipboard preview, if any. The window hitTest bridge in
// Tweak.xm hit-tests it first: the reachability window does not route touches
// in the top band to it on its own, so its buttons were never pressed.
extern __weak UIView *RBClipPreviewOverlay;

@interface RBClipboardCard : NSObject <RBCard>

/// Shared appearance settings; same semantics as RBPrivacyCard.
- (void)setStyleOpacity:(CGFloat)opacity corner:(CGFloat)corner border:(CGFloat)border compact:(BOOL)compact;

/// 0.6.15: start / stop the background pasteboard poll. The tweak turns it off
/// whenever the card is disabled or ReachDeck itself is switched off; history
/// already captured is kept in memory so turning it back on loses nothing.
- (void)rbSetCaptureEnabled:(BOOL)enabled;

/// 0.6.26: save text / link history to disk. Turning it off deletes the file.
- (void)rbSetPersistEnabled:(BOOL)enabled;

@end
