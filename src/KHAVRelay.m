#import "KHAVRelay.h"
#import "KHRuntimeConfig.h"
#import "KHLog.h"
#import "KHMediaServer.h"
#import "KHCrashGuard.h"

#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>

#pragma mark - Scope

/**
 * Only touch media that is actually video.
 *
 * Rewriting every http(s) AVURLAsset in the process was the crash-on-enable
 * bug: any code that inspects the asset URL afterwards (an assert, a
 * force-unwrap, a cache key) saw a URL it did not expect. Narrowing the blast
 * radius to known media CDNs and media file extensions removes that class of
 * crash, and the local server handles the rest of the chain.
 */
static BOOL KHAVHostIsMediaCDN(NSString *host) {
    NSString *h = host.lowercaseString;
    if (!h.length) return NO;
    if ([h isEqualToString:@"video.twimg.com"]) return YES;
    if ([h hasSuffix:@".twimg.com"])            return YES;
    if ([h hasSuffix:@"googlevideo.com"])       return YES;
    if ([h hasSuffix:@"ytimg.com"])             return YES;
    if ([h hasSuffix:@"fbcdn.net"])             return YES;
    if ([h hasSuffix:@"cdninstagram.com"])      return YES;
    if ([h hasSuffix:@"tiktokcdn.com"])         return YES;
    if ([h hasSuffix:@"tiktokcdn-us.com"])      return YES;
    if ([h hasSuffix:@"byteoversea.com"])       return YES;
    if ([h hasSuffix:@"ibytedtos.com"])         return YES;
    if ([h hasSuffix:@"akamaihd.net"])          return YES;
    if ([h hasSuffix:@"ttvnw.net"])             return YES;
    return NO;
}

static BOOL KHAVPathLooksLikeMedia(NSString *path) {
    NSString *p = path.lowercaseString;
    if (!p.length) return NO;
    static NSArray<NSString *> *exts = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exts = @[@".m3u8", @".mpd", @".mp4", @".m4s", @".m4v", @".ts", @".mov", @".webm"];
    });
    for (NSString *ext in exts) {
        if ([p hasSuffix:ext]) return YES;
    }
    return NO;
}

