#import "KHCore.h"
#import "KHSettings.h"
#import "KHLog.h"
#import "KHProxyEngine.h"

#if KH_WITH_CORE
#import <Keyholecore/Keyholecore.h>
#endif

NSString * const KHCoreLoopbackHost = @"127.0.0.1";
const NSInteger KHCoreDefaultSocksPort = 10808;
const NSInteger KHCoreDefaultClashPort = 9090;
NSString * const KHCoreDelayTestURL = @"https://www.gstatic.com/generate_204";
NSString * const KHCoreSelectorName = @"proxy";

@interface KHCoreNode ()
@property (nonatomic, copy, readwrite) NSString *name;
@property (nonatomic, copy, readwrite) NSString *type;
@property (nonatomic, readwrite) BOOL info;
@end

@implementation KHCoreNode
@end

@interface KHCore ()
@property (atomic, readwrite) BOOL running;
@property (atomic, readwrite) BOOL startFailed;
@property (nonatomic, readwrite) NSInteger socksPort;
@property (nonatomic, readwrite) NSInteger clashPort;
@property (nonatomic, readwrite, copy) NSArray<KHCoreNode *> *nodes;
@property (nonatomic, copy) NSString *secret;
@end

@implementation KHCore {
    dispatch_queue_t _queue;
    BOOL _coreSetup;
    NSString *_loadedNodesJSON;
    unsigned long long _coreLogOffset;
}

+ (instancetype)shared {
    static KHCore *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[KHCore alloc] init];
    });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("com.sociart.keyhole.core", DISPATCH_QUEUE_SERIAL);
        _socksPort = KHCoreDefaultSocksPort;
        _clashPort = KHCoreDefaultClashPort;
        _secret = [self randomHex16];
        _nodes = @[];
        // NOTE: do not touch KHSettings here. +shared can be reached from
        // KHRuntimeConfig's publish during KHSettings' own dispatch_once
        // block; calling back into +[KHSettings shared] there re-enters the
        // once token and libdispatch kills the process with
        // "trying to lock recursively". Nodes are synced lazily instead.
        _loadedNodesJSON = nil;
    }
    return self;
}

- (BOOL)available {
#if KH_WITH_CORE
    return YES;
#else
    return NO;
#endif
}

- (NSString *)randomHex16 {
    unsigned char bytes[16];
    arc4random_buf(bytes, sizeof(bytes));
    NSMutableString *hex = [NSMutableString stringWithCapacity:32];
    for (size_t i = 0; i < sizeof(bytes); i++) {
        [hex appendFormat:@"%02x", bytes[i]];
    }
    return hex;
}

/** Subscription nodes followed by the locally imported ones, with names made
 *  unique. Local nodes live in their own setting so a subscription refresh
 *  never overwrites them. */
- (NSString *)mergedNodesJSON {
    KHSettings *s = [KHSettings shared];
    NSString *sub = s.coreNodesJSON ?: @"";
    NSString *local = s.coreLocalNodesJSON ?: @"";
    if (!local.length) return sub;

    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet<NSString *> *used = [NSMutableSet set];
    for (NSString *json in @[sub, local]) {
        if (!json.length) continue;
        NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if (![parsed isKindOfClass:[NSArray class]]) continue;
        for (id item in (NSArray *)parsed) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSMutableDictionary *dict = [(NSDictionary *)item mutableCopy];
            NSString *name = [dict[@"name"] isKindOfClass:[NSString class]] ? dict[@"name"] : @"";
            if (!name.length) name = @"node";
            NSString *unique = name;
            NSInteger n = 2;
            while ([used containsObject:unique]) {
                unique = [NSString stringWithFormat:@"%@ (%ld)", name, (long)n++];
            }
            [used addObject:unique];
            dict[@"name"] = unique;
            [out addObject:dict];
        }
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:out options:0 error:NULL];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : sub;
}

- (NSArray<KHCoreNode *> *)nodes {
    NSString *json = [self mergedNodesJSON] ?: @"";
    if (_loadedNodesJSON == nil || ![_loadedNodesJSON isEqualToString:json]) {
        [self reloadNodes];
    }
    return _nodes;
}

