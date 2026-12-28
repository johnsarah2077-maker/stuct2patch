#import <Foundation/Foundation.h>

#ifndef KHMediaServer_h
#define KHMediaServer_h

NS_ASSUME_NONNULL_BEGIN

/**
 * A loopback HTTP server that lives inside the host app.
 *
 * Why it exists: AVFoundation never consults NSURLSession, so
 * connectionProxyDictionary does not apply to video, and (measured on iOS
 * 16.6.1 with the X app) it also never calls AVAssetResourceLoader for a
 * custom-scheme AVURLAsset. A plain http://127.0.0.1 URL has neither problem:
 * AVFoundation loads it with its normal HTTP stack, and every byte then comes
 * from us, fetched through the injected proxy.
 */
FOUNDATION_EXPORT BOOL KHMediaServerEnsureStarted(void);
FOUNDATION_EXPORT uint16_t KHMediaServerPort(void);
FOUNDATION_EXPORT NSString *KHMediaServerDescription(void);

/** http(s) URL -> http://127.0.0.1:<port>/v/<base64url(origin)>. nil if not
 *  applicable or the server cannot start. */
FOUNDATION_EXPORT NSURL * _Nullable KHMediaServerWrapURL(NSURL *origin);

/** YES when the URL points at this server (used to avoid double wrapping). */
FOUNDATION_EXPORT BOOL KHMediaServerIsLocalURL(NSURL *url);

/** The request currently being served, as a plain C string.
 *
 *  Read by the crash guard from a signal handler, so it must never allocate,
 *  take a lock, or touch Foundation. */
FOUNDATION_EXPORT const char *KHMediaServerActivity(void);

/** Last stages recorded by the previous launch, or nil.
 *
 *  A jetsam / watchdog kill sends SIGKILL, which no crash handler can catch.
 *  The media path therefore leaves a one-line breadcrumb per stage in a small
 *  file; this reads (and clears) what the previous launch left behind, so a
 *  build that dies still says where it died. Call once at startup. */
FOUNDATION_EXPORT NSString * _Nullable KHMediaServerPreviousTrace(void);

NS_ASSUME_NONNULL_END

#endif /* KHMediaServer_h */
