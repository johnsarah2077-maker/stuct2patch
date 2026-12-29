#import "KHProxyEngine.h"
#import "KHSocketHook.h"
#import "KHGestureTrigger.h"
#import "KHAVRelay.h"
#import "KHWebProbe.h"
#import "KHCrashGuard.h"
#import "KHMediaServer.h"
#import "KHSettings.h"
#import "KHRuntimeConfig.h"
#import "KHLog.h"
#import "KHVersion.h"
#import "KHCore.h"

#import <UIKit/UIKit.h>
#include <unistd.h>

/**
 * dylib constructor.
 *
 * TrollFools path: dyld loads us via LC_LOAD_DYLIB before the app's main().
 * LiveContainer path: TweakLoader dlopen()s us before jumping to the guest
 * entry point. Either way we install hooks before the app creates sessions.
 *
 * Deliberately NO dependency on CydiaSubstrate / libhooker / ElleKit.
 */
__attribute__((constructor))
static void KHInitialize(void) {
    @autoreleasepool {
        // Install first. Everything past this point can be killed by the system
        // (jetsam), by a Swift assertion (SIGTRAP/SIGILL) or by an escaped ObjC
        // exception; without this the next launch has no idea which it was.
        KHCrashGuardInstall();

        // An uncaught ObjC exception before main() aborts the host app with no
        // useful trace. Swallow it and log instead: a partially-initialised
        // tweak must never be the reason an app "crashes on launch".
        @try {
            NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
            if (!bundleID.length) return; // app extension / non-UI process

            // First log line carries the exact build. Keep the C string
            // referenced so `strings | grep Keyhole/` shows the version.
            KHLogWrite(KHLogLevelInfo, @"init", @"%s starting in %@",
                        KHVersionCString(), bundleID);

            // A jetsam / watchdog kill is SIGKILL: the crash guard cannot see
            // it, which is why "opening a video closes the app" arrived with
            // no [crash] section at all. The media path leaves breadcrumbs
            // instead; show what the previous launch reached.
            NSString *trace = KHMediaServerPreviousTrace();
            if (trace.length) {
                KHLogWrite(KHLogLevelInfo, @"video",
                            @"上次运行的媒体链路最后几步（SIGKILL 也能留下）：\n%@", trace);
            }

            [[KHSettings shared] reload];   // also publishes the runtime snapshot
            [KHProxyEngine install];
            [KHSocketHook install];

            // Embedded sing-box core: start it in the background when the user
            // enabled core mode. Traffic is redirected to 127.0.0.1 once the
            // runtime snapshot republishes after a successful start.
            if ([KHSettings shared].coreEnabled) {
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    [[KHCore shared] startIfNeeded];
                });
                // The published proxy already points at 127.0.0.1:10808 (see
                // KHRuntimeConfig), so the app's first request would hit a
                // closed port unless sing-box is listening. Wait for it here:
                // measured ~85 ms, capped at 1.5 s, and bail out at once if the
                // start failed (startFailed).
                NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1.5];
                while (![KHCore shared].running && ![KHCore shared].startFailed &&
                       deadline.timeIntervalSinceNow > 0) {
                    usleep(10 * 1000);
                }
            }

            // No-op unless the user enabled video relay: AVFoundation media
            // loads do not honour the session proxy dictionary, so video is
            // the one thing a proxy dictionary alone can never fix.
            KHAVRelayInstall();
            // Observation only: is video loaded in a WKWebView (WebKit network
            // process) rather than in this process' AVFoundation? Logs and
            // nothing else.
            KHWebProbeInstall();

            KHRuntimeConfig *cfg = [KHRuntimeConfig current];
            KHLogWrite(KHLogLevelInfo, @"init",
                        @"Keyhole %@ ready | enabled=%d socket=%d quic=%d type=%@ %@:%ld | TCP代理=%@ QUIC阻断=%@ DNS=%@",
                        KHFullVersionString(), cfg.enabled, cfg.socketHookEnabled, cfg.blockQUIC,
                        KHNameForProxyType(cfg.proxyType), cfg.host, (long)cfg.port,
                        (cfg.enabled && cfg.socketHookEnabled) ? @"开" : @"关",
                        (cfg.enabled && cfg.blockQUIC) ? @"开" : @"关",
                        (cfg.enabled && cfg.socketHookEnabled)
                            ? @"代理远端(域名还原)" : @"本机(CFNetwork)");

            dispatch_async(dispatch_get_main_queue(), ^{
                @try {
                    [KHGestureTrigger install];
                    KHLogWrite(KHLogLevelInfo, @"init",
                                @"gesture installed | iOS %@ | 双指长按打开设置面板",
                                [[UIDevice currentDevice] systemVersion]);
                } @catch (NSException *exception) {
                    NSLog(@"[Keyhole][E] gesture init exception: %@", exception);
                }
            });
        } @catch (NSException *exception) {
            NSLog(@"[Keyhole][E] init exception (tweak disabled for this launch): %@",
                  exception);
        }
    }
}
