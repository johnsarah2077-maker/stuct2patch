#import "KHProxyEngine.h"
#import "KHSettings.h"
#import "KHRuntimeConfig.h"
#import "KHLog.h"
#import "fishhook.h"

#import <objc/runtime.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>

#pragma mark - Swizzling helper (handles inherited implementations)

static void KHSwizzle(Class cls, SEL original, SEL replacement, BOOL isClassMethod) {
    Class target = isClassMethod ? object_getClass(cls) : cls;
    Method mOriginal = class_getInstanceMethod(target, original);
    Method mReplacement = class_getInstanceMethod(target, replacement);
    if (!mOriginal || !mReplacement) {
        KHLogWarn(@"swizzle skipped (method missing): %@ %@",
                   NSStringFromClass(cls), NSStringFromSelector(original));
        return;
    }
    if (class_addMethod(target, original,
                        method_getImplementation(mReplacement),
                        method_getTypeEncoding(mReplacement))) {
        class_replaceMethod(target, replacement,
                            method_getImplementation(mOriginal),
                            method_getTypeEncoding(mOriginal));
    } else {
        method_exchangeImplementations(mOriginal, mReplacement);
    }
}

#pragma mark - Bypass (our own helper requests)

static volatile int32_t g_khBypassDepth = 0;

void KHProxyEngineBypassBegin(void) {
    __sync_fetch_and_add(&g_khBypassDepth, 1);
    KHLogThrottled(@"bypass", 5.0, KHLogLevelDebug, @"session",
                    @"bypass begin (depth=%d)", (int)g_khBypassDepth);
}

void KHProxyEngineBypassEnd(void) {
    int32_t value = __sync_sub_and_fetch(&g_khBypassDepth, 1);
    if (value < 0) {
        g_khBypassDepth = 0;
    }
}

BOOL KHProxyEngineBypassed(void) {
    return __sync_fetch_and_add(&g_khBypassDepth, 0) > 0;
}

#pragma mark - NSURLSessionConfiguration hooks

@interface NSURLSessionConfiguration (KHProxyHooks)
@end

@implementation NSURLSessionConfiguration (KHProxyHooks)

+ (NSURLSessionConfiguration *)kh_defaultSessionConfiguration {
    NSURLSessionConfiguration *config = [self kh_defaultSessionConfiguration];
    [KHProxyEngine applyProxyToConfiguration:config];
    return config;
}

+ (NSURLSessionConfiguration *)kh_ephemeralSessionConfiguration {
    NSURLSessionConfiguration *config = [self kh_ephemeralSessionConfiguration];
    [KHProxyEngine applyProxyToConfiguration:config];
    return config;
}

+ (NSURLSessionConfiguration *)kh_backgroundSessionConfigurationWithIdentifier:(NSString *)identifier {
    NSURLSessionConfiguration *config = [self kh_backgroundSessionConfigurationWithIdentifier:identifier];
    [KHProxyEngine applyProxyToConfiguration:config];
    return config;
}

/** Getter is the last line of defence: even a configuration the app built by
 *  hand reports our dictionary whenever NSURLSession reads the property. */
- (NSDictionary *)kh_connectionProxyDictionary {
    if (KHProxyEngineBypassed()) {
        return [self kh_connectionProxyDictionary]; // swizzled -> original
    }
    NSDictionary *ours = [KHRuntimeConfig current].proxyDictionary;
    if (ours) {
        // Verbose mode used to NSLog the entire dictionary on every getter
        // call (300+ multi-line entries in 25s). Throttle to one line / 10s.
        KHLogThrottled(@"getter-injected", 10.0, KHLogLevelTrace, @"session",
                        @"connectionProxyDictionary getter -> injected %@", ours);
        return ours;
    }
    return [self kh_connectionProxyDictionary]; // swizzled -> original
}

/** Some apps explicitly clear the proxy (@{}) to defeat capture tools. Keep ours. */
- (void)kh_setConnectionProxyDictionary:(NSDictionary *)dictionary {
    if (KHProxyEngineBypassed()) {
        [self kh_setConnectionProxyDictionary:dictionary]; // swizzled -> original
        return;
    }
    NSDictionary *ours = [KHRuntimeConfig current].proxyDictionary;
    if (ours && ![dictionary isEqualToDictionary:ours]) {
        KHLogThrottled(@"setter-override", 10.0, KHLogLevelDebug, @"session",
                        @"应用尝试覆盖代理字典，已保留我们的配置");
    }
    [self kh_setConnectionProxyDictionary:(ours ?: dictionary)]; // swizzled -> original
}

