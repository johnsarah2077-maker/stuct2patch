#import "KHVersion.h"

/*
 * The CI build writes build/KHBuildInfo.h (via `make`) before compiling.
 * A local build without that file falls back to the development constants,
 * so the project always compiles standalone.
 */
#if __has_include("KHBuildInfo.h")
#include "KHBuildInfo.h"
#else
#define KH_BUILD_VERSION @"0.2.0-dev"
#define KH_BUILD_ID      @"local"
#define KH_BUILD_VERSION_C "0.2.0-dev"
#define KH_BUILD_ID_C      "local"
#endif

NSString *KHVersionString(void)     { return KH_BUILD_VERSION; }
NSString *KHBuildString(void)       { return KH_BUILD_ID; }
NSString *KHFullVersionString(void) { return [NSString stringWithFormat:@"%@+%@", KH_BUILD_VERSION, KH_BUILD_ID]; }

const char *KHVersionCString(void) {
    return "Keyhole/" KH_BUILD_VERSION_C "+" KH_BUILD_ID_C;
}
