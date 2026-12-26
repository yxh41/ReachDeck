// 0.6.33: respring / logout card in the Reachability deck.
// Two taps to confirm (no modal alert — the reachability window does not route
// touches to UIAlertController reliably).

#import <UIKit/UIKit.h>
#import "RBCardProtocol.h"

@interface RBRespringCard : NSObject <RBCard>

/// Shared appearance settings; rebuilds the card UI so changes apply without a respring.
- (void)setStyleOpacity:(CGFloat)opacity corner:(CGFloat)corner border:(CGFloat)border compact:(BOOL)compact;

@end
