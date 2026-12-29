#import <Foundation/Foundation.h>

#ifndef KHWebProbe_h
#define KHWebProbe_h

NS_ASSUME_NONNULL_BEGIN

/**
 * Observation only: is the host app playing media through a WKWebView?
 *
 * On YouTube 21.51 none of the AVFoundation entry points (AVURLAsset /
 * AVPlayerItem / AVPlayer) are ever called in the app process, and the socket
 * hook sees no googlevideo connection either — yet a system Wi-Fi proxy makes
 * the video play. That means the media is fetched by a different process.
 *
 * Two candidates remain: AVFoundation's out-of-process loader (mediaserverd),
 * which an in-process dylib cannot touch at all, and WebKit's network process
 * (HTML5 <video> inside a WKWebView), which the app can steer from inside the
 * process with WKWebsiteDataStore.proxyConfigurations on iOS 17+.
 *
 * These hooks only log: they tell the two apart. Nothing is rewritten.
 *
 * Called once from the dylib constructor. WebKit may not be loaded yet when
 * the dylib loads, so installation retries in the background.
 */
FOUNDATION_EXPORT void KHWebProbeInstall(void);

NS_ASSUME_NONNULL_END

#endif /* KHWebProbe_h */
