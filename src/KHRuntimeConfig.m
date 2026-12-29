#import "KHRuntimeConfig.h"
#import "KHLog.h"
#import "KHSocketHook.h"
#import "KHCore.h"

#include <pthread.h>

#pragma mark - Proxy dictionary

NSDictionary *KHProxyDictionaryForProfile(KHProxyProfile *p, BOOL enabled) {
    if (!enabled || !p || ![p isValid]) return nil;

    NSString *host = [p.host stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSNumber *port = @(p.port);
    NSMutableDictionary *d = [NSMutableDictionary dictionary];

    if (p.type == KHProxyTypeSOCKS5) {
        d[@"SOCKSEnable"] = @1;
        d[@"SOCKSProxy"]  = host;
        d[@"SOCKSPort"]   = port;
    } else {
        // HTTP CONNECT proxies serve both http:// and https://. CFNetwork
        // reads HTTPEnable for http requests and HTTPSEnable for https ones;
        // filling only one of them silently bypasses the proxy for the other,
        // which is why an all-HTTPS app (YouTube) appeared to ignore HTTP
        // proxies entirely.
        d[@"HTTPEnable"]  = @1;
        d[@"HTTPProxy"]   = host;
        d[@"HTTPPort"]    = port;
        d[@"HTTPSEnable"] = @1;
        d[@"HTTPSProxy"]  = host;
        d[@"HTTPSPort"]   = port;
    }

    if (p.username.length) {
        d[@"Username"]            = p.username;
        d[@"HTTPProxyUsername"]   = p.username;
        d[@"HTTPSProxyUsername"]  = p.username;
        d[@"SOCKSProxyUsername"]  = p.username;
    }
    if (p.password.length) {
        d[@"Password"]            = p.password;
        d[@"HTTPProxyPassword"]   = p.password;
        d[@"HTTPSProxyPassword"]  = p.password;
        d[@"SOCKSProxyPassword"]  = p.password;
    }

    // Stop PAC / WPAD from overriding our explicit settings.
    d[@"ProxyAutoConfigEnable"]    = @0;
    d[@"ProxyAutoDiscoveryEnable"] = @0;
    return [d copy];
}

#pragma mark - Snapshot

@interface KHRuntimeConfig ()
@property (nonatomic, readwrite) BOOL enabled;
@property (nonatomic, readwrite) BOOL coreActive;
@property (nonatomic, readwrite) BOOL socketHookEnabled;
@property (nonatomic, readwrite) BOOL blockQUIC;
@property (nonatomic, readwrite) BOOL verboseLogging;
@property (nonatomic, readwrite) BOOL videoRelayEnabled;
@property (nonatomic, readwrite) BOOL proxyValid;
@property (nonatomic, readwrite) KHProxyType proxyType;
@property (nonatomic, readwrite, copy) NSString *host;
@property (nonatomic, readwrite) NSInteger port;
@property (nonatomic, readwrite, copy) NSString *username;
@property (nonatomic, readwrite, copy) NSString *password;
@property (nonatomic, readwrite, copy, nullable) NSDictionary *proxyDictionary;
@end

static pthread_mutex_t g_configLock = PTHREAD_MUTEX_INITIALIZER;
static KHRuntimeConfig *g_config = nil;
static NSString *g_lastProxySignature = nil;
static BOOL g_lastPublishChanged = NO;

@implementation KHRuntimeConfig

- (instancetype)initEmpty {
    if ((self = [super init])) {
        _enabled = NO;
        _coreActive = NO;
        _socketHookEnabled = NO;
        _blockQUIC = YES;
        _verboseLogging = NO;
        _videoRelayEnabled = NO;
        _proxyValid = NO;
        _proxyType = KHProxyTypeSOCKS5;
        _host = @"";
        _port = 0;
        _username = @"";
        _password = @"";
        _proxyDictionary = nil;
    }
    return self;
}

+ (instancetype)current {
    // NOTE: no dispatch_once here. -[KHSettings reload] publishes a snapshot
    // during dyld initialisation, BEFORE the first +current call. A one-time
    // initialiser would overwrite that published config with an empty one and
    // silently disable the proxy until the user saved again.
    pthread_mutex_lock(&g_configLock);
    if (!g_config) g_config = [[KHRuntimeConfig alloc] initEmpty];
    KHRuntimeConfig *snapshot = g_config;  // strong local retains under ARC
    pthread_mutex_unlock(&g_configLock);
    return snapshot;
}

+ (instancetype)testConfigWithProfile:(KHProxyProfile *)profile {
    KHRuntimeConfig *c = [[KHRuntimeConfig alloc] initEmpty];
    c.enabled = YES;
    c.proxyValid = [profile isValid];
    c.proxyType = profile.type;
    c.host = [profile.host stringByTrimmingCharactersInSet:
              [NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    c.port = profile.port;
    c.username = profile.username ?: @"";
    c.password = profile.password ?: @"";
    return c;
}

+ (void)publishFromSettings:(KHSettings *)settings {
    if (!settings) return;

    KHRuntimeConfig *fresh = [[KHRuntimeConfig alloc] initEmpty];
    KHProxyProfile *profile = settings.activeProfile;   // main-thread callers only

    // Embedded core: the manual profile is replaced by the loopback mixed
    // inbound. Everything downstream (proxy dictionary, socket hook) keeps
    // using the same fields, so no other code path needs to know.
    // Not just `running`: at cold start the core takes ~100 ms to listen and the
    // republish that follows it hops through the main queue (hundreds of ms
    // more). Any NSURLSession created in that window copies an empty proxy
    // dictionary and stays direct for its whole life - that was "no network
    // until you open the Shorts tab". Publish the loopback endpoint as soon as
    // the core is enabled and has not failed to start.
    KHCore *core = [KHCore shared];
    BOOL coreActive = settings.coreEnabled && (core.running || !core.startFailed);
    KHProxyProfile *effective = profile;
    if (coreActive) {
        KHProxyProfile *local = [KHProxyProfile blank];
        local.type = KHProxyTypeSOCKS5;
        local.host = KHCoreLoopbackHost;
        local.port = [KHCore shared].socksPort;
        local.username = @"";
        local.password = @"";
        effective = local;
    }

    fresh.enabled           = settings.enabled;
    fresh.coreActive        = coreActive;
    fresh.socketHookEnabled = settings.socketHookEnabled;
    fresh.blockQUIC         = settings.blockQUIC;
    fresh.verboseLogging    = settings.verboseLogging;
    fresh.videoRelayEnabled = settings.videoRelayEnabled;
    fresh.proxyType         = effective.type;
    fresh.host              = [effective.host stringByTrimmingCharactersInSet:
                               [NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    fresh.port              = effective.port;
    fresh.username          = effective.username ?: @"";
    fresh.password          = effective.password ?: @"";
    fresh.proxyValid        = [effective isValid];
    fresh.proxyDictionary   = KHProxyDictionaryForProfile(effective, settings.enabled);

    // Signature covers only the parameters that end up in the NSURLSession
    // proxy dictionary. socketHookEnabled / blockQUIC are read live by the
    // connect() hook, so toggling them never needs a session rebuild.
    NSString *signature = [NSString stringWithFormat:
                           @"%d|%@|%@|%ld|%@|%@",
                           fresh.enabled, KHNameForProxyType(fresh.proxyType),
                           fresh.host, (long)fresh.port,
                           fresh.username, fresh.password];

    pthread_mutex_lock(&g_configLock);
    BOOL changed = g_lastProxySignature &&
                   ![g_lastProxySignature isEqualToString:signature];
    g_config = fresh;
    g_lastProxySignature = [signature copy];
    g_lastPublishChanged = changed;
    pthread_mutex_unlock(&g_configLock);

    if (KHLogIsVerbose() != settings.verboseLogging) {
        KHLogSetVerbose(settings.verboseLogging);
    }
    KHSocketHookInvalidateCache();

    KHLogWrite(KHLogLevelInfo, @"cfg",
                @"published: enabled=%d socket=%d quic=%d type=%@ host=%@ port=%ld valid=%d",
                fresh.enabled, fresh.socketHookEnabled, fresh.blockQUIC,
                KHNameForProxyType(fresh.proxyType), fresh.host,
                (long)fresh.port, fresh.proxyValid);
    KHLogWrite(KHLogLevelInfo, @"cfg",
                @"能力: TCP代理=%@ QUIC阻断=%@ DNS=%@ 视频转发=%@",
                (fresh.enabled && fresh.socketHookEnabled) ? @"开" : @"关",
                (fresh.enabled && fresh.blockQUIC) ? @"开" : @"关",
                (fresh.enabled && fresh.socketHookEnabled)
                    ? @"代理远端(域名还原)" : @"本机(CFNetwork)",
                fresh.videoRelayEnabled ? @"开" : @"关");
    if (fresh.enabled && fresh.proxyType == KHProxyTypeSOCKS5 &&
        !fresh.socketHookEnabled) {
        // Informational, not a warning: measured on iOS 16.6.1 the proxy
        // dictionary alone carries pages and, with the video relay, video.
        // Making this a [W] sent people to enable the socket hook for nothing.
        KHLogWrite(KHLogLevelInfo, @"cfg",
                    @"SOCKS5 未启用低级重定向：连接由 CFNetwork 的 SOCKSEnable 处理，DNS 在本机解析。实测多数场景（含视频）无需开启，仅页面打不开时再尝试「低级 Socket 重定向」或改用 HTTP 代理类型。");
    }
    if (changed) {
        KHLogWrite(KHLogLevelWarning, @"cfg",
                    @"代理参数已变更：已建立的 NSURLSession 仍持有创建时的代理字典，切换不会即时生效。请重启应用（停用/启用插件）让会话重建；或开启「低级 Socket 重定向」，connect() 层每次读取当前配置，可即时生效。");
    }
}

BOOL KHConfigChangedOnLastPublish(void) {
    pthread_mutex_lock(&g_configLock);
    BOOL changed = g_lastPublishChanged;
    pthread_mutex_unlock(&g_configLock);
    return changed;
}

@end