static BOOL KHAVShouldRelay(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString;
    if (!([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"])) return NO;
    if (KHMediaServerIsLocalURL(url)) return NO;      // never wrap twice
    if (KHAVHostIsMediaCDN(url.host)) return YES;
    return KHAVPathLooksLikeMedia(url.path);
}

/** Relaying is a process-wide decision, re-read for every asset: the hooks
 *  cannot be uninstalled, so a stale decision would keep rewriting URLs after
 *  the user turned the feature off. */
static NSURL *KHAVMaybeWrap(NSURL *url, NSString *where) {
    KHRuntimeConfig *cfg = [KHRuntimeConfig current];
    if (!cfg.enabled || !cfg.videoRelayEnabled || cfg.proxyDictionary == nil) return nil;
    if (!KHAVShouldRelay(url)) return nil;

    NSURL *wrapped = KHMediaServerWrapURL(url);
    if (!wrapped) {
        KHLogThrottled(@"video-noserver", 5.0, KHLogLevelWarning, @"video",
                        @"本地媒体服务不可用，%@ 仍走直连", url.host ?: @"?");
        return nil;
    }
    KHLogRecordVideoRelayRewrite();
    // This runs inside AVURLAsset's own initialiser. Keep the logging cheap:
    // one line per host per five seconds is plenty to prove the rewrite fired,
    // and it keeps Foundation work off a path AVFoundation owns.
    KHLogThrottled([NSString stringWithFormat:@"video-wrap-%@", url.host ?: @""],
                    5.0, KHLogLevelInfo, @"video",
                    @"改写 %@%@ → %@（%@）", url.host ?: @"?", url.path ?: @"",
                    KHMediaServerDescription(), where);
    return wrapped;
}

#pragma mark - AVURLAsset

/** Diagnostic: log every AVURLAsset / AVPlayerItem URL we see (one line per
 *  host per 5 s). Tells "hook never ran" apart from "URL filter missed it". */
static void KHAVLogAssetURL(NSURL *URL, NSString *where) {
    NSString *desc = URL.absoluteString ?: @"(nil)";
    if (desc.length > 160) desc = [desc substringToIndex:160];
    KHLogThrottled([NSString stringWithFormat:@"asset-%@-%@", where, URL.host ?: @"?"],
                    5.0, KHLogLevelInfo, @"video",
                    @"%@ → %@", where, desc);
}

@implementation AVURLAsset (KHAVRelayHooks)

/** Recursively rewrite googlevideo URLs inside AVURLAsset's private
 *  figAssetCreationOptions dictionary (AVFoundation on iOS 27 builds player
 *  assets through initWithFigCreationOptions:... instead of the public
 *  initWithURL:options:, which never fires). Returns a modified copy when at
 *  least one URL was wrapped, nil otherwise. */
static id KHAVRewriteFigValue(id value, int depth, BOOL *changed) {
    if (depth > 4 || !value) return nil;
    if ([value isKindOfClass:[NSURL class]]) {
        NSURL *wrapped = KHAVMaybeWrap((NSURL *)value, @"figAsset");
        if (wrapped) { *changed = YES; return wrapped; }
        return nil;
    }
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)value;
        NSMutableDictionary *copy = nil;
        for (id key in dict) {
            id v = dict[key];
            BOOL childChanged = NO;
            id nv = KHAVRewriteFigValue(v, depth + 1, &childChanged);
            if (childChanged && nv) {
                if (!copy) copy = [dict mutableCopy];
                copy[key] = nv;
            }
        }
        return copy;
    }
    if ([value isKindOfClass:[NSArray class]]) {
        NSArray *array = (NSArray *)value;
        NSMutableArray *copy = nil;
        for (NSUInteger i = 0; i < array.count; i++) {
            BOOL childChanged = NO;
            id nv = KHAVRewriteFigValue(array[i], depth + 1, &childChanged);
            if (childChanged && nv) {
                if (!copy) copy = [array mutableCopy];
                copy[i] = nv;
            }
        }
        return copy;
    }
    return nil;
}

- (instancetype)khav_initWithURL:(NSURL *)URL
                          options:(NSDictionary<NSString *, id> *)options {
    KHLogRecordVideoRelayHook();
    @try { KHAVLogAssetURL(URL, @"AVURLAsset"); } @catch (NSException *e) {}
    NSURL *wrapped = nil;
    @try {
        wrapped = KHAVMaybeWrap(URL, @"AVURLAsset");
    } @catch (NSException *exception) {
        KHLogWrite(KHLogLevelWarning, @"video", @"改写异常（AVURLAsset init）: %@", exception);
    }
    // Fall back to the original URL on any failure: a video that bypasses the
    // proxy is a bug, a video asset that fails to initialise is a crash.
    return [self khav_initWithURL:(wrapped ?: URL) options:options];
}

- (instancetype)khav_initWithURL:(NSURL *)URL
                           offset:(long long)offset
                           length:(long long)length
                          options:(NSDictionary<NSString *, id> *)options {
    KHLogRecordVideoRelayHook();
    NSURL *wrapped = nil;
    @try { wrapped = KHAVMaybeWrap(URL, @"AVURLAsset+offset"); } @catch (NSException *e) {}
    return [self khav_initWithURL:(wrapped ?: URL) offset:offset length:length options:options];
}

/** iOS 27: AVPlayer creates its AVURLAsset through this private initializer,
 *  so the public initWithURL:options: hook never fires. The URL lives inside
 *  figAssetCreationOptions — rewrite it there. */
- (instancetype)khav_initWithFigCreationOptions:(id)creationOptions
                                         options:(id)options
                         figAssetCreationOptions:(id)figOptions
                        figAssetCreationFlags:(id)flags {
    KHLogRecordVideoRelayHook();
    BOOL changed = NO;
    id newFigOptions = figOptions;
    @try {
        NSString *desc = [figOptions description] ?: @"";
        if (desc.length > 400) desc = [desc substringToIndex:400];
        KHLogThrottled(@"figopts", 5.0, KHLogLevelInfo, @"video",
                        @"initWithFigCreationOptions: %@", desc);
        newFigOptions = KHAVRewriteFigValue(figOptions, 0, &changed);
    } @catch (NSException *exception) {
        KHLogWrite(KHLogLevelWarning, @"video", @"fig 改写异常: %@", exception);
    }
    return [self khav_initWithFigCreationOptions:creationOptions
                                          options:options
                          figAssetCreationOptions:(changed && newFigOptions ? newFigOptions : figOptions)
                         figAssetCreationFlags:flags];
}

+ (instancetype)khav_URLAssetWithURL:(NSURL *)URL
                              options:(NSDictionary<NSString *, id> *)options {
    KHLogRecordVideoRelayHook();
    @try { KHAVLogAssetURL(URL, @"+AVURLAsset"); } @catch (NSException *e) {}
    NSURL *wrapped = nil;
    @try {
        wrapped = KHAVMaybeWrap(URL, @"+URLAssetWithURL:");
    } @catch (NSException *exception) {
        KHLogWrite(KHLogLevelWarning, @"video", @"改写异常（+URLAssetWithURL:）: %@", exception);
    }
    return [self khav_URLAssetWithURL:(wrapped ?: URL) options:options];
}

@end

#pragma mark - AVPlayerItem observation (diagnostics only)

/** Log an AVAsset (class + URL if it has one). Used by the player diagnostics. */
static void KHAVLogAssetObject(id asset, NSString *where) {
    if (!asset) return;
    NSString *className = NSStringFromClass([asset class]) ?: @"?";
    NSString *urlDesc = @"-";
    @try {
        if ([asset respondsToSelector:@selector(URL)]) {
            id u = ((id (*)(id, SEL))objc_msgSend)(asset, @selector(URL));
            if ([u isKindOfClass:[NSURL class]]) {
                urlDesc = [(NSURL *)u absoluteString] ?: @"?";
            }
        }
    } @catch (NSException *e) {}
    if (urlDesc.length > 160) urlDesc = [urlDesc substringToIndex:160];
    KHLogThrottled([NSString stringWithFormat:@"assetobj-%@-%@", where, className],
                   5.0, KHLogLevelInfo, @"video",
                   @"%@ class=%@ URL=%@", where, className, urlDesc);
}

static void KHAVLogPlayerItem(id item, NSString *where) {
    if (!item) return;
    @try {
        id asset = ((id (*)(id, SEL))objc_msgSend)(item, @selector(asset));
        KHAVLogAssetObject(asset, where);
    } @catch (NSException *e) {}
}

/* Observation only: logs the URL passed to AVPlayerItem. Needed to tell
 * whether YouTube builds items straight from a URL (which should have gone
 * through the AVURLAsset hooks) or from an asset that never hits them. */
@implementation AVPlayerItem (KHAVRelayObserve)

- (instancetype)khav_itemInitWithURL:(NSURL *)URL {
    @try { KHAVLogAssetURL(URL, @"AVPlayerItem"); } @catch (NSException *e) {}
    return [self khav_itemInitWithURL:URL];
}

+ (AVPlayerItem *)khav_playerItemWithURL:(NSURL *)URL {
    @try { KHAVLogAssetURL(URL, @"+AVPlayerItem"); } @catch (NSException *e) {}
    return [self khav_playerItemWithURL:URL];
}

- (instancetype)khav_itemInitWithAsset:(id)asset {
    @try { KHAVLogAssetObject(asset, @"AVPlayerItem(asset)"); } @catch (NSException *e) {}
    return [self khav_itemInitWithAsset:asset];
}

- (instancetype)khav_itemInitWithAsset:(id)asset
             automaticallyLoadedAssetKeys:(id)keys {
    @try { KHAVLogAssetObject(asset, @"AVPlayerItem(asset,keys)"); } @catch (NSException *e) {}
    return [self khav_itemInitWithAsset:asset automaticallyLoadedAssetKeys:keys];
}

@end

#pragma mark - AVPlayer observation (diagnostics only)

/* Observation only: AVURLAsset / AVPlayerItem hooks never fired on YouTube
 * 21.51 (iOS 27). Log what AVPlayer itself is handed — item / asset / URL —
 * to find where the media URL enters the player. */
@implementation AVPlayer (KHAVRelayObserve)

- (instancetype)khav_playerInitWithPlayerItem:(id)item {
    @try { KHAVLogPlayerItem(item, @"AVPlayer(item)"); } @catch (NSException *e) {}
    return [self khav_playerInitWithPlayerItem:item];
}

- (void)khav_replaceCurrentItemWithPlayerItem:(id)item {
    @try { KHAVLogPlayerItem(item, @"AVPlayer.replaceItem"); } @catch (NSException *e) {}
    [self khav_replaceCurrentItemWithPlayerItem:item];
}

- (instancetype)khav_playerInitWithURL:(NSURL *)URL {
    @try { KHAVLogAssetURL(URL, @"AVPlayer(URL)"); } @catch (NSException *e) {}
    return [self khav_playerInitWithURL:URL];
}

+ (instancetype)khav_playerWithPlayerItem:(id)item {
    @try { KHAVLogPlayerItem(item, @"+AVPlayer(item)"); } @catch (NSException *e) {}
    return [self khav_playerWithPlayerItem:item];
}

+ (instancetype)khav_playerWithURL:(NSURL *)URL {
    @try { KHAVLogAssetURL(URL, @"+AVPlayer(URL)"); } @catch (NSException *e) {}
    return [self khav_playerWithURL:URL];
}

/* iOS 27 lists two private AVPlayer initialisers (initWithDispatchQueue:,
 * initWithFigPlayer:) that the public hooks never see. Log them. */
- (instancetype)khav_playerInitWithDispatchQueue:(id)queue {
    KHLogThrottled(@"avplayer-dq", 3.0, KHLogLevelInfo, @"video",
                   @"-[AVPlayer initWithDispatchQueue:] (private) queue=%@",
                   NSStringFromClass([queue class]) ?: @"?");
    return [self khav_playerInitWithDispatchQueue:queue];
}

- (instancetype)khav_playerInitWithFigPlayer:(id)figPlayer {
    KHLogThrottled(@"avplayer-fig", 3.0, KHLogLevelInfo, @"video",
                   @"-[AVPlayer initWithFigPlayer:] (private)");
    return [self khav_playerInitWithFigPlayer:figPlayer];
}

@end

#pragma mark - AVPlayerLayer / AVSampleBufferDisplayLayer observation

static void KHAVLogPlayerClass(id obj, NSString *where) {
    if (!obj) return;
    KHLogThrottled([NSString stringWithFormat:@"avpl-%@", where], 5.0,
                   KHLogLevelInfo, @"video", @"%@ class=%@",
                   where, NSStringFromClass([obj class]) ?: @"?");
}

/* AVPlayerLayer is how most players put an AVPlayer on screen; if this fires
 * while AVPlayer-init hooks do not, the player object came from somewhere we
 * have not hooked (class factory, private API, another image). */
@implementation AVPlayerLayer (KHAVRelayObserve)

+ (instancetype)khav_playerLayerWithPlayer:(id)player {
    @try { KHAVLogPlayerClass(player, @"+AVPlayerLayer(player)"); } @catch (NSException *e) {}
    return [self khav_playerLayerWithPlayer:player];
}

- (void)khav_setPlayer:(id)player {
    @try { KHAVLogPlayerClass(player, @"AVPlayerLayer.setPlayer"); } @catch (NSException *e) {}
    [self khav_setPlayer:player];
}

@end

@implementation AVSampleBufferDisplayLayer (KHAVRelayObserve)

- (instancetype)khav_sbInit {
    KHLogThrottled(@"sbdl-init", 3.0, KHLogLevelInfo, @"video",
                   @"AVSampleBufferDisplayLayer init");
    return [self khav_sbInit];
}

- (void)khav_enqueueSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    static int32_t sFrames = 0;
    int32_t n = __sync_add_and_fetch(&sFrames, 1);
    KHLogThrottled(@"sbdl-enqueue", 3.0, KHLogLevelInfo, @"video",
                   @"AVSampleBufferDisplayLayer enqueueSampleBuffer 第 %d 帧 (%p)", n, (void *)sampleBuffer);
    [self khav_enqueueSampleBuffer:sampleBuffer];
}

