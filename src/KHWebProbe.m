#import "KHWebProbe.h"
#import "KHLog.h"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

/*
 * WKWebView observation.
 *
 * WebKit cannot be referenced as a linked class here: this dylib is dlopen()ed
 * into apps that may never load WebKit, and a hard class reference would make
 * dyld refuse the whole dylib. So everything goes through the runtime: look the
 * class up by name, swap method IMPs with plain C functions.
 *
 * Nothing is modified — each hook logs and calls the original.
 */

static IMP kh_wk_orig_initFrameConfig = NULL;
static IMP kh_wk_orig_loadRequest = NULL;
static IMP kh_wk_orig_loadHTML = NULL;
static IMP kh_wk_orig_loadFileURL = NULL;
static BOOL kh_wk_installed = NO;

static void KHWebLogURL(id url, NSString *where) {
    @try {
        if (![url isKindOfClass:[NSURL class]]) return;
        NSURL *u = (NSURL *)url;
        NSString *s = u.absoluteString ?: @"(nil)";
        if (s.length > 200) s = [s substringToIndex:200];
        KHLogThrottled([NSString stringWithFormat:@"wkweb-%@-%@", where, u.host ?: @"?"],
                       5.0, KHLogLevelInfo, @"video",
                       @"WKWebView %@ → %@", where, s);
    } @catch (NSException *exception) {}
}

static id kh_wk_initWithFrame_configuration(id self, SEL _cmd, CGRect frame, id configuration) {
    @try {
        NSString *cls = NSStringFromClass([self class]) ?: @"?";
        NSString *cfg = configuration ? NSStringFromClass([configuration class]) : @"nil";
        KHLogThrottled(@"wkweb-init", 3.0, KHLogLevelInfo, @"video",
                       @"WKWebView init class=%@ config=%@", cls, cfg);
    } @catch (NSException *exception) {}
    return ((id (*)(id, SEL, CGRect, id))kh_wk_orig_initFrameConfig)(self, _cmd, frame, configuration);
}

static void kh_wk_loadRequest(id self, SEL _cmd, id request) {
    @try {
        if ([request isKindOfClass:[NSURLRequest class]]) {
            KHWebLogURL([(NSURLRequest *)request URL], @"loadRequest");
        }
    } @catch (NSException *exception) {}
    ((void (*)(id, SEL, id))kh_wk_orig_loadRequest)(self, _cmd, request);
}

static void kh_wk_loadHTMLString(id self, SEL _cmd, id string, id baseURL) {
    @try {
        NSUInteger len = [string isKindOfClass:[NSString class]] ? [(NSString *)string length] : 0;
        KHLogThrottled(@"wkweb-html", 3.0, KHLogLevelInfo, @"video",
                       @"WKWebView loadHTMLString len=%lu base=%@",
                       (unsigned long)len, baseURL ?: @"nil");
        KHWebLogURL(baseURL, @"loadHTMLString(baseURL)");
    } @catch (NSException *exception) {}
    ((void (*)(id, SEL, id, id))kh_wk_orig_loadHTML)(self, _cmd, string, baseURL);
}

static void kh_wk_loadFileURL(id self, SEL _cmd, id URL, id readAccessURL) {
    @try { KHWebLogURL(URL, @"loadFileURL"); } @catch (NSException *exception) {}
    ((void (*)(id, SEL, id, id))kh_wk_orig_loadFileURL)(self, _cmd, URL, readAccessURL);
}

static BOOL KHWebSwap(Class cls, SEL sel, IMP replacement, IMP *store) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        KHLogWrite(KHLogLevelWarning, @"video", @"WKWebView %@ 不存在，跳过",
                   NSStringFromSelector(sel));
        return NO;
    }
    *store = method_getImplementation(m);
    method_setImplementation(m, replacement);
    return YES;
}

/** Returns YES once the hooks are in place (or WebKit is present but has no
 *  WKWebView class, in which case there is nothing to hook). */
static BOOL KHWebInstallHooks(void) {
    if (kh_wk_installed) return YES;
    Class wk = objc_getClass("WKWebView");
    if (!wk) return NO;

    KHWebSwap(wk, NSSelectorFromString(@"initWithFrame:configuration:"),
              (IMP)kh_wk_initWithFrame_configuration, &kh_wk_orig_initFrameConfig);
    KHWebSwap(wk, NSSelectorFromString(@"loadRequest:"),
              (IMP)kh_wk_loadRequest, &kh_wk_orig_loadRequest);
    KHWebSwap(wk, NSSelectorFromString(@"loadHTMLString:baseURL:"),
              (IMP)kh_wk_loadHTMLString, &kh_wk_orig_loadHTML);
    KHWebSwap(wk, NSSelectorFromString(@"loadFileURL:allowingReadAccessToURL:"),
              (IMP)kh_wk_loadFileURL, &kh_wk_orig_loadFileURL);

    if (!kh_wk_orig_initFrameConfig && !kh_wk_orig_loadRequest) return NO;
    kh_wk_installed = YES;

    Class wds = objc_getClass("WKWebsiteDataStore");
    BOOL proxyAPI = wds && [wds instancesRespondToSelector:NSSelectorFromString(@"proxyConfigurations")];
    KHLogWrite(KHLogLevelInfo, @"video",
               @"WKWebView 观测已安装（WKWebsiteDataStore.proxyConfigurations=%@）",
               proxyAPI ? @"有" : @"无");
    return YES;
}

static void KHWebProbeAttempt(int attempt) {
    if (KHWebInstallHooks()) return;
    if (attempt < 150) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            KHWebProbeAttempt(attempt + 1);
        });
    } else {
        KHLogWrite(KHLogLevelWarning, @"video",
                   @"5 分钟内 WKWebView 类未出现（该 App 未加载 WebKit，视频不是 WebView 播放）");
    }
}

void KHWebProbeInstall(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        KHWebProbeAttempt(0);
    });
}
