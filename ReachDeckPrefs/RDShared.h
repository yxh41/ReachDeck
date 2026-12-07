// Shared by every ReachDeck preference pane: plist location, the Darwin
// notification the SpringBoard side listens to, and the Settings-style icon
// tile used on rows. One copy, so the panes can never drift apart again.

#import <UIKit/UIKit.h>

#define RD_NOTIFY "com.zlhkf.ReachDeck.settings"

// rootful / rootless / roothide: probe the DIRECTORY, not the file. On a fresh
// install the plist does not exist yet; probing the file would fall through to
// /var/jb (not the roothide jbroot) and every write would be silently lost.
// Must match RBPlistPath in Tweak.xm.
#define RDPlistPath ([[NSFileManager defaultManager] fileExistsAtPath:@"/var/mobile/Library/Preferences"] ? @"/var/mobile/Library/Preferences/com.zlhkf.ReachDeck.plist" : @"/var/jb/var/mobile/Library/Preferences/com.zlhkf.ReachDeck.plist")

static inline void RDPostSettingsChanged(void) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR(RD_NOTIFY), NULL, NULL, TRUE);
}

// 29x29 rounded colour tile with a white SF Symbol, the way the stock Settings
// rows look. Falls back to a plain tile when the symbol is missing on this iOS.
static inline UIImage *RDIconTile(NSString *symbol, UIColor *color) {
    static NSCache<NSString *, UIImage *> *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [[NSCache alloc] init]; });
    NSString *key = [NSString stringWithFormat:@"%@|%@", symbol, color];
    UIImage *hit = [cache objectForKey:key];
    if (hit) return hit;

    CGFloat side = 29.0;
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIFontWeightSemibold];
    UIImage *glyph = [[UIImage systemImageNamed:symbol withConfiguration:cfg]
                      imageWithTintColor:[UIColor whiteColor]
                           renderingMode:UIImageRenderingModeAlwaysOriginal];
    UIGraphicsImageRenderer *r =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    UIImage *out = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        (void)ctx;
        [color setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, side, side)
                                    cornerRadius:6.5] fill];
        if (glyph) {
            CGSize g = glyph.size;
            CGFloat s = MIN(1.0, 19.0 / MAX(g.width, g.height));
            CGSize d = CGSizeMake(g.width * s, g.height * s);
            [glyph drawInRect:CGRectMake((side - d.width) / 2.0, (side - d.height) / 2.0,
                                         d.width, d.height)];
        }
    }];
    if (out) [cache setObject:out forKey:key];
    return out;
}