@end

#pragma mark - AVAssetDownloadURLSession observation

/* YouTube 21.51 draws video through AVSampleBufferDisplayLayer and never
 * touches AVPlayer's public initialisers in this process. Its HLS fetching may
 * go through AVAssetDownloadURLSession — an NSURLSession subclass whose tasks
 * are executed by mediaserverd, which is exactly the "network happens outside
 * this process, but the system proxy still works" behaviour we measured.
 * Log what this session is handed (the URLAsset URL) without changing it. */
static void KHAVLogDownloadURLAsset(id asset, NSString *where) {
    NSString *urlDesc = @"-";
    @try {
        if ([asset respondsToSelector:NSSelectorFromString(@"URL")]) {
            id u = ((id (*)(id, SEL))objc_msgSend)(asset, NSSelectorFromString(@"URL"));
            if ([u isKindOfClass:[NSURL class]]) urlDesc = [(NSURL *)u absoluteString] ?: @"-";
        }
    } @catch (NSException *e) {}
    if (urlDesc.length > 220) urlDesc = [urlDesc substringToIndex:220];
    KHLogWrite(KHLogLevelInfo, @"video", @"%@ URLAsset=%@ URL=%@",
               where, NSStringFromClass([asset class]) ?: @"?", urlDesc);
}