@end

#pragma mark - NSURLSession factory hooks

@interface NSURLSession (KHProxyHooks)
@end

@implementation NSURLSession (KHProxyHooks)

+ (NSURLSession *)kh_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration {
    [KHProxyEngine applyProxyToConfiguration:configuration];
    return [self kh_sessionWithConfiguration:configuration];
}

+ (NSURLSession *)kh_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration
                                      delegate:(nullable id<NSURLSessionDelegate>)delegate
                                 delegateQueue:(nullable NSOperationQueue *)queue {
    [KHProxyEngine applyProxyToConfiguration:configuration];
    return [self kh_sessionWithConfiguration:configuration delegate:delegate delegateQueue:queue];
}

@end

#pragma mark - CFNetworkCopySystemProxySettings

static CFDictionaryRef (*kh_orig_CFNetworkCopySystemProxySettings)(void);

static CFDictionaryRef kh_CFNetworkCopySystemProxySettings(void) {
    if (KHProxyEngineBypassed()) {
        if (kh_orig_CFNetworkCopySystemProxySettings) {
            return kh_orig_CFNetworkCopySystemProxySettings();
        }
    }
    NSDictionary *ours = [KHRuntimeConfig current].proxyDictionary;
    if (ours) {
        // "Copy" semantics: caller owns the returned dictionary.
        return (__bridge_retained CFDictionaryRef)[ours copy];
    }
    if (kh_orig_CFNetworkCopySystemProxySettings) {
        return kh_orig_CFNetworkCopySystemProxySettings();
    }
    return CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0,
                              &kCFTypeDictionaryKeyCallBacks,
                              &kCFTypeDictionaryValueCallBacks);
}

#pragma mark - KHProxyEngine

@implementation KHProxyEngine

+ (void)applyProxyToConfiguration:(NSURLSessionConfiguration *)configuration {
    if (!configuration) return;
    if (KHProxyEngineBypassed()) return;
    NSDictionary *dictionary = [KHRuntimeConfig current].proxyDictionary;
    if (dictionary) {
        [configuration setConnectionProxyDictionary:dictionary];
        KHLogThrottled(@"apply-config", 10.0, KHLogLevelDebug, @"session",
                        @"已注入 NSURLSession 代理字典: %@", dictionary);
    }
    // When disabled we deliberately leave the app's own configuration untouched.
}

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class configClass = [NSURLSessionConfiguration class];
        KHSwizzle(configClass, @selector(defaultSessionConfiguration),
                   @selector(kh_defaultSessionConfiguration), YES);
        KHSwizzle(configClass, @selector(ephemeralSessionConfiguration),
                   @selector(kh_ephemeralSessionConfiguration), YES);
        KHSwizzle(configClass, @selector(backgroundSessionConfigurationWithIdentifier:),
                   @selector(kh_backgroundSessionConfigurationWithIdentifier:), YES);
        KHSwizzle(configClass, @selector(connectionProxyDictionary),
                   @selector(kh_connectionProxyDictionary), NO);
        KHSwizzle(configClass, @selector(setConnectionProxyDictionary:),
                   @selector(kh_setConnectionProxyDictionary:), NO);

        Class sessionClass = [NSURLSession class];
        KHSwizzle(sessionClass, @selector(sessionWithConfiguration:),
                   @selector(kh_sessionWithConfiguration:), YES);
        KHSwizzle(sessionClass, @selector(sessionWithConfiguration:delegate:delegateQueue:),
                   @selector(kh_sessionWithConfiguration:delegate:delegateQueue:), YES);

        struct rebinding rebindings[] = {
            { "CFNetworkCopySystemProxySettings",
              (void *)kh_CFNetworkCopySystemProxySettings,
              (void **)&kh_orig_CFNetworkCopySystemProxySettings },
        };
        kh_rebind_symbols(rebindings, sizeof(rebindings) / sizeof(rebindings[0]));

        if (!kh_orig_CFNetworkCopySystemProxySettings) {
            kh_orig_CFNetworkCopySystemProxySettings = (CFDictionaryRef (*)(void))
                dlsym(RTLD_DEFAULT, "CFNetworkCopySystemProxySettings");
        }

        KHLogWrite(KHLogLevelInfo, @"hook",
                    @"NSURLSession proxy engine installed (CFNetwork orig=%@)",
                    kh_orig_CFNetworkCopySystemProxySettings ? @"OK" : @"MISSING");
    });
}

@end