- (NSArray<KHCoreNode *> *)localNodes {
    NSArray<KHCoreNode *> *all = self.nodes;
    if (!all.count) return @[];
    // merged list = subscription entries followed by local ones
    NSUInteger subCount = 0;
    NSString *sub = [KHSettings shared].coreNodesJSON ?: @"";
    if (sub.length) {
        NSData *d = [sub dataUsingEncoding:NSUTF8StringEncoding];
        id p = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
        if ([p isKindOfClass:[NSArray class]]) subCount = [(NSArray *)p count];
    }
    if (subCount >= all.count) return @[];
    return [all subarrayWithRange:NSMakeRange(subCount, all.count - subCount)];
}

- (void)reloadNodes {
    NSString *json = [self mergedNodesJSON] ?: @"";
    _loadedNodesJSON = [json copy];
    if (!json.length) {
        self.nodes = @[];
        return;
    }
    NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
    id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    if (![parsed isKindOfClass:[NSArray class]]) {
        self.nodes = @[];
        return;
    }
    NSMutableArray<KHCoreNode *> *list = [NSMutableArray array];
    for (id item in (NSArray *)parsed) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *dict = (NSDictionary *)item;
        KHCoreNode *node = [[KHCoreNode alloc] init];
        node.name = [dict[@"name"] isKindOfClass:[NSString class]] ? dict[@"name"] : @"";
        node.type = [dict[@"type"] isKindOfClass:[NSString class]] ? dict[@"type"] : @"";
        node.info = [dict[@"info"] isKindOfClass:[NSNumber class]] && [dict[@"info"] boolValue];
        if (node.name.length) [list addObject:node];
    }
    self.nodes = [list copy];
}

- (NSString *)selectedNode {
    KHSettings *s = [KHSettings shared];
    if (s.coreSelected.length) return s.coreSelected;
    for (KHCoreNode *node in self.nodes) {
        if (!node.info) return node.name;
    }
    return nil;
}

- (NSError *)errorWithMessage:(NSString *)message {
    return [NSError errorWithDomain:@"com.sociart.keyhole.core"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"core error"}];
}

- (void)reportError:(NSError *)error to:(void (^ _Nullable)(NSError * _Nullable))completion {
    if (!completion) return;
    dispatch_async(dispatch_get_main_queue(), ^{ completion(error); });
}

/** Start failure: remember it and republish so the runtime config stops
 *  pointing at the loopback port (see KHRuntimeConfig.coreActive). */
- (void)reportStartFailure:(NSError *)error to:(void (^ _Nullable)(NSError * _Nullable))completion {
    self.startFailed = YES;
    [self reportError:error to:completion];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[KHSettings shared] publish];
    });
}