@implementation AVAssetDownloadURLSession (KHAVRelayObserve)

+ (AVAssetDownloadURLSession *)khav_dlSessionWithConfiguration:(NSURLSessionConfiguration *)configuration
                                          assetDownloadDelegate:(id)delegate
                                                     delegateQueue:(NSOperationQueue *)delegateQueue {
    KHLogThrottled(@"dlsession", 3.0, KHLogLevelInfo, @"video",
                   @"AVAssetDownloadURLSession +sessionWithConfiguration:assetDownloadDelegate:delegateQueue: config=%@ proxy=%@",
                   NSStringFromClass([configuration class]) ?: @"?",
                   configuration.connectionProxyDictionary ? @"有" : @"无");
    return [self khav_dlSessionWithConfiguration:configuration
                            assetDownloadDelegate:delegate
                                       delegateQueue:delegateQueue];
}

- (id)khav_assetDownloadTaskWithURLAsset:(id)URLAsset
                              assetTitle:(id)title
                        assetArtworkData:(id)artworkData
                                 options:(id)options {
    @try { KHAVLogDownloadURLAsset(URLAsset, @"AVAssetDownloadTask"); } @catch (NSException *e) {}
    return [self khav_assetDownloadTaskWithURLAsset:URLAsset
                                        assetTitle:title
                                  assetArtworkData:artworkData
                                           options:options];
}

