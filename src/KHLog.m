#import "KHLog.h"
#import "KHVersion.h"

#include <pthread.h>
#include <time.h>
#include <string.h>
#include <sys/time.h>
#include <mach/mach_time.h>

#pragma mark - Monotonic clock

double KHMonotonicSeconds(void) {
    static mach_timebase_info_data_t info = {0, 0};
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (mach_timebase_info(&info) != KERN_SUCCESS) {
            info.numer = 1; info.denom = 1;
        }
    });
    uint64_t t = mach_absolute_time();
    return (double)t * (double)info.numer / (double)info.denom / 1e9;
}

/** Cheap wall-clock timestamp. Pure C so it is safe during dyld init and on
 *  the connect() hot path (no NSDateFormatter / NSLocale allocation). */
static NSString *KHTimestamp(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tm;
    localtime_r(&tv.tv_sec, &tm);
    return [NSString stringWithFormat:@"%02d:%02d:%02d.%03d",
            tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(tv.tv_usec / 1000)];
}

#pragma mark - State

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray<NSString *> *g_lines = nil;
static NSMutableDictionary<NSString *, NSNumber *> *g_throttle = nil;

static const NSUInteger kMaxLines = 600;
static BOOL g_verbose = NO;
static BOOL g_consoleEnabled = YES;
static NSUInteger g_suppressed = 0;

typedef struct {
    NSUInteger total;
    NSUInteger proxied;
    NSUInteger direct;
    NSUInteger success;
    NSUInteger failure;
    NSUInteger quicBlocked;
    NSUInteger timed;
    double     totalMs;
    double     maxMs;
    NSUInteger videoHooks;
    NSUInteger videoRewrites;
    NSUInteger videoAttach;
    NSUInteger videoAttachFailed;
    NSUInteger videoServe;
    NSUInteger videoOK;
    NSUInteger videoFails;
} KHStats;

static KHStats g_stats;
static NSMutableArray<NSString *> *g_recentFailures = nil;
static NSString *g_lastVideoFailure = nil;
static NSString *g_lastCrashReport = nil;

static NSString *KHLevelName(KHLogLevel level) {
    switch (level) {
        case KHLogLevelError:   return @"E";
        case KHLogLevelWarning: return @"W";
        case KHLogLevelInfo:    return @"I";
        case KHLogLevelDebug:   return @"D";
        case KHLogLevelTrace:   return @"T";
    }
    return @"?";
}

static void KHEnsureStateLocked(void) {
    if (!g_lines) {
        g_lines = [[NSMutableArray alloc] initWithCapacity:kMaxLines];
        g_throttle = [[NSMutableDictionary alloc] init];
        g_recentFailures = [[NSMutableArray alloc] init];
    }
}

#pragma mark - Configuration

void KHLogSetVerbose(BOOL verbose) {
    pthread_mutex_lock(&g_lock);
    g_verbose = verbose;
    pthread_mutex_unlock(&g_lock);
    KHLogWrite(KHLogLevelInfo, @"log", @"verbose logging %@", verbose ? @"ON" : @"OFF");
}

BOOL KHLogIsVerbose(void) {
    pthread_mutex_lock(&g_lock);
    BOOL v = g_verbose;
    pthread_mutex_unlock(&g_lock);
    return v;
}

void KHLogSetConsoleEnabled(BOOL enabled) {
    pthread_mutex_lock(&g_lock);
    g_consoleEnabled = enabled;
    pthread_mutex_unlock(&g_lock);
}

#pragma mark - Writing

static void KHLogCommit(KHLogLevel level, NSString *tag, NSString *message) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    BOOL verbose = g_verbose;
    BOOL console = g_consoleEnabled;
    if (level >= KHLogLevelDebug && !verbose) {
        g_suppressed++;
        pthread_mutex_unlock(&g_lock);
        return;
    }
    NSString *tagPart = tag.length ? [NSString stringWithFormat:@"[%@] ", tag] : @"";
    NSString *line = [NSString stringWithFormat:@"%@ [%@] %@%@", KHTimestamp(),
                      KHLevelName(level), tagPart, message];
    [g_lines addObject:line];
    if (g_lines.count > kMaxLines) {
        [g_lines removeObjectsInRange:NSMakeRange(0, g_lines.count - kMaxLines)];
    }
    pthread_mutex_unlock(&g_lock);

    if (console) {
        NSLog(@"[Keyhole][%@]%@ %@", KHLevelName(level),
              tag.length ? [NSString stringWithFormat:@"[%@]", tag] : @"", message);
    }
}