static NSString *KHURLEncode(NSString *value) {
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
                               @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~"];
    return [value stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: value;
}

#pragma mark - Lifecycle

- (void)startIfNeeded {
    if (![KHSettings shared].coreEnabled) return;
    if (self.running) return;
    [self startWithCompletion:^(NSError * _Nullable error) {
        if (error) {
            KHLogWrite(KHLogLevelWarning, @"core", @"启动失败: %@", error.localizedDescription);
        }
    }];
}

- (void)startWithCompletion:(void (^ _Nullable)(NSError * _Nullable error))completion {
#if KH_WITH_CORE
    dispatch_async(_queue, ^{
        [self reloadNodes];
        if (self.nodes.count == 0) {
            [self reportStartFailure:[self errorWithMessage:@"没有节点：请先导入订阅"] to:completion];
            return;
        }
        if (self.running) {
            KeyholecoreStop(NULL);
            self.running = NO;
        }
        if (!self->_coreSetup) {
            NSString *base = NSTemporaryDirectory() ?: @"/tmp";
            NSString *work = [base stringByAppendingPathComponent:@"keyhole-core"];
            NSString *temp = [work stringByAppendingPathComponent:@"tmp"];
            [[NSFileManager defaultManager] createDirectoryAtPath:temp
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:NULL];
            KeyholecoreSetup(work, temp, NULL);
            self->_coreSetup = YES;
        }
        KHSettings *settings = [KHSettings shared];
        NSString *selected = self.selectedNode ?: @"";
        NSError *error = nil;
        NSString *config = KeyholecoreBuildConfig([self mergedNodesJSON] ?: @"",
                                                   selected,
                                                   (int32_t)self.socksPort,
                                                   (int32_t)self.clashPort,
                                                   self.secret,
                                                   &error);
        if (!config.length) {
            [self reportStartFailure:(error ?: [self errorWithMessage:@"生成核心配置失败"]) to:completion];
            return;
        }
        // Start every session with a fresh sing-box.log: the file is appended
        // across launches, and re-reading last session's lines hid [video] logs.
        [[NSFileManager defaultManager] removeItemAtPath:[self coreLogFilePath] error:NULL];
        _coreLogOffset = 0;
        NSError *startError = nil;
        BOOL ok = KeyholecoreStart(config, &startError);
        if (!ok) {
            [self reportStartFailure:(startError ?: [self errorWithMessage:@"sing-box 启动失败"]) to:completion];
            return;
        }
        self.startFailed = NO;
        self.running = YES;
        [self dumpCoreLogTail];
        KHLogWrite(KHLogLevelInfo, @"core",
                    @"sing-box %@ 已启动 | socks=%@:%ld clash=%@:%ld nodes=%lu selected=%@",
                    KeyholecoreVersion(), KHCoreLoopbackHost, (long)self.socksPort,
                    KHCoreLoopbackHost, (long)self.clashPort,
                    (unsigned long)self.nodes.count, self.selectedNode ?: @"-");
        dispatch_async(dispatch_get_main_queue(), ^{
            [[KHSettings shared] publish];
        });
        [self reportError:nil to:completion];
    });
#else
    [self reportStartFailure:[self errorWithMessage:@"此构建未包含内置核心（KH_WITH_CORE）"] to:completion];
#endif
}

- (NSString *)coreLogFilePath {
    NSString *base = NSTemporaryDirectory() ?: @"/tmp";
    return [[base stringByAppendingPathComponent:@"keyhole-core"]
            stringByAppendingPathComponent:@"sing-box.log"];
}

/** sing-box writes its own log to <workdir>/sing-box.log. Copy new lines into
 *  Keyhole's ring log (incremental, by byte offset) so "查看运行日志" / copy
 *  shows core-side errors too. */
- (void)dumpCoreLogTail {
    NSString *path = [self coreLogFilePath];
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!handle) return;
    @try {
        unsigned long long size = [handle seekToEndOfFile];
        if (size > 0 && size > _coreLogOffset) {
            [handle seekToFileOffset:_coreLogOffset];
            NSData *data = [handle readDataToEndOfFile];
            _coreLogOffset = size;
            NSString *text = data.length
                ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
            if (text.length) {
                // Only WARN/ERROR lines: INFO lines (one per connection) used
                // to flood the 600-line ring log and push [video] lines out.
                NSMutableArray<NSString *> *kept = [NSMutableArray array];
                for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
                    NSString *trimmed = [line stringByTrimmingCharactersInSet:
                                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    if (!trimmed.length) continue;
                    if ([trimmed containsString:@"ERROR"] || [trimmed containsString:@"WARN"] ||
                        [trimmed containsString:@"FATAL"]) {
                        [kept addObject:trimmed];
                    }
                }
                NSUInteger start = kept.count > 60 ? kept.count - 60 : 0;
                for (NSUInteger i = start; i < kept.count; i++) {
                    KHLogWrite(KHLogLevelInfo, @"sbox", @"%@", kept[i]);
                }
            }
        }
        [handle closeFile];
    } @catch (NSException *exception) {
        // ignore: logging must never break the core
    }
}

- (void)stop {
#if KH_WITH_CORE
    dispatch_async(_queue, ^{
        if (!self.running) return;
        KeyholecoreStop(NULL);
        self.running = NO;
        self.startFailed = NO;
        KHLogWrite(KHLogLevelInfo, @"core", @"sing-box 已停止");
        dispatch_async(dispatch_get_main_queue(), ^{
            [[KHSettings shared] publish];
        });
    });
#endif
}