- (id)khav_assetDownloadTaskWithURLAsset:(id)URLAsset
                         destinationURL:(id)destinationURL
                                options:(id)options {
    @try { KHAVLogDownloadURLAsset(URLAsset, @"AVAssetDownloadTask(dest)"); } @catch (NSException *e) {}
    return [self khav_assetDownloadTaskWithURLAsset:URLAsset
                                    destinationURL:destinationURL
                                           options:options];
}

- (id)khav_aggregateAssetDownloadTaskWithURLAsset:(id)URLAsset
                                  mediaSelections:(id)mediaSelections
                                       assetTitle:(id)title
                                 assetArtworkData:(id)artworkData
                                          options:(id)options {
    @try { KHAVLogDownloadURLAsset(URLAsset, @"AVAggregateAssetDownloadTask"); } @catch (NSException *e) {}
    return [self khav_aggregateAssetDownloadTaskWithURLAsset:URLAsset
                                             mediaSelections:mediaSelections
                                                  assetTitle:title
                                            assetArtworkData:artworkData
                                                     options:options];
}

/* iOS 27 lists a fourth entry point (assetDownloadTaskWithConfiguration:) that
 * takes an AVAssetDownloadConfiguration created from an AVURLAsset. Log the
 * configuration and whatever asset it holds (KVC: not a public property). */
- (id)khav_assetDownloadTaskWithConfiguration:(id)configuration {
    @try {
        id asset = nil;
        if ([configuration respondsToSelector:NSSelectorFromString(@"asset")]) {
            asset = ((id (*)(id, SEL))objc_msgSend)(configuration, NSSelectorFromString(@"asset"));
        }
        if (!asset) {
            @try { asset = [configuration valueForKey:@"asset"]; } @catch (NSException *e) {}
        }
        if (asset) {
            KHAVLogDownloadURLAsset(asset, @"assetDownloadTaskWithConfiguration");
        } else {
            KHLogWrite(KHLogLevelInfo, @"video", @"assetDownloadTaskWithConfiguration class=%@ (asset 取不到)",
                       NSStringFromClass([configuration class]) ?: @"?");
        }
    } @catch (NSException *e) {}
    return [self khav_assetDownloadTaskWithConfiguration:configuration];
}

@end

@implementation AVAssetDownloadConfiguration (KHAVRelayObserve)

+ (instancetype)khav_dlConfigWithAsset:(id)asset title:(id)title {
    @try { KHAVLogDownloadURLAsset(asset, @"AVAssetDownloadConfiguration(asset)"); } @catch (NSException *e) {}
    return [self khav_dlConfigWithAsset:asset title:title];
}

@end

/* iOS 17+ renders sample buffers through AVSampleBufferDisplayLayer's
 * sampleBufferRenderer (AVSampleBufferVideoRenderer); the layer's own
 * -enqueueSampleBuffer: is no longer the entry point. AVSampleBufferVideoRenderer
 * only exists on iOS 17+, so it is hooked by runtime lookup instead of a
 * category (a category would be a hard class reference and break dlopen on
 * older systems). */
static IMP kh_orig_sbvr_enqueue = NULL;

static void kh_sbvr_enqueue(id self, SEL _cmd, CMSampleBufferRef sampleBuffer) {
    static int32_t sFrames = 0;
    int32_t n = __sync_add_and_fetch(&sFrames, 1);
    KHLogThrottled(@"sbvr-enqueue", 3.0, KHLogLevelInfo, @"video",
                   @"AVSampleBufferVideoRenderer enqueueSampleBuffer 第 %d 帧 (%p)", n, (void *)sampleBuffer);
    if (kh_orig_sbvr_enqueue) {
        ((void (*)(id, SEL, CMSampleBufferRef))kh_orig_sbvr_enqueue)(self, _cmd, sampleBuffer);
    }
}

/* iOS 17 has a second enqueue entry, enqueueSampleBuffer:bufferEnqueueingInfo:.
 * Count it too, otherwise the frame counter can miss most of the frames and
 * make the playback look slower than it is. */
static IMP kh_orig_sbvr_enqueue_info = NULL;