void KHLogWriteV(KHLogLevel level, NSString *tag, NSString *format, va_list args) {
    if (!format) return;
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    KHLogCommit(level, tag ?: @"", message);
}

void KHLogWrite(KHLogLevel level, NSString *tag, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    KHLogWriteV(level, tag, format, args);
    va_end(args);
}

void KHLogThrottled(NSString *key, NSTimeInterval minInterval, KHLogLevel level,
                     NSString *tag, NSString *format, ...) {
    double now = KHMonotonicSeconds();
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    NSNumber *last = g_throttle[key];
    if (last && (now - last.doubleValue) < minInterval) {
        g_suppressed++;
        pthread_mutex_unlock(&g_lock);
        return;
    }
    g_throttle[key] = @(now);
    if (g_throttle.count > 256) [g_throttle removeAllObjects];
    pthread_mutex_unlock(&g_lock);

    va_list args;
    va_start(args, format);
    KHLogWriteV(level, tag, format, args);
    va_end(args);
}

#pragma mark - Connection accounting

void KHLogRecordConnection(NSString *endpoint, BOOL proxied, BOOL success,
                            double milliseconds, NSString *reason) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    g_stats.total++;
    if (proxied) g_stats.proxied++; else g_stats.direct++;
    if (success) g_stats.success++; else g_stats.failure++;
    if (milliseconds > 0) {
        g_stats.timed++;
        g_stats.totalMs += milliseconds;
        if (milliseconds > g_stats.maxMs) g_stats.maxMs = milliseconds;
    }
    if (!success) {
        NSString *entry = [NSString stringWithFormat:@"%@ %@ → 失败%@",
                           KHTimestamp(), endpoint ?: @"?",
                           reason.length ? [NSString stringWithFormat:@" (%@)", reason] : @""];
        [g_recentFailures insertObject:entry atIndex:0];
        if (g_recentFailures.count > 8) [g_recentFailures removeLastObject];
    }
    pthread_mutex_unlock(&g_lock);
}

void KHLogRecordBlockedQUIC(NSString *endpoint) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    g_stats.quicBlocked++;
    pthread_mutex_unlock(&g_lock);
}

void KHLogRecordVideoRelayHook(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    g_stats.videoHooks++;
    pthread_mutex_unlock(&g_lock);
}

void KHLogRecordVideoRelayRewrite(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    g_stats.videoRewrites++;
    pthread_mutex_unlock(&g_lock);
}

void KHLogRecordVideoRelayAttach(BOOL verified) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    if (verified) g_stats.videoAttach++;
    else          g_stats.videoAttachFailed++;
    pthread_mutex_unlock(&g_lock);
}

void KHLogRecordVideoRelayServe(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    g_stats.videoServe++;
    pthread_mutex_unlock(&g_lock);
}

void KHLogRecordVideoRelayOK(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    g_stats.videoOK++;
    pthread_mutex_unlock(&g_lock);
}

void KHLogRecordVideoRelayFail(NSString *reason) {
    NSString *copy = [reason copy];
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    g_stats.videoFails++;
    if (copy.length) g_lastVideoFailure = copy;
    pthread_mutex_unlock(&g_lock);
}

NSUInteger KHLogVideoRelayHookCount(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    NSUInteger n = g_stats.videoHooks;
    pthread_mutex_unlock(&g_lock);
    return n;
}

NSUInteger KHLogVideoRelayRewriteCount(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    NSUInteger n = g_stats.videoRewrites;
    pthread_mutex_unlock(&g_lock);
    return n;
}

NSUInteger KHLogVideoRelayAttachCount(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    NSUInteger n = g_stats.videoAttach;
    pthread_mutex_unlock(&g_lock);
    return n;
}

