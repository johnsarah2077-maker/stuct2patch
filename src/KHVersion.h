#import <Foundation/Foundation.h>

#ifndef KHVersion_h
#define KHVersion_h

NS_ASSUME_NONNULL_BEGIN

/** Marketing version, e.g. "0.2.0" or "0.2.0-dev.42". */
FOUNDATION_EXPORT NSString *KHVersionString(void);
/** Build identifier, usually the short git sha, e.g. "a1b2c3d". */
FOUNDATION_EXPORT NSString *KHBuildString(void);
/** "0.2.0+abc1234" — shown in the panel footer and the first log line. */
FOUNDATION_EXPORT NSString *KHFullVersionString(void);

/** Visible in the binary via `strings`: "Keyhole/0.2.0+abc1234". */
FOUNDATION_EXPORT const char *KHVersionCString(void) __attribute__((visibility("default")));

NS_ASSUME_NONNULL_END

#endif /* KHVersion_h */
