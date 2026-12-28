#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/**
 * Settings panel modelled on Telegram's iOS proxy screen:
 * inset-grouped white cards, blue accents, a type radio list, connection /
 * credentials groups, a stored-proxy list with connectivity status, and
 * advanced switches with explanatory footers.
 *
 * Built entirely in code (no storyboard / asset bundle) so the tweak stays a
 * single self-contained .dylib for both TrollFools and LiveContainer.
 */
@interface KHProxyPanel : NSObject

+ (void)present;
+ (void)dismiss;

/** YES for Keyhole's own panel window (the gesture hook must not attach to it). */
+ (BOOL)isPanelWindow:(UIWindow *)window;

@end

NS_ASSUME_NONNULL_END
