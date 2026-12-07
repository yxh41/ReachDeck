// ReachDeck 0.6.18 — shared card design system.
// One place decides how a card's surface and header look, so the five cards
// stop drifting apart (each used to hand-roll its own black box + grey label).

#import <UIKit/UIKit.h>

// Tweak.xm is compiled as Objective-C++ while RBTheme.m is plain Objective-C.
// Without C linkage the tweak references RBThemeSetGlass(bool) and the linker
// cannot find the C symbol _RBThemeSetGlass.
#ifdef __cplusplus
extern "C" {
#endif

NS_ASSUME_NONNULL_BEGIN

/// Card material: YES = frosted glass (default), NO = the original flat card.
void RBThemeSetGlass(BOOL glass);
BOOL RBThemeGlass(void);
/// Bumps whenever the material changes; cards compare it in their style setter
/// so a material switch rebuilds them like any other style change.
NSUInteger RBThemeGeneration(void);

/// Surface: material, tint (opacity), continuous corners, border.
void RBThemeStyleCardRoot(UIView *root, CGFloat opacity, CGFloat corner, CGFloat border);

/// Header: accent badge (rounded square, white glyph) + title. Stays a plain
/// UILabel so every card keeps its existing constraints and properties.
void RBThemeStyleHeader(UILabel *label, NSString *title, NSString *symbol,
                        UIColor *accent, BOOL compact);

/// Fill for tiles / rows sitting on a card.
UIColor *RBThemeTileFill(void);

NS_ASSUME_NONNULL_END

#ifdef __cplusplus
}
#endif