- (void)reloadWithCompletion:(void (^ _Nullable)(NSError * _Nullable error))completion {
    if (![KHSettings shared].coreEnabled) {
        [self reportError:nil to:completion];
        return;
    }
    [self startWithCompletion:completion];
}

#pragma mark - Subscription import

- (void)importSubscriptionFromURL:(NSString *)url
                       completion:(void (^ _Nullable)(NSError * _Nullable error,
                                                       NSUInteger count))completion {
    NSString *trimmed = [url stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSURL *remote = trimmed.length ? [NSURL URLWithString:trimmed] : nil;
    if (!remote || !remote.scheme.length) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion([self errorWithMessage:@"订阅地址无效"], 0);
            });
        }
        return;
    }
    KHLogWrite(KHLogLevelInfo, @"core", @"开始拉取订阅: %@", trimmed);
    KHProxyEngineBypassBegin();
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 20.0;
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:remote
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalAndRemoteCacheData
                                                       timeoutInterval:20.0];
    // Some subscription providers look at the UA to decide YAML vs base64.
    [request setValue:@"clash-verge/v2.0" forHTTPHeaderField:@"User-Agent"];
    [[session dataTaskWithRequest:request
                completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        KHProxyEngineBypassEnd();
        [session finishTasksAndInvalidate];
        if (error) {
            KHLogWrite(KHLogLevelWarning, @"core", @"订阅拉取失败: %@", error.localizedDescription);
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(error, 0); });
            }
            return;
        }
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            NSInteger code = [(NSHTTPURLResponse *)response statusCode];
            if (code < 200 || code >= 300) {
                if (completion) {
                    NSString *message = [NSString stringWithFormat:@"订阅服务器返回 HTTP %ld", (long)code];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        completion([self errorWithMessage:message], 0);
                    });
                }
                return;
            }
        }
        NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        if (!text.length) {
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion([self errorWithMessage:@"订阅内容为空"], 0);
                });
            }
            return;
        }
        [[KHSettings shared] setCoreSubscriptionURL:trimmed];
        [self importSubscriptionText:text completion:completion];
    }] resume];
}

- (void)importSubscriptionText:(NSString *)text
                    completion:(void (^ _Nullable)(NSError * _Nullable error,
                                                    NSUInteger count))completion {
#if KH_WITH_CORE
    dispatch_async(_queue, ^{
        NSError *error = nil;
        NSString *json = KeyholecoreParseSubscription(text ?: @"", &error);
        if (!json.length) {
            [self reportError:(error ?: [self errorWithMessage:@"订阅解析失败"]) to:^(NSError *e) {
                if (completion) completion(e, 0);
            }];
            return;
        }
        NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if (![parsed isKindOfClass:[NSArray class]] || [(NSArray *)parsed count] == 0) {
            [self reportError:[self errorWithMessage:@"订阅里没有可用节点"] to:^(NSError *e) {
                if (completion) completion(e, 0);
            }];
            return;
        }
        NSArray *list = (NSArray *)parsed;
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        for (id item in list) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            if ([item[@"info"] isKindOfClass:[NSNumber class]] && [item[@"info"] boolValue]) continue;
            if ([item[@"name"] isKindOfClass:[NSString class]]) [names addObject:item[@"name"]];
        }
        NSUInteger count = names.count;
        dispatch_async(dispatch_get_main_queue(), ^{
            KHSettings *settings = [KHSettings shared];
            settings.coreNodesJSON = json;
            if (!settings.coreSelected.length || ![names containsObject:settings.coreSelected]) {
                settings.coreSelected = names.firstObject ?: @"";
            }
            [settings save];
            [self reloadNodes];
            KHLogWrite(KHLogLevelInfo, @"core", @"订阅导入完成: %lu 个节点，当前选择 %@",
                        (unsigned long)count, settings.coreSelected ?: @"-");
            if (settings.coreEnabled) {
                [self startWithCompletion:^(NSError * _Nullable startError) {
                    if (completion) completion(startError, count);
                }];
            } else if (completion) {
                completion(nil, count);
            }
        });
    });
#else
    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion([self errorWithMessage:@"此构建未包含内置核心（KH_WITH_CORE）"], 0);
        });
    }
#endif
}

#pragma mark - 本地节点 (hand-imported share links)