static void kh_sbvr_enqueue_info(id self, SEL _cmd, CMSampleBufferRef sampleBuffer, void *info) {
    // The second argument is NOT an ObjC object (it is an enqueueing-info
    // struct pointer). Declared as `id` it was ARC-retained on entry and
    // crashed in objc_retain. Keep it as a plain pointer.
    static int32_t sFramesInfo = 0;
    int32_t n = __sync_add_and_fetch(&sFramesInfo, 1);
    KHLogThrottled(@"sbvr-enqueue-info", 3.0, KHLogLevelInfo, @"video",
                   @"AVSampleBufferVideoRenderer enqueue(info) 第 %d 帧 (%p)", n, (void *)sampleBuffer);
    if (kh_orig_sbvr_enqueue_info) {
        ((void (*)(id, SEL, CMSampleBufferRef, void *))kh_orig_sbvr_enqueue_info)(self, _cmd, sampleBuffer, info);
    }
}

#pragma mark - Why AVPlayerItem / AVPlayer are no longer hooked

/*
 * Earlier revisions swizzled AVPlayerItem -initWithURL: / +playerItemWithURL: /
 * -initWithAsset:automaticallyLoadedAssetKeys: and AVPlayer's two URL
 * initialisers. They were observation only, but they sat on the player's
 * hottest initialisation path, and the item variant dereferenced item.asset
 * immediately after init — reaching into the host app's own AVAsset subclass on
 * every single item creation. That is a genuine crash surface (Swift
 * precondition, unexpected subclass, reentrancy during init) for zero
 * functional benefit: the player is always handed an asset or a URL that has
 * already gone through the AVURLAsset hooks above, which is where the rewrite
 * happens.
 *
 * The "video relay crashes the app" reports started with this hook set, so it
 * is gone. Fewer places where we run code inside AVFoundation's own init paths
 * is strictly better. */

/** Selectors of `cls` (instance methods) that start with any of the prefixes,
 *  joined for a one-line startup log: tells which entry points this iOS
 *  version actually exposes, so a missing hook is visible instead of guessed. */
static BOOL KHAVClassDeclaresSelector(Class cls, SEL sel, BOOL isClassMethod) {
    Class target = isClassMethod ? object_getClass(cls) : cls;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(target, &count);
    BOOL found = NO;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == sel) { found = YES; break; }
    }
    free(methods);
    return found;
}

static NSString *KHAVMethodListDescription(Class cls, NSArray<NSString *> *prefixes) {
    if (!cls) return @"-";
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (unsigned int i = 0; i < count; i++) {
        NSString *name = NSStringFromSelector(method_getName(methods[i]));
        for (NSString *prefix in prefixes) {
            if ([name hasPrefix:prefix]) { [names addObject:name]; break; }
        }
    }
    free(methods);
    return names.count ? [names componentsJoinedByString:@", "] : @"-";
}

#pragma mark - Install

