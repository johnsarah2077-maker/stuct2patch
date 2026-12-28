#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/**
 * Objective-C level proxy injection.
 *
 * Swizzles NSURLSessionConfiguration factories / getter / setter and the
 * NSURLSession factory methods so that every session created by the host app
 * picks up our connectionProxyDictionary. Also rebinds
 * CFNetworkCopySystemProxySettings for libraries that consult CFNetwork
 * directly instead of NSURLSession.
 */
@interface KHProxyEngine : NSObject

+ (void)install;
+ (void)applyProxyToConfiguration:(NSURLSessionConfiguration *)configuration;

@end

/**
 * Temporarily suspend proxy injection for our own helper requests (Clash API
 * on loopback, subscription download before any node exists). While the bypass
 * depth is > 0:
 *   - NSURLSessionConfiguration factories / factory methods do not inject the
 *     proxy dictionary,
 *   - the connectionProxyDictionary getter returns the app's own value and the
 *     setter passes through untouched.
 * Calls must be balanced. The window is short: it covers a single request.
 */
FOUNDATION_EXPORT void KHProxyEngineBypassBegin(void);
FOUNDATION_EXPORT void KHProxyEngineBypassEnd(void);
FOUNDATION_EXPORT BOOL KHProxyEngineBypassed(void);

NS_ASSUME_NONNULL_END
