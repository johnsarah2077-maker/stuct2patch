#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/** Two-finger long press anywhere on screen opens the proxy settings panel.
 *  A recognizer is attached to every window the app owns (all connected scenes
 *  and later-created / overlay windows), kept in sync by makeKeyAndVisible
 *  swizzling, visibility notifications and a 1s sweep. */
@interface KHGestureTrigger : NSObject
+ (void)install;
@end

NS_ASSUME_NONNULL_END