static void KHAVSwizzle(Class cls, SEL original, SEL replacement, BOOL isClassMethod) {
    Class target = isClassMethod ? object_getClass(cls) : cls;
    Method mOriginal = class_getInstanceMethod(target, original);
    Method mReplacement = class_getInstanceMethod(target, replacement);
    if (!mOriginal || !mReplacement) {
        KHLogWarn(@"video swizzle skipped: %@ %@", NSStringFromClass(cls),
                   NSStringFromSelector(original));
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

static void KHAVInstallWithRetry(int attempt) {
    @autoreleasepool {
        Class urlAsset = objc_getClass("AVURLAsset");
        if (!urlAsset) {
            // The constructor can run before AVFoundation is loaded by the
            // host app. Force the framework in, then retry on the main queue.
            dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation",
                   RTLD_LAZY | RTLD_GLOBAL);
            urlAsset = objc_getClass("AVURLAsset");
        }
        if (!urlAsset) {
            if (attempt < 8) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(0.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    KHAVInstallWithRetry(attempt + 1);
                });
            } else {
                KHLogWrite(KHLogLevelWarning, @"video",
                            @"AVFoundation 未就绪，视频转发未安装（该 App 可能未链接 AVFoundation）");
            }
            return;
        }
        @try {
            // Only the two AVURLAsset entry points. Everything else about the
            // player is left exactly as iOS shipped it (see the note above on
            // why the AVPlayerItem / AVPlayer hooks were removed).
            KHAVSwizzle(urlAsset, @selector(initWithURL:options:),
                         @selector(khav_initWithURL:options:), NO);
            KHAVSwizzle(urlAsset, @selector(URLAssetWithURL:options:),
                         @selector(khav_URLAssetWithURL:options:), YES);
            KHAVSwizzle(urlAsset,
                         NSSelectorFromString(@"initWithURL:offset:length:options:"),
                         @selector(khav_initWithURL:offset:length:options:), NO);
            KHAVSwizzle(urlAsset,
                         NSSelectorFromString(@"initWithFigCreationOptions:options:figAssetCreationOptions:figAssetCreationFlags:"),
                         @selector(khav_initWithFigCreationOptions:options:figAssetCreationOptions:figAssetCreationFlags:), NO);

            // Diagnostic: which AVURLAsset entry points exist on this iOS?
            unsigned int methodCount = 0;
            Method *methods = class_copyMethodList(urlAsset, &methodCount);
            NSMutableArray<NSString *> *inits = [NSMutableArray array];
            for (unsigned int i = 0; i < methodCount; i++) {
                NSString *name = NSStringFromSelector(method_getName(methods[i]));
                if ([name hasPrefix:@"initWith"]) [inits addObject:name];
            }
            free(methods);
            KHLogWrite(KHLogLevelInfo, @"video", @"AVURLAsset init 方法: %@",
                        [inits componentsJoinedByString:@", "] ?: @"-");

            Class playerItem = objc_getClass("AVPlayerItem");
            if (playerItem) {
                KHAVSwizzle(playerItem, @selector(initWithURL:),
                             @selector(khav_itemInitWithURL:), NO);
                KHAVSwizzle(playerItem, @selector(playerItemWithURL:),
                             @selector(khav_playerItemWithURL:), YES);
                KHAVSwizzle(playerItem, @selector(initWithAsset:),
                             @selector(khav_itemInitWithAsset:), NO);
                KHAVSwizzle(playerItem,
                             @selector(initWithAsset:automaticallyLoadedAssetKeys:),
                             @selector(khav_itemInitWithAsset:automaticallyLoadedAssetKeys:), NO);
            }

            Class player = objc_getClass("AVPlayer");
            if (player) {
                KHAVSwizzle(player, @selector(initWithPlayerItem:),
                             @selector(khav_playerInitWithPlayerItem:), NO);
                KHAVSwizzle(player, @selector(replaceCurrentItemWithPlayerItem:),
                             @selector(khav_replaceCurrentItemWithPlayerItem:), NO);
                KHAVSwizzle(player, @selector(initWithURL:),
                             @selector(khav_playerInitWithURL:), NO);
                // Class factories: +playerWithPlayerItem: / +playerWithURL: were
                // the only AVPlayer entry points not covered on iOS 27.
                KHAVSwizzle(player, @selector(playerWithPlayerItem:),
                             @selector(khav_playerWithPlayerItem:), YES);
                KHAVSwizzle(player, @selector(playerWithURL:),
                             @selector(khav_playerWithURL:), YES);
                KHLogWrite(KHLogLevelInfo, @"video", @"AVPlayer 入口: %@",
                            KHAVMethodListDescription(player, @[@"initWith", @"playerWith", @"replace"]));
            }

            Class playerLayer = objc_getClass("AVPlayerLayer");
            if (playerLayer) {
                KHAVSwizzle(playerLayer, @selector(playerLayerWithPlayer:),
                             @selector(khav_playerLayerWithPlayer:), YES);
                KHAVSwizzle(playerLayer, @selector(setPlayer:),
                             @selector(khav_setPlayer:), NO);
                KHLogWrite(KHLogLevelInfo, @"video", @"AVPlayerLayer 入口: %@",
                            KHAVMethodListDescription(playerLayer, @[@"initWith", @"playerLayerWith", @"setPlayer"]));
            }

            // -init is inherited from CALayer; only hook it if the class
            // implements its own, otherwise every CALayer init in the app
            // would log.
            Class sbdl = objc_getClass("AVSampleBufferDisplayLayer");
            if (sbdl && KHAVClassDeclaresSelector(sbdl, @selector(init), NO)) {
                KHAVSwizzle(sbdl, @selector(init), @selector(khav_sbInit), NO);
            }
            if (sbdl) {
                KHAVSwizzle(sbdl, NSSelectorFromString(@"enqueueSampleBuffer:"),
                             @selector(khav_enqueueSampleBuffer:), NO);
            }

            // Private AVPlayer initialisers that only show up in the method
            // list dump (initWithDispatchQueue:, initWithFigPlayer:).
            if (player) {
                if (KHAVClassDeclaresSelector(player, NSSelectorFromString(@"initWithDispatchQueue:"), NO)) {
                    KHAVSwizzle(player, NSSelectorFromString(@"initWithDispatchQueue:"),
                                 @selector(khav_playerInitWithDispatchQueue:), NO);
                }
                if (KHAVClassDeclaresSelector(player, NSSelectorFromString(@"initWithFigPlayer:"), NO)) {
                    KHAVSwizzle(player, NSSelectorFromString(@"initWithFigPlayer:"),
                                 @selector(khav_playerInitWithFigPlayer:), NO);
                }
            }

            // AVAssetDownloadURLSession: HLS fetching possibly handled by
            // mediaserverd. Log the URLAsset URL and the session setup.
            Class dlSession = objc_getClass("AVAssetDownloadURLSession");
            if (dlSession) {
                KHLogWrite(KHLogLevelInfo, @"video", @"AVAssetDownloadURLSession 入口: %@",
                            KHAVMethodListDescription(dlSession,
                                                      @[@"assetDownloadTask", @"aggregateAssetDownloadTask",
                                                        @"sessionWith", @"downloadTask"]));
                KHAVSwizzle(dlSession,
                             NSSelectorFromString(@"sessionWithConfiguration:assetDownloadDelegate:delegateQueue:"),
                             @selector(khav_dlSessionWithConfiguration:assetDownloadDelegate:delegateQueue:), YES);
                KHAVSwizzle(dlSession,
                             NSSelectorFromString(@"assetDownloadTaskWithURLAsset:assetTitle:assetArtworkData:options:"),
                             @selector(khav_assetDownloadTaskWithURLAsset:assetTitle:assetArtworkData:options:), NO);
                KHAVSwizzle(dlSession,
                             NSSelectorFromString(@"assetDownloadTaskWithURLAsset:destinationURL:options:"),
                             @selector(khav_assetDownloadTaskWithURLAsset:destinationURL:options:), NO);
                KHAVSwizzle(dlSession,
                             NSSelectorFromString(@"aggregateAssetDownloadTaskWithURLAsset:mediaSelections:assetTitle:assetArtworkData:options:"),
                             @selector(khav_aggregateAssetDownloadTaskWithURLAsset:mediaSelections:assetTitle:assetArtworkData:options:), NO);
                KHAVSwizzle(dlSession,
                             NSSelectorFromString(@"assetDownloadTaskWithConfiguration:"),
                             @selector(khav_assetDownloadTaskWithConfiguration:), NO);
            }

            Class dlConfig = objc_getClass("AVAssetDownloadConfiguration");
            if (dlConfig) {
                KHAVSwizzle(dlConfig, NSSelectorFromString(@"downloadConfigurationWithAsset:title:"),
                             @selector(khav_dlConfigWithAsset:title:), YES);
            }

            Class sbvr = objc_getClass("AVSampleBufferVideoRenderer");
            if (sbvr) {
                KHLogWrite(KHLogLevelInfo, @"video", @"AVSampleBufferVideoRenderer 入口: %@",
                            KHAVMethodListDescription(sbvr, @[@"enqueue", @"flush", @"init"]));
                Method enqueue = class_getInstanceMethod(sbvr, NSSelectorFromString(@"enqueueSampleBuffer:"));
                if (enqueue) {
                    kh_orig_sbvr_enqueue = method_getImplementation(enqueue);
                    method_setImplementation(enqueue, (IMP)kh_sbvr_enqueue);
                }
                Method enqueueInfo = class_getInstanceMethod(sbvr,
                    NSSelectorFromString(@"enqueueSampleBuffer:bufferEnqueueingInfo:"));
                if (enqueueInfo) {
                    kh_orig_sbvr_enqueue_info = method_getImplementation(enqueueInfo);
                    method_setImplementation(enqueueInfo, (IMP)kh_sbvr_enqueue_info);
                }
            }
            Class sbdlCls = objc_getClass("AVSampleBufferDisplayLayer");
            if (sbdlCls) {
                KHLogWrite(KHLogLevelInfo, @"video", @"AVSampleBufferDisplayLayer 入口: %@",
                            KHAVMethodListDescription(sbdlCls, @[@"enqueue", @"sampleBufferRenderer", @"flush"]));
            }

            KHLogWrite(KHLogLevelInfo, @"video", @"AVPlayerItem 入口: %@",
                        KHAVMethodListDescription(objc_getClass("AVPlayerItem"),
                                                  @[@"initWith", @"playerItemWith"]));

            // If the app dies while a segment is in flight, the crash report
            // names the URL instead of saying "video crashed".
            KHCrashGuardSetActivityProvider(KHMediaServerActivity);

            BOOL listening = KHMediaServerEnsureStarted();
            KHLogWrite(KHLogLevelInfo, @"video",
                        @"视频转发已安装：媒体 URL 改写为本地 %@，字节经带代理的 NSURLSession 转发%@",
                        KHMediaServerDescription(),
                        listening ? @"" : @"（本地服务启动失败，转发不会生效）");
        } @catch (NSException *exception) {
            KHLogWrite(KHLogLevelWarning, @"video", @"安装失败: %@", exception);
        }
    }
}

void KHAVRelayInstall(void) {
    if (![KHRuntimeConfig current].videoRelayEnabled) return;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        KHAVInstallWithRetry(0);
    });
}
