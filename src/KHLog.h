#import <Foundation/Foundation.h>
#include <stdarg.h>

#ifndef KHLog_h
#define KHLog_h

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, KHLogLevel) {
    KHLogLevelError   = 0,
    KHLogLevelWarning = 1,
    KHLogLevelInfo    = 2,
    KHLogLevelDebug   = 3,
    KHLogLevelTrace   = 4,
};

/** Monotonic seconds for timing. Never affected by wall-clock adjustments. */
FOUNDATION_EXPORT double KHMonotonicSeconds(void);

/** Verbose (Debug/Trace) logging is off by default to keep the hot path cheap. */
FOUNDATION_EXPORT void KHLogSetVerbose(BOOL verbose);
FOUNDATION_EXPORT BOOL KHLogIsVerbose(void);
FOUNDATION_EXPORT void KHLogSetConsoleEnabled(BOOL enabled);

FOUNDATION_EXPORT void KHLogWriteV(KHLogLevel level, NSString *tag,
                                    NSString *format, va_list args) NS_FORMAT_FUNCTION(3, 0);
FOUNDATION_EXPORT void KHLogWrite(KHLogLevel level, NSString *tag,
                                   NSString *format, ...) NS_FORMAT_FUNCTION(3, 4);

/** Drops repeats of the same key within minInterval; counts them as suppressed. */
FOUNDATION_EXPORT void KHLogThrottled(NSString *key, NSTimeInterval minInterval,
                                       KHLogLevel level, NSString *tag,
                                       NSString *format, ...) NS_FORMAT_FUNCTION(5, 6);

#pragma mark - Video relay accounting

/** AVFoundation loads media through its own network stack, so the injected
 *  NSURLSession proxy dictionary does not apply to it. Media URLs are rewritten
 *  to a loopback HTTP server inside this process, which fetches the bytes
 *  through our proxied session. The counters make the report state exactly
 *  where that chain breaks instead of "video does not play". */
FOUNDATION_EXPORT void KHLogRecordVideoRelayHook(void);
FOUNDATION_EXPORT void KHLogRecordVideoRelayRewrite(void);
/** Local server state and requests it received. These are separate on purpose:
 *  "rewritten but the server never saw a request" means the player never used
 *  the rewritten asset, which is a different bug from a failed upstream fetch. */
FOUNDATION_EXPORT void KHLogRecordVideoRelayAttach(BOOL verified);
FOUNDATION_EXPORT void KHLogRecordVideoRelayServe(void);
FOUNDATION_EXPORT void KHLogRecordVideoRelayOK(void);
FOUNDATION_EXPORT void KHLogRecordVideoRelayFail(NSString *reason);
FOUNDATION_EXPORT NSUInteger KHLogVideoRelayHookCount(void);
FOUNDATION_EXPORT NSUInteger KHLogVideoRelayRewriteCount(void);
FOUNDATION_EXPORT NSUInteger KHLogVideoRelayAttachCount(void);
FOUNDATION_EXPORT NSUInteger KHLogVideoRelayAttachFailedCount(void);
FOUNDATION_EXPORT NSUInteger KHLogVideoRelayServeCount(void);
FOUNDATION_EXPORT NSUInteger KHLogVideoRelayOKCount(void);
FOUNDATION_EXPORT NSUInteger KHLogVideoRelayFailCount(void);
FOUNDATION_EXPORT NSString * _Nullable KHLogLastVideoFailure(void);

#pragma mark - Connection accounting

FOUNDATION_EXPORT void KHLogRecordConnection(NSString *endpoint, BOOL proxied, BOOL success,
                                              double milliseconds, NSString * _Nullable reason);
FOUNDATION_EXPORT void KHLogRecordBlockedQUIC(NSString *endpoint);
FOUNDATION_EXPORT void KHLogResetStats(void);

/** Crash recorded during the previous launch (set once at startup by the crash
 *  guard). Shown in the report so "it crashes sometimes" becomes a signal name
 *  and a backtrace instead of a guess. */
FOUNDATION_EXPORT void KHLogSetLastCrashReport(NSString * _Nullable report);
FOUNDATION_EXPORT NSString * _Nullable KHLogLastCrashReport(void);

/** Single-line summary for the settings cell. */
FOUNDATION_EXPORT NSString *KHLogDiagnosticsSummary(void);
/** Full multi-line report for copy / share. */
FOUNDATION_EXPORT NSString *KHLogDiagnosticsReport(void);

#pragma mark - Ring buffer

FOUNDATION_EXPORT NSArray<NSString *> *KHLogRecentLines(NSUInteger limit);
FOUNDATION_EXPORT NSString *KHLogAllLines(void);
FOUNDATION_EXPORT void KHLogClear(void);
FOUNDATION_EXPORT NSUInteger KHLogSuppressedCount(void);

NS_ASSUME_NONNULL_END

/* Convenience macros. KHLog keeps the original call sites working. */
#define KHLog(fmt, ...)          KHLogWrite(KHLogLevelInfo,    @"", fmt, ##__VA_ARGS__)
#define KHLogError(fmt, ...)     KHLogWrite(KHLogLevelError,   @"", fmt, ##__VA_ARGS__)
#define KHLogWarn(fmt, ...)      KHLogWrite(KHLogLevelWarning, @"", fmt, ##__VA_ARGS__)
#define KHLogDebug(fmt, ...)     KHLogWrite(KHLogLevelDebug,   @"", fmt, ##__VA_ARGS__)
#define KHLogTrace(fmt, ...)     KHLogWrite(KHLogLevelTrace,   @"", fmt, ##__VA_ARGS__)
/* Hot-path logging uses KHLogThrottled directly: a macro wrapper cannot
 * safely accept keys built with [NSString stringWithFormat:...] because the
 * preprocessor splits on commas inside square brackets. */

#endif /* KHLog_h */