- (void)importLocalNodesText:(NSString *)text
                  completion:(void (^ _Nullable)(NSError * _Nullable error,
                                                 NSUInteger added,
                                                 NSUInteger total))completion {
#if KH_WITH_CORE
    dispatch_async(_queue, ^{
        NSError *error = nil;
        NSString *json = KeyholecoreParseSubscription(text ?: @"", &error);
        if (!json.length) {
            [self reportError:(error ?: [self errorWithMessage:@"节点链接解析失败"]) to:^(NSError *e) {
                if (completion) completion(e, 0, 0);
            }];
            return;
        }
        NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if (![parsed isKindOfClass:[NSArray class]] || [(NSArray *)parsed count] == 0) {
            [self reportError:[self errorWithMessage:@"没有解析到可用节点"] to:^(NSError *e) {
                if (completion) completion(e, 0, 0);
            }];
            return;
        }
        NSArray *incoming = (NSArray *)parsed;
        dispatch_async(dispatch_get_main_queue(), ^{
            KHSettings *settings = [KHSettings shared];
            NSMutableArray *local = [NSMutableArray array];
            if (settings.coreLocalNodesJSON.length) {
                NSData *ed = [settings.coreLocalNodesJSON dataUsingEncoding:NSUTF8StringEncoding];
                id ep = ed ? [NSJSONSerialization JSONObjectWithData:ed options:0 error:NULL] : nil;
                if ([ep isKindOfClass:[NSArray class]]) {
                    [local addObjectsFromArray:(NSArray *)ep];
                }
            }
            NSUInteger before = local.count;
            for (id item in incoming) {
                if ([item isKindOfClass:[NSDictionary class]]) [local addObject:item];
            }
            NSUInteger added = local.count - before;
            NSData *outData = [NSJSONSerialization dataWithJSONObject:local options:0 error:NULL];
            if (outData) {
                settings.coreLocalNodesJSON = [[NSString alloc] initWithData:outData
                                                                   encoding:NSUTF8StringEncoding];
            }
            [settings save];
            [self reloadNodes];
            KHLogWrite(KHLogLevelInfo, @"core", @"本地节点导入: 新增 %lu，共 %lu",
                        (unsigned long)added, (unsigned long)local.count);
            if (settings.coreEnabled) {
                [self reloadWithCompletion:^(NSError * _Nullable reloadError) {
                    if (completion) completion(reloadError, added, local.count);
                }];
            } else if (completion) {
                completion(nil, added, local.count);
            }
        });
    });
#else
    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion([self errorWithMessage:@"此构建未包含内置核心（KH_WITH_CORE）"], 0, 0);
        });
    }
#endif
}

- (void)clearLocalNodes {
#if KH_WITH_CORE
    dispatch_async(dispatch_get_main_queue(), ^{
        KHSettings *settings = [KHSettings shared];
        settings.coreLocalNodesJSON = @"";
        [settings save];
        [self reloadNodes];
        if (settings.coreEnabled) [self reloadWithCompletion:nil];
    });
#endif
}

#pragma mark - Clash API

- (void)clashRequest:(NSString *)method
                path:(NSString *)path
                body:(NSData * _Nullable)body
          completion:(void (^)(NSData * _Nullable data, NSError * _Nullable error))completion {
    NSString *urlString = [NSString stringWithFormat:@"http://%@:%ld%@",
                           KHCoreLoopbackHost, (long)self.clashPort, path];
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        completion(nil, [self errorWithMessage:@"Clash API 地址无效"]);
        return;
    }
    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:url
                                cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                            timeoutInterval:10.0];
    request.HTTPMethod = method;
    if (body) {
        request.HTTPBody = body;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    }
    if (self.secret.length) {
        [request setValue:[@"Bearer " stringByAppendingString:self.secret]
       forHTTPHeaderField:@"Authorization"];
    }
    KHProxyEngineBypassBegin();
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 10.0;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    [[session dataTaskWithRequest:request
                completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        KHProxyEngineBypassEnd();
        [session finishTasksAndInvalidate];
        if (error) {
            completion(nil, error);
            return;
        }
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            NSInteger code = [(NSHTTPURLResponse *)response statusCode];
            if (code < 200 || code >= 300) {
                NSString *bodyText = data.length
                    ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
                if (bodyText.length > 160) bodyText = [bodyText substringToIndex:160];
                NSString *message = [NSString stringWithFormat:@"Clash API HTTP %ld %@",
                                     (long)code, bodyText ?: @""];
                completion(nil, [self errorWithMessage:message]);
                return;
            }
        }
        completion(data, nil);
    }] resume];
}