NSUInteger KHLogVideoRelayAttachFailedCount(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    NSUInteger n = g_stats.videoAttachFailed;
    pthread_mutex_unlock(&g_lock);
    return n;
}

NSUInteger KHLogVideoRelayServeCount(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    NSUInteger n = g_stats.videoServe;
    pthread_mutex_unlock(&g_lock);
    return n;
}

NSUInteger KHLogVideoRelayOKCount(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    NSUInteger n = g_stats.videoOK;
    pthread_mutex_unlock(&g_lock);
    return n;
}

NSUInteger KHLogVideoRelayFailCount(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    NSUInteger n = g_stats.videoFails;
    pthread_mutex_unlock(&g_lock);
    return n;
}

NSString *KHLogLastVideoFailure(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    NSString *s = g_lastVideoFailure;
    pthread_mutex_unlock(&g_lock);
    return s;
}

void KHLogSetLastCrashReport(NSString *report) {
    NSString *copy = [report copy];
    pthread_mutex_lock(&g_lock);
    g_lastCrashReport = copy;
    pthread_mutex_unlock(&g_lock);
}

NSString *KHLogLastCrashReport(void) {
    pthread_mutex_lock(&g_lock);
    NSString *s = g_lastCrashReport;
    pthread_mutex_unlock(&g_lock);
    return s;
}

void KHLogResetStats(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    memset(&g_stats, 0, sizeof(g_stats));
    [g_recentFailures removeAllObjects];
    g_lastVideoFailure = nil;
    g_suppressed = 0;
    [g_throttle removeAllObjects];
    pthread_mutex_unlock(&g_lock);
    KHLogWrite(KHLogLevelInfo, @"diag", @"统计已重置");
}

NSString *KHLogDiagnosticsSummary(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    KHStats s = g_stats;
    NSUInteger suppressed = g_suppressed;
    pthread_mutex_unlock(&g_lock);

    double avg = s.timed ? (s.totalMs / (double)s.timed) : 0;
    return [NSString stringWithFormat:
            @"拦截 %lu · 经代理 %lu · 成功 %lu · 失败 %lu · 握手均 %.0fms · 抑制 %lu",
            (unsigned long)s.total, (unsigned long)s.proxied,
            (unsigned long)s.success, (unsigned long)s.failure,
            avg, (unsigned long)suppressed];
}

