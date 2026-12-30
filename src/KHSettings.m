#import "KHSettings.h"
#import "KHLog.h"
#import "KHRuntimeConfig.h"

NSString *KHNameForProxyType(KHProxyType type) {
    switch (type) {
        case KHProxyTypeSOCKS5: return @"SOCKS5";
        case KHProxyTypeHTTP:   return @"HTTP";
        case KHProxyTypeHTTPS:  return @"HTTPS";
    }
    return @"SOCKS5";
}

#pragma mark - Defensive decoding

/** NSUserDefaults can hold stale or corrupted values from an older build.
 *  Never let a non-string reach code that sends it Objective-C string
 *  messages — that was a common source of an EXC_BAD_ACCESS when the panel
 *  opened. */
static NSString *KHStringValue(id value) {
    return [value isKindOfClass:[NSString class]] ? (NSString *)value : @"";
}

static NSInteger KHIntegerValue(id value, NSInteger fallback) {
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value integerValue];
    if ([value isKindOfClass:[NSString class]]) return [(NSString *)value integerValue];
    return fallback;
}

#pragma mark - KHProxyProfile

@implementation KHProxyProfile

+ (instancetype)blank {
    KHProxyProfile *p = [[KHProxyProfile alloc] init];
    p.identifier = [[NSUUID UUID] UUIDString];
    p.type = KHProxyTypeSOCKS5;
    p.host = @"";
    p.port = 7890;
    p.username = @"";
    p.password = @"";
    return p;
}

+ (instancetype)profileWithDictionary:(NSDictionary *)dict {
    KHProxyProfile *p = [[KHProxyProfile alloc] init];
    if (![dict isKindOfClass:[NSDictionary class]]) dict = @{};

    p.identifier = KHStringValue(dict[@"id"]);
    if (!p.identifier.length) p.identifier = [[NSUUID UUID] UUIDString];

    NSInteger type = KHIntegerValue(dict[@"type"], KHProxyTypeSOCKS5);
    if (type < KHProxyTypeSOCKS5 || type > KHProxyTypeHTTPS) type = KHProxyTypeSOCKS5;
    p.type = (KHProxyType)type;

    p.host     = KHStringValue(dict[@"host"]);
    p.port     = KHIntegerValue(dict[@"port"], 7890);
    p.username = KHStringValue(dict[@"username"]);
    p.password = KHStringValue(dict[@"password"]);
    return p;
}

- (NSDictionary *)dictionaryValue {
    return @{
        @"id":       self.identifier ?: @"",
        @"type":     @(self.type),
        @"host":     self.host ?: @"",
        @"port":     @(self.port),
        @"username": self.username ?: @"",
        @"password": self.password ?: @"",
    };
}

- (NSString *)displayAddress {
    NSString *h = self.host.length ? self.host : @"未设置";
    return [NSString stringWithFormat:@"%@:%ld", h, (long)self.port];
}

- (NSString *)typeName {
    return KHNameForProxyType(self.type);
}

- (BOOL)isValid {
    NSString *h = [self.host stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return h.length > 0 && self.port > 0 && self.port <= 65535;
}

@end

#pragma mark - KHSettings

static NSString * const kEnabled   = @"KH.enabled";
static NSString * const kSocket   = @"KH.socketHookEnabled";
static NSString * const kQUIC     = @"KH.blockQUIC";
static NSString * const kCalls    = @"KH.proxyCalls";
static NSString * const kVerbose  = @"KH.verboseLogging";
static NSString * const kVideo    = @"KH.videoRelayEnabled";
static NSString * const kProfiles = @"KH.profiles";
static NSString * const kActive   = @"KH.activeIndex";
static NSString * const kCoreEnabled  = @"KH.coreEnabled";
static NSString * const kCoreSubURL   = @"KH.coreSubscriptionURL";
static NSString * const kCoreNodes    = @"KH.coreNodesJSON";
static NSString * const kCoreLocalNodes = @"KH.coreLocalNodesJSON";
static NSString * const kCoreSelected = @"KH.coreSelected";

@implementation KHSettings {
    NSUserDefaults *_defaults;
    NSString *_keyPrefix;
}

/** LiveContainer can host several guest apps in a single process, where
 *  standardUserDefaults may be shared. Namespace every key with the main
 *  bundle id so a global tweak folder cannot leak one app's proxy config. */
- (NSString *)keyFor:(NSString *)name {
    return _keyPrefix.length ? [_keyPrefix stringByAppendingString:name] : name;
}

+ (instancetype)shared {
    static KHSettings *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[KHSettings alloc] init];
    });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _defaults = [NSUserDefaults standardUserDefaults];
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier] ?: @"Keyhole";
        NSCharacterSet *allowed = [NSCharacterSet alphanumericCharacterSet];
        NSString *safe = [[bundleID componentsSeparatedByCharactersInSet:[allowed invertedSet]]
                          componentsJoinedByString:@"."];
        _keyPrefix = [NSString stringWithFormat:@"KH.%@.", safe.length ? safe : @"Keyhole"];
        [self reload];
    }
    return self;
}