- (void)selectNode:(NSString *)name
        completion:(void (^ _Nullable)(NSError * _Nullable error))completion {
    if (!name.length) {
        [self reportError:[self errorWithMessage:@"节点名为空"] to:completion];
        return;
    }
    if (!self.running) {
        [self reportError:[self errorWithMessage:@"核心未运行"] to:completion];
        return;
    }
    NSData *body = [NSJSONSerialization dataWithJSONObject:@{@"name": name} options:0 error:NULL];
    NSString *path = [NSString stringWithFormat:@"/proxies/%@", KHURLEncode(KHCoreSelectorName)];
    [self clashRequest:@"PUT" path:path body:body
            completion:^(NSData * _Nullable data, NSError * _Nullable error) {
        if (error) {
            [self reportError:error to:completion];
            return;
        }
        KHSettings *settings = [KHSettings shared];
        dispatch_async(dispatch_get_main_queue(), ^{
            settings.coreSelected = name;
            [settings save];
            KHLogWrite(KHLogLevelInfo, @"core", @"切换节点: %@", name);
            if (completion) completion(nil);
        });
    }];
}

- (void)measureDelayForNode:(NSString *)name
                 completion:(void (^ _Nullable)(NSInteger milliseconds,
                                                 NSString * _Nullable detail))completion {
    void (^finish)(NSInteger, NSString *) = ^(NSInteger ms, NSString *detail) {
        KHLogWrite(KHLogLevelInfo, @"core", @"延迟 %@ → %@", name,
                    ms >= 0 ? [NSString stringWithFormat:@"%ld 毫秒", (long)ms]
                            : (detail ?: @"失败"));
        if (ms < 0) {
            [self dumpCoreLogTail];   // surface the core-side dial error
        }
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(ms, detail); });
        }
    };
    if (!name.length) {
        finish(-1, @"节点名为空");
        return;
    }
    if (!self.running) {
        finish(-1, @"核心未运行");
        return;
    }
    NSString *path = [NSString stringWithFormat:@"/proxies/%@/delay?timeout=5000&url=%@",
                      KHURLEncode(name), KHURLEncode(KHCoreDelayTestURL)];
    [self clashRequest:@"GET" path:path body:nil
            completion:^(NSData * _Nullable data, NSError * _Nullable error) {
        if (error) {
            finish(-1, error.localizedDescription);
            return;
        }
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if ([json isKindOfClass:[NSDictionary class]] &&
            [json[@"delay"] isKindOfClass:[NSNumber class]]) {
            finish([json[@"delay"] integerValue], nil);
        } else {
            finish(-1, @"无延迟数据");
        }
    }];
}

- (void)measureAllDelaysWithCompletion:
    (void (^ _Nullable)(NSDictionary<NSString *, NSNumber *> *results))completion {
    NSMutableArray<KHCoreNode *> *nodes = [NSMutableArray array];
    for (KHCoreNode *node in self.nodes) {
        if (!node.info) [nodes addObject:node];
    }
    if (nodes.count == 0) {
        if (completion) completion(@{});
        return;
    }
    // Run every delay test at once: 25 sequential probes took ~50 s, which
    // looked like "测速没反应". Concurrent probes finish in one timeout window.
    NSMutableDictionary<NSString *, NSNumber *> *results = [NSMutableDictionary dictionary];
    __block NSInteger remaining = (NSInteger)nodes.count;
    for (KHCoreNode *node in nodes) {
        [self measureDelayForNode:node.name completion:^(NSInteger ms, NSString *detail) {
            results[node.name] = @(ms);
            remaining -= 1;
            if (remaining <= 0) {
                NSDictionary *snapshot = [results copy];
                if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(snapshot); });
            }
        }];
    }
}

@end