NSString *KHLogDiagnosticsReport(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    KHStats s = g_stats;
    NSUInteger suppressed = g_suppressed;
    NSArray *failures = [g_recentFailures copy];
    NSUInteger buffered = g_lines.count;
    NSString *lastVideoFailure = [g_lastVideoFailure copy];
    NSString *lastCrash = [g_lastCrashReport copy];
    pthread_mutex_unlock(&g_lock);

    double avg = s.timed ? (s.totalMs / (double)s.timed) : 0;
    NSMutableString *report = [NSMutableString string];
    [report appendFormat:@"Keyhole %@\n", KHFullVersionString()];
    [report appendFormat:@"拦截连接    %lu\n", (unsigned long)s.total];
    [report appendFormat:@"  经代理    %lu\n", (unsigned long)s.proxied];
    [report appendFormat:@"  直连/放行 %lu\n", (unsigned long)s.direct];
    [report appendFormat:@"握手成功    %lu\n", (unsigned long)s.success];
    [report appendFormat:@"握手失败    %lu\n", (unsigned long)s.failure];
    [report appendFormat:@"UDP/443阻断 %lu\n", (unsigned long)s.quicBlocked];
    [report appendFormat:@"握手耗时    平均 %.1f ms / 最慢 %.1f ms\n", avg, s.maxMs];
    [report appendFormat:@"日志缓冲    %lu 条，抑制 %lu 条\n",
     (unsigned long)buffered, (unsigned long)suppressed];
    [report appendString:@"\n最近失败：\n"];
    if (failures.count == 0) {
        [report appendString:@"  （无）\n"];
    } else {
        for (NSString *line in failures) [report appendFormat:@"  %@\n", line];
    }

    // A crash from the previous launch is the single most useful fact when the
    // symptom is "it crashes sometimes": it names the signal and the stack.
    if (lastCrash.length) {
        NSArray<NSString *> *crashLines = [lastCrash componentsSeparatedByString:@"\n"];
        NSUInteger shown = MIN(crashLines.count, (NSUInteger)20);
        [report appendString:@"\n── 上次运行崩溃 ──\n"];
        for (NSUInteger i = 0; i < shown; i++) {
            [report appendFormat:@"  %@\n", crashLines[i]];
        }
        if (crashLines.count > shown) {
            [report appendFormat:@"  …（共 %lu 行，完整内容见 [crash] 日志行）\n",
             (unsigned long)crashLines.count];
        }
    }

    [report appendString:@"\n── 视频转发（AVFoundation）──\n"];
    [report appendFormat:@"命中 %lu · 改写 %lu · 本地服务 %lu(失败 %lu) · 取数 %lu\n",
     (unsigned long)s.videoHooks, (unsigned long)s.videoRewrites,
     (unsigned long)s.videoAttach, (unsigned long)s.videoAttachFailed,
     (unsigned long)s.videoServe];
    [report appendFormat:@"回填成功 %lu · 回填失败 %lu\n",
     (unsigned long)s.videoOK, (unsigned long)s.videoFails];
    if (s.videoFails > 0) {
        [report appendFormat:@"最后一次失败：%@\n",
         lastVideoFailure.length ? lastVideoFailure : @"（无描述）"];
    }
    if (s.videoHooks == 0) {
        [report appendString:
         @"判读：一次都没命中 AVURLAsset —— 视频要么没播放，要么走的不是这个入口。\n"
         @"  转发开关只在播放视频时才会产生命中；请打开一个视频后再导出本报告。\n"];
    } else if (s.videoRewrites == 0) {
        [report appendString:
         @"判读：命中了 AVURLAsset 但未改写 —— 该资源域名不在视频 CDN 白名单内，\n"
         @"  或本地服务启动失败（看 [video] 行）。白名单只放 video.twimg.com /\n"
         @"  googlevideo 等视频 CDN 与 .m3u8/.mp4/.m4s 等后缀，避免影响其它资源。\n"];
    } else if (s.videoAttach == 0) {
        [report appendString:
         @"判读：本地媒体服务没起来（bind/listen 失败）—— 转发不会生效。\n"];
    } else if (s.videoServe == 0) {
        [report appendString:
         @"判读：已改写成本地 127.0.0.1 地址，但本地服务一次请求都没收到。\n"
         @"  说明播放器没有用这个 asset 去加载媒体（只是拿它做探测后丢弃），\n"
         @"  或系统 ATS 拦截了 http://127.0.0.1（日志里会出现 -1022）。\n"];
    } else if (s.videoOK == 0) {
        [report appendString:
         @"判读：本地服务收到请求但全部取流失败，看「最后一次失败」——\n"
         @"  多为代理到视频 CDN 的链路问题（403 / 超时 / 代理不通）。\n"];
    } else if (s.videoFails > 0) {
        [report appendString:@"判读：部分分片取流失败，播放可能中断；对照上方失败原因。\n"];
    } else {
        [report appendString:
         @"判读：转发链路全通（改写 → 本地服务取数 → 成功回填）。\n"
         @"  画面仍不出则不是网络问题（编码 / DRM）。\n"];
    }
    return report;
}

#pragma mark - Ring buffer access

NSArray<NSString *> *KHLogRecentLines(NSUInteger limit) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    NSArray *all = [g_lines copy];
    pthread_mutex_unlock(&g_lock);
    if (limit == 0 || all.count <= limit) return all;
    return [all subarrayWithRange:NSMakeRange(all.count - limit, limit)];
}

NSString *KHLogAllLines(void) {
    return [KHLogRecentLines(0) componentsJoinedByString:@"\n"];
}

void KHLogClear(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    [g_lines removeAllObjects];
    [g_throttle removeAllObjects];
    pthread_mutex_unlock(&g_lock);
}

NSUInteger KHLogSuppressedCount(void) {
    pthread_mutex_lock(&g_lock);
    KHEnsureStateLocked();
    NSUInteger n = g_suppressed;
    pthread_mutex_unlock(&g_lock);
    return n;
}