- (void)reload {
    // Defaults: proxy OFF until the user configures a valid profile.
    _enabled            = [_defaults objectForKey:[self keyFor:kEnabled]] ? [_defaults boolForKey:[self keyFor:kEnabled]] : NO;
    _socketHookEnabled  = [_defaults objectForKey:[self keyFor:kSocket]]  ? [_defaults boolForKey:[self keyFor:kSocket]]  : NO;
    _blockQUIC          = [_defaults objectForKey:[self keyFor:kQUIC]]    ? [_defaults boolForKey:[self keyFor:kQUIC]]    : YES;
    _proxyCalls         = [_defaults objectForKey:[self keyFor:kCalls]]   ? [_defaults boolForKey:[self keyFor:kCalls]]   : NO;
    _verboseLogging     = [_defaults objectForKey:[self keyFor:kVerbose]] ? [_defaults boolForKey:[self keyFor:kVerbose]] : NO;
    _videoRelayEnabled  = [_defaults objectForKey:[self keyFor:kVideo]]   ? [_defaults boolForKey:[self keyFor:kVideo]]   : NO;
    _activeIndex        = [_defaults objectForKey:[self keyFor:kActive]]  ? [_defaults integerForKey:[self keyFor:kActive]] : 0;

    // The three "advanced" switches are not exposed in the panel any more:
    // TCP socket redirection, QUIC blocking and the AVFoundation video relay
    // are always on whenever a proxy is enabled.
    _socketHookEnabled  = YES;
    _blockQUIC          = YES;
    _videoRelayEnabled  = YES;

    _coreEnabled       = [_defaults objectForKey:[self keyFor:kCoreEnabled]] ? [_defaults boolForKey:[self keyFor:kCoreEnabled]] : NO;
    _coreSubscriptionURL = KHStringValue([_defaults objectForKey:[self keyFor:kCoreSubURL]]);
    _coreNodesJSON     = KHStringValue([_defaults objectForKey:[self keyFor:kCoreNodes]]);
    _coreLocalNodesJSON = KHStringValue([_defaults objectForKey:[self keyFor:kCoreLocalNodes]]);
    _coreSelected      = KHStringValue([_defaults objectForKey:[self keyFor:kCoreSelected]]);

    NSArray *stored = [_defaults arrayForKey:[self keyFor:kProfiles]];
    NSMutableArray *list = [NSMutableArray array];
    for (id item in stored) {
        if ([item isKindOfClass:[NSDictionary class]]) {
            [list addObject:[KHProxyProfile profileWithDictionary:item]];
        }
    }
    if (list.count == 0) {
        [list addObject:[KHProxyProfile blank]];
    }
    _profiles = list;
    if (_activeIndex < 0 || _activeIndex >= (NSInteger)_profiles.count) {
        _activeIndex = 0;
    }
    [self publish];
}

- (void)publish {
    [KHRuntimeConfig publishFromSettings:self];
}

- (void)save {
    [_defaults setBool:_enabled           forKey:[self keyFor:kEnabled]];
    [_defaults setBool:_socketHookEnabled forKey:[self keyFor:kSocket]];
    [_defaults setBool:_blockQUIC         forKey:[self keyFor:kQUIC]];
    [_defaults setBool:_proxyCalls        forKey:[self keyFor:kCalls]];
    [_defaults setBool:_verboseLogging    forKey:[self keyFor:kVerbose]];
    [_defaults setBool:_videoRelayEnabled  forKey:[self keyFor:kVideo]];
    [_defaults setInteger:_activeIndex    forKey:[self keyFor:kActive]];

    [_defaults setBool:_coreEnabled forKey:[self keyFor:kCoreEnabled]];
    [_defaults setObject:(_coreSubscriptionURL ?: @"") forKey:[self keyFor:kCoreSubURL]];
    [_defaults setObject:(_coreNodesJSON ?: @"") forKey:[self keyFor:kCoreNodes]];
    [_defaults setObject:(_coreLocalNodesJSON ?: @"") forKey:[self keyFor:kCoreLocalNodes]];
    [_defaults setObject:(_coreSelected ?: @"") forKey:[self keyFor:kCoreSelected]];

    NSMutableArray *raw = [NSMutableArray arrayWithCapacity:_profiles.count];
    for (KHProxyProfile *p in _profiles) {
        [raw addObject:[p dictionaryValue]];
    }
    [_defaults setObject:raw forKey:[self keyFor:kProfiles]];
    // NSUserDefaults writes asynchronously; synchronize makes the change visible
    // immediately to any code path that reads defaults on another thread.
    [_defaults synchronize];
    KHLog(@"settings saved: enabled=%d socket=%d quic=%d verbose=%d video=%d active=%ld profiles=%lu",
           _enabled, _socketHookEnabled, _blockQUIC, _verboseLogging, _videoRelayEnabled,
           (long)_activeIndex, (unsigned long)_profiles.count);
    [self publish];
}

- (KHProxyProfile *)activeProfile {
    if (_activeIndex >= 0 && _activeIndex < (NSInteger)_profiles.count) {
        return _profiles[_activeIndex];
    }
    return _profiles.firstObject;
}

- (void)addProfile:(KHProxyProfile *)profile {
    [_profiles addObject:profile];
    _activeIndex = (NSInteger)_profiles.count - 1;
    [self publish];
}

- (void)removeProfileAtIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)_profiles.count || _profiles.count <= 1) return;
    [_profiles removeObjectAtIndex:index];
    if (_activeIndex >= (NSInteger)_profiles.count) {
        _activeIndex = (NSInteger)_profiles.count - 1;
    } else if (_activeIndex > index) {
        _activeIndex--;
    }
    [self publish];
}

/** Delegates to the single source of truth so NSURLSession hooks and the
 *  runtime snapshot can never disagree about the dictionary contents. */
- (NSDictionary *)connectionProxyDictionary {
    return KHProxyDictionaryForProfile(self.activeProfile, self.enabled);
}

@end
