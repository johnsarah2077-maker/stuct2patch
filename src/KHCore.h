#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/** Loopback endpoint the embedded core listens on (SOCKS5 + HTTP mixed inbound). */
FOUNDATION_EXPORT NSString * const KHCoreLoopbackHost;
FOUNDATION_EXPORT const NSInteger KHCoreDefaultSocksPort;   // 10808
FOUNDATION_EXPORT const NSInteger KHCoreDefaultClashPort;   // 9090
FOUNDATION_EXPORT NSString * const KHCoreDelayTestURL;
FOUNDATION_EXPORT NSString * const KHCoreSelectorName;      // "proxy"

/** One parsed subscription node. */
@interface KHCoreNode : NSObject
@property (nonatomic, copy, readonly) NSString *name;
@property (nonatomic, copy, readonly) NSString *type;
/** YES for subscription info banners (剩余流量 / 套餐到期 ...): shown in the
 *  list, but not a proxy — never selectable, never an outbound. */
@property (nonatomic, readonly) BOOL info;
@end

/**
 * Embedded sing-box core.
 *
 * When enabled, the core listens on 127.0.0.1:10808 (mixed inbound) and the
 * existing proxy plumbing treats that address as the active proxy — the
 * profile fields are bypassed (see KHRuntimeConfig.coreActive). Subscriptions,
 * latency tests and node switching go through sing-box's Clash API on
 * 127.0.0.1:9090.
 *
 * Built without the core (KH_WITH_CORE unset) every call fails with a clear
 * error and `available` is NO; the rest of the tweak keeps working.
 */
@interface KHCore : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly) BOOL available;
@property (atomic, readonly) BOOL running;
/** YES when the most recent start attempt failed (no nodes, config error,
 *  sing-box refused to start). KHRuntimeConfig uses it to tell "core is
 *  starting" (publish the loopback proxy at once, so the app's very first
 *  request is proxied) from "core can never come up" (do not point traffic
 *  at a dead port). */
@property (atomic, readonly) BOOL startFailed;
@property (nonatomic, readonly) NSInteger socksPort;
@property (nonatomic, readonly) NSInteger clashPort;
@property (nonatomic, copy, readonly) NSArray<KHCoreNode *> *nodes;
/** Only the hand-imported (本地节点) entries. */
@property (nonatomic, copy, readonly) NSArray<KHCoreNode *> *localNodes;
@property (nonatomic, copy, readonly, nullable) NSString *selectedNode;

/** Starts the core if coreEnabled && nodes exist and it is not running yet. */
- (void)startIfNeeded;

/** Start (or restart) the core with the current node list. */
- (void)startWithCompletion:(void (^ _Nullable)(NSError * _Nullable error))completion;

/** Stop the core. */
- (void)stop;

/** Rebuild config from the current nodes and restart if it was running. */
- (void)reloadWithCompletion:(void (^ _Nullable)(NSError * _Nullable error))completion;

/** Download the subscription URL (bypassing our own proxy hooks), parse it
 *  and persist the node list. Restarts the core when it is running. */
- (void)importSubscriptionFromURL:(NSString *)url
                       completion:(void (^ _Nullable)(NSError * _Nullable error,
                                                       NSUInteger count))completion;

/** Import subscription text that was pasted / read from a file. */
- (void)importSubscriptionText:(NSString *)text
                    completion:(void (^ _Nullable)(NSError * _Nullable error,
                                                    NSUInteger count))completion;

/** Import one or more share links (vless://…, ss://…, one per line) as
 *  "本地节点". They are stored separately from the subscription list, so
 *  refreshing the subscription leaves them alone. */
- (void)importLocalNodesText:(NSString *)text
                  completion:(void (^ _Nullable)(NSError * _Nullable error,
                                                 NSUInteger added,
                                                 NSUInteger total))completion;

/** Remove every local node. */
- (void)clearLocalNodes;

/** Switch the selector to the given node (Clash API PUT). Persisted. */
- (void)selectNode:(NSString *)name
        completion:(void (^ _Nullable)(NSError * _Nullable error))completion;

/** Latency test through the Clash API for one node. milliseconds < 0 on failure. */
- (void)measureDelayForNode:(NSString *)name
                 completion:(void (^ _Nullable)(NSInteger milliseconds,
                                                 NSString * _Nullable detail))completion;

/** Latency test for every node, sequentially. name -> milliseconds (or -1). */
- (void)measureAllDelaysWithCompletion:
    (void (^ _Nullable)(NSDictionary<NSString *, NSNumber *> *results))completion;

@end

NS_ASSUME_NONNULL_END
