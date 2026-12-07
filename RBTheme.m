#import "RBTheme.h"

static BOOL sGlass = YES;
static NSUInteger sGeneration = 1;
static NSInteger const kRBThemeGlassTag = 0x52444758; // 'RDGX': backdrop, never hit-tested

void RBThemeSetGlass(BOOL glass) {
    if (glass == sGlass) return;
    sGlass = glass;
    sGeneration++;
}

BOOL RBThemeGlass(void) { return sGlass; }
NSUInteger RBThemeGeneration(void) { return sGeneration; }

void RBThemeStyleCardRoot(UIView *root, CGFloat opacity, CGFloat corner, CGFloat border) {
    root.layer.cornerRadius = corner;
    root.layer.cornerCurve = kCACornerCurveContinuous;
    root.clipsToBounds = YES;
    root.layer.borderWidth = border;
    [[root viewWithTag:kRBThemeGlassTag] removeFromSuperview];

    if (!sGlass) {
        root.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:opacity];
        root.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.75].CGColor;
        return;
    }

    UIVisualEffectView *glass = [[UIVisualEffectView alloc] initWithEffect:
        [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    glass.tag = kRBThemeGlassTag;
    glass.userInteractionEnabled = NO;
    glass.translatesAutoresizingMaskIntoConstraints = NO;
    [root insertSubview:glass atIndex:0];
    [NSLayoutConstraint activateConstraints:@[
        [glass.topAnchor constraintEqualToAnchor:root.topAnchor],
        [glass.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
        [glass.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [glass.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
    ]];
    // The tint keeps the opacity slider meaningful: 20% is nearly clear glass,
    // 100% a dark card with only a hint of the wallpaper.
    root.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:opacity * 0.5];
    // On glass a bright ring looks pasted on; a soft edge catches the light.
    root.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.20].CGColor;
}

static UIImage *RBThemeBadge(NSString *symbol, UIColor *accent, CGFloat side) {
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:side * 0.56
                                                        weight:UIImageSymbolWeightSemibold];
    UIImage *glyph = [[UIImage systemImageNamed:symbol withConfiguration:cfg]
                      imageWithTintColor:[UIColor whiteColor]
                           renderingMode:UIImageRenderingModeAlwaysOriginal];
    UIGraphicsImageRenderer *r =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        (void)ctx;
        UIBezierPath *bg = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, side, side)
                                                      cornerRadius:side * 0.28];
        [accent setFill];
        [bg fill];
        if (glyph) {
            CGSize g = glyph.size;
            CGFloat scale = MIN(1.0, (side * 0.66) / MAX(MAX(g.width, g.height), 1.0));
            CGSize d = CGSizeMake(g.width * scale, g.height * scale);
            [glyph drawInRect:CGRectMake((side - d.width) / 2.0, (side - d.height) / 2.0,
                                         d.width, d.height)];
        }
    }];
}

void RBThemeStyleHeader(UILabel *label, NSString *title, NSString *symbol,
                        UIColor *accent, BOOL compact) {
    UIFont *font = [UIFont systemFontOfSize:(compact ? 12.0 : 13.0) weight:UIFontWeightSemibold];
    UIColor *ink = [[UIColor whiteColor] colorWithAlphaComponent:0.92];
    label.font = font;
    label.textColor = ink;
    CGFloat side = compact ? 16.0 : 18.0;
    UIImage *badge = symbol.length ? RBThemeBadge(symbol, accent, side) : nil;
    if (!badge) {
        label.text = title;
        return;
    }
    NSTextAttachment *att = [[NSTextAttachment alloc] init];
    att.image = badge;
    // Centre the badge on the cap height so it sits level with the title.
    att.bounds = CGRectMake(0, (font.capHeight - side) / 2.0, side, side);
    NSMutableAttributedString *s = [[NSMutableAttributedString alloc] init];
    [s appendAttributedString:[NSAttributedString attributedStringWithAttachment:att]];
    [s appendAttributedString:[[NSAttributedString alloc]
        initWithString:[@"  " stringByAppendingString:title]
            attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: ink}]];
    label.attributedText = s;
}

UIColor *RBThemeTileFill(void) {
    return [[UIColor whiteColor] colorWithAlphaComponent:(sGlass ? 0.10 : 0.12)];
}
