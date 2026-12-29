#import "KHSocketHook.h"
#import "KHSettings.h"
#import "KHRuntimeConfig.h"
#import "KHLog.h"
#import "fishhook.h"

#include <sys/socket.h>
#include <sys/types.h>
#include <netinet/tcp.h>
#include <sys/uio.h>
#include <sys/time.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <fcntl.h>
#include <errno.h>
#include <unistd.h>
#include <string.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <dlfcn.h>

static int (*kh_orig_connect)(int, const struct sockaddr *, socklen_t);
static int (*kh_orig_getaddrinfo)(const char *, const char *,
                                   const struct addrinfo *, struct addrinfo **);
/* connectx() — same layout as <sys/socket.h>, defined here so the hook does
 * not depend on the SDK exposing the prototype. */
typedef struct kh_connectx_endpoints {
    unsigned int sae_srcif;
    const struct sockaddr *sae_srcaddr;
    socklen_t sae_srcaddrlen;
    const struct sockaddr *sae_dstaddr;
    socklen_t sae_dstaddrlen;
} kh_connectx_endpoints_t;
static int (*kh_orig_connectx)(int, const kh_connectx_endpoints_t *,
                                uint32_t, unsigned int,
                                const struct iovec *, unsigned int,
                                size_t *, uint32_t *);
static __thread int kh_bypass = 0;

static const double kHandshakeTimeout = 4.0;
static const double kProbeTimeout    = 6.0;
static NSString * const kProbeHostname = @"www.google.com";

void KHSocketHookSetBypass(BOOL bypass) {
    kh_bypass = bypass ? 1 : 0;
}

#pragma mark - sockaddr helpers

/** Basename of the image a return address lives in (e.g. "YouTube",
 *  "libnetwork.dylib", "CFNetwork"). Used to tell which network stack in the
 *  process called connect() with an IP we could not map back to a hostname. */
static NSString *kh_caller_image(void *address) {
    Dl_info info;
    if (!address || !dladdr(address, &info) || !info.dli_fname) return @"?";
    const char *base = strrchr(info.dli_fname, '/');
    const char *name = base ? base + 1 : info.dli_fname;
    NSString *s = [NSString stringWithUTF8String:name];
    return s.length ? s : @"?";
}

static int kh_port(const struct sockaddr *addr) {
    if (!addr) return 0;
    if (addr->sa_family == AF_INET)  return ntohs(((const struct sockaddr_in *)addr)->sin_port);
    if (addr->sa_family == AF_INET6) return ntohs(((const struct sockaddr_in6 *)addr)->sin6_port);
    return 0;
}

static BOOL kh_is_loopback(const struct sockaddr *addr) {
    if (addr->sa_family == AF_INET) {
        uint32_t a = ntohl(((const struct sockaddr_in *)addr)->sin_addr.s_addr);
        return (a & 0xFF000000u) == 0x7F000000u || a == 0;
    }
    if (addr->sa_family == AF_INET6) {
        return IN6_IS_ADDR_LOOPBACK(&((const struct sockaddr_in6 *)addr)->sin6_addr);
    }
    return NO;
}

static BOOL kh_sockaddr_equal(const struct sockaddr *a, const struct sockaddr *b) {
    if (!a || !b || a->sa_family != b->sa_family) return NO;
    if (a->sa_family == AF_INET) {
        const struct sockaddr_in *x = (const struct sockaddr_in *)a;
        const struct sockaddr_in *y = (const struct sockaddr_in *)b;
        return x->sin_addr.s_addr == y->sin_addr.s_addr && x->sin_port == y->sin_port;
    }
    if (a->sa_family == AF_INET6) {
        const struct sockaddr_in6 *x = (const struct sockaddr_in6 *)a;
        const struct sockaddr_in6 *y = (const struct sockaddr_in6 *)b;
        return memcmp(&x->sin6_addr, &y->sin6_addr, 16) == 0 && x->sin6_port == y->sin6_port;
    }
    return NO;
}

static NSString *kh_ip_string(const struct sockaddr *addr) {
    if (!addr) return nil;
    char ip[INET6_ADDRSTRLEN] = {0};
    const void *src = NULL;
    if (addr->sa_family == AF_INET)       src = &((const struct sockaddr_in *)addr)->sin_addr;
    else if (addr->sa_family == AF_INET6) src = &((const struct sockaddr_in6 *)addr)->sin6_addr;
    else return nil;
    if (!inet_ntop(addr->sa_family, src, ip, sizeof(ip))) return nil;
    return [NSString stringWithUTF8String:ip];
}

static BOOL kh_is_numeric_host(const char *host) {
    if (!host || !*host) return YES;
    struct in_addr a4;
    struct in6_addr a6;
    return inet_pton(AF_INET, host, &a4) == 1 || inet_pton(AF_INET6, host, &a6) == 1;
}

#pragma mark - Proxy address cache + IP -> hostname map

static pthread_mutex_t g_proxyLock = PTHREAD_MUTEX_INITIALIZER;
static NSString *g_proxyCacheKey = nil;
static struct sockaddr_storage g_proxyCacheAddr;
static socklen_t g_proxyCacheLen = 0;
static BOOL g_proxyCacheValid = NO;

static pthread_mutex_t g_dnsLock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableDictionary<NSString *, NSString *> *g_dnsMap = nil;

void KHSocketHookInvalidateCache(void) {
    pthread_mutex_lock(&g_proxyLock);
    g_proxyCacheValid = NO;
    g_proxyCacheKey = nil;
    pthread_mutex_unlock(&g_proxyLock);
    KHLogDebug(@"proxy address cache invalidated");
}

/** Observe DNS results (never alter them) so connect() can recover the
 *  original hostname and let the proxy resolve it remotely. */
static int kh_getaddrinfo(const char *hostname, const char *service,
                           const struct addrinfo *hints, struct addrinfo **res) {
    if (!kh_orig_getaddrinfo) return EAI_FAIL;
    int rc = kh_orig_getaddrinfo(hostname, service, hints, res);
    if (rc != 0 || !res || !*res || kh_bypass || !hostname ||
        kh_is_numeric_host(hostname)) {
        return rc;
    }

    NSString *name = [NSString stringWithUTF8String:hostname];
    if (!name.length || name.length > 253) return rc;

    NSMutableArray<NSArray<NSString *> *> *pairs = [NSMutableArray arrayWithCapacity:4];
    char ip[INET6_ADDRSTRLEN];
    int count = 0;
    for (struct addrinfo *ai = *res; ai && count < 8; ai = ai->ai_next, count++) {
        const void *src = NULL;
        if (ai->ai_family == AF_INET && ai->ai_addr) {
            src = &((struct sockaddr_in *)ai->ai_addr)->sin_addr;
        } else if (ai->ai_family == AF_INET6 && ai->ai_addr) {
            src = &((struct sockaddr_in6 *)ai->ai_addr)->sin6_addr;
        } else {
            continue;
        }
        if (!inet_ntop(ai->ai_family, src, ip, sizeof(ip))) continue;
        NSString *key = [NSString stringWithUTF8String:ip];
        if (key) [pairs addObject:@[key, name]];
    }

    if (pairs.count) {
        pthread_mutex_lock(&g_dnsLock);
        if (!g_dnsMap) g_dnsMap = [[NSMutableDictionary alloc] init];
        if (g_dnsMap.count > 512) [g_dnsMap removeAllObjects];
        for (NSArray<NSString *> *pair in pairs) g_dnsMap[pair[0]] = pair[1];
        pthread_mutex_unlock(&g_dnsLock);
        KHLogTrace(@"DNS %@ -> %lu address(es)", name, (unsigned long)pairs.count);
        // Presence check: is getaddrinfo called at all in this process?
        KHLogThrottled(@"dns-any", 2.0, KHLogLevelInfo, @"net",
                        @"getaddrinfo 调用: %@ → %lu 个地址", name, (unsigned long)pairs.count);
        NSString *lower = name.lowercaseString;
        if ([lower containsString:@"googlevideo"] || [lower containsString:@"google"] ||
            [lower containsString:@"ytimg"] || [lower containsString:@"youtube"] ||
            [lower containsString:@"ggpht"]) {
            KHLogThrottled([NSString stringWithFormat:@"dns-%@", lower], 5.0,
                            KHLogLevelInfo, @"net",
                            @"getaddrinfo %@ → %lu 个地址（首个 %@）",
                            name, (unsigned long)pairs.count,
                            pairs.firstObject ? pairs.firstObject[0] : @"-");
        }
    }
    return rc;
}

/* mDNSResponder's async resolver: this is how YouTube's network stack resolves
 * media hosts (rr*.googlevideo.com, redirector.googlevideo.com). Answers come
 * from the system DNS, which in this network returns poisoned IPs; the
 * connect() hook would then only see the poisoned IP and send it to the SOCKS
 * proxy as a literal address (wrong server -> TLS fails -> black video).
 *
 * The request itself is passed through untouched. The reply callback is
 * wrapped only to learn "this IP was handed out for this hostname", which is
 * recorded in the same IP->hostname map the getaddrinfo hook fills. connect()
 * then restores the hostname and lets the proxy resolve it remotely. */
typedef void (*kh_dns_addr_reply_fn)(void *sdRef, uint32_t flags, uint32_t interfaceIndex,
                                      int32_t errorCode, const char *hostname,
                                      const struct sockaddr *address, uint32_t ttl,
                                      void *context);

typedef struct kh_dns_addr_ctx {
    void *origCallBack;
    void *origContext;
} kh_dns_addr_ctx;

static void kh_record_dns_pair(NSString *ip, NSString *name) {
    if (!ip.length || !name.length) return;
    pthread_mutex_lock(&g_dnsLock);
    if (!g_dnsMap) g_dnsMap = [[NSMutableDictionary alloc] init];
    if (g_dnsMap.count > 512) [g_dnsMap removeAllObjects];
    g_dnsMap[ip] = name;
    pthread_mutex_unlock(&g_dnsLock);
}

static void kh_dns_addr_reply(void *sdRef, uint32_t flags, uint32_t interfaceIndex,
                               int32_t errorCode, const char *hostname,
                               const struct sockaddr *address, uint32_t ttl, void *context) {
    kh_dns_addr_ctx *ctx = (kh_dns_addr_ctx *)context;
    if (!ctx) return;
    if (errorCode == 0 && address && hostname && hostname[0]) {
        NSString *ip = kh_ip_string(address);
        NSString *name = [NSString stringWithUTF8String:hostname];
        if (ip.length && name.length) {
            kh_record_dns_pair(ip, name);
            KHLogThrottled([NSString stringWithFormat:@"dnsgs-ans-%@", ip], 5.0,
                            KHLogLevelInfo, @"net",
                            @"DNSServiceGetAddrInfo 结果 %@ → %@（已记入域名还原）", name, ip);
        }
    }
    kh_dns_addr_reply_fn orig = (kh_dns_addr_reply_fn)ctx->origCallBack;
    if (orig) {
        orig(sdRef, flags, interfaceIndex, errorCode, hostname, address, ttl, ctx->origContext);
    }
    // A query can report several addresses; the context is intentionally not
    // freed (a few bytes per lookup) rather than risking a use-after-free.
}

typedef int32_t (*kh_dnsgetaddrinfo_fn)(void **sdRef, uint32_t flags,
                                        uint32_t interfaceIndex, uint32_t protocol,
                                        const char *hostname, void *callBack,
                                        void *context);
static kh_dnsgetaddrinfo_fn kh_orig_DNSServiceGetAddrInfo = NULL;

static int32_t kh_DNSServiceGetAddrInfo(void **sdRef, uint32_t flags, uint32_t interfaceIndex,
                                        uint32_t protocol, const char *hostname,
                                        void *callBack, void *context) {
    if (hostname && hostname[0]) {
        NSString *name = [NSString stringWithUTF8String:hostname];
        if (name.length) {
            KHLogThrottled([NSString stringWithFormat:@"dnsgs-%@", name.lowercaseString], 5.0,
                            KHLogLevelInfo, @"net", @"DNSServiceGetAddrInfo %@", name);
        }
    }
    if (!kh_orig_DNSServiceGetAddrInfo) return -65537; // kDNSServiceErr_Unsupported
    if (callBack) {
        kh_dns_addr_ctx *ctx = (kh_dns_addr_ctx *)malloc(sizeof(kh_dns_addr_ctx));
        if (ctx) {
            ctx->origCallBack = callBack;
            ctx->origContext = context;
            return kh_orig_DNSServiceGetAddrInfo(sdRef, flags, interfaceIndex, protocol, hostname,
                                                  (void *)kh_dns_addr_reply, ctx);
        }
    }
    return kh_orig_DNSServiceGetAddrInfo(sdRef, flags, interfaceIndex, protocol, hostname,
                                          callBack, context);
}

static NSString *kh_hostname_for_addr(const struct sockaddr *addr) {
    NSString *ip = kh_ip_string(addr);
    if (!ip) return nil;
    pthread_mutex_lock(&g_dnsLock);
    NSString *host = g_dnsMap ? g_dnsMap[ip] : nil;
    pthread_mutex_unlock(&g_dnsLock);
    return host;
}

/** Uncached resolver. Used by the latency probe so probing an inactive
 *  profile cannot evict the active profile's cached address. */
static BOOL kh_resolve_host(NSString *host, NSInteger port,
                             struct sockaddr_storage *out, socklen_t *outLen) {
    if (!host.length || port <= 0 || port > 65535) return NO;
    NSString *portString = [NSString stringWithFormat:@"%ld", (long)port];
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    struct addrinfo *result = NULL;
    int saved = kh_bypass;
    kh_bypass = 1;
    int rc = kh_orig_getaddrinfo
        ? kh_orig_getaddrinfo(host.UTF8String, portString.UTF8String, &hints, &result)
        : EAI_FAIL;
    kh_bypass = saved;

    if (rc != 0 || !result || !result->ai_addr || result->ai_addrlen > sizeof(*out)) {
        if (result) freeaddrinfo(result);
        return NO;
    }
    memset(out, 0, sizeof(*out));
    memcpy(out, result->ai_addr, result->ai_addrlen);
    *outLen = result->ai_addrlen;
    freeaddrinfo(result);
    return YES;
}

static BOOL kh_resolve_proxy(NSString *host, NSInteger port,
                              struct sockaddr_storage *out, socklen_t *outLen) {
    NSString *key = [NSString stringWithFormat:@"%@:%ld", host, (long)port];
    pthread_mutex_lock(&g_proxyLock);
    if (g_proxyCacheValid && [g_proxyCacheKey isEqualToString:key]) {
        *out = g_proxyCacheAddr;
        *outLen = g_proxyCacheLen;
        pthread_mutex_unlock(&g_proxyLock);
        return YES;
    }
    pthread_mutex_unlock(&g_proxyLock);

    struct sockaddr_storage ss;
    socklen_t len = 0;
    if (!kh_resolve_host(host, port, &ss, &len)) {
        KHLogThrottled(@"resolve-fail", 10.0, KHLogLevelWarning, @"net",
                        @"代理地址解析失败: %@", key);
        return NO;
    }

    pthread_mutex_lock(&g_proxyLock);
    g_proxyCacheKey = key;
    g_proxyCacheAddr = ss;
    g_proxyCacheLen = len;
    g_proxyCacheValid = YES;
    pthread_mutex_unlock(&g_proxyLock);
    KHLogWrite(KHLogLevelInfo, @"net", @"代理地址已缓存 %@ → %@",
                key, kh_ip_string((const struct sockaddr *)&ss) ?: @"?");
    return YES;
}

#pragma mark - Deadline-driven I/O (fd stays non-blocking, no thread stalls)

static int kh_wait_fd(int fd, short events, double deadline) {
    for (;;) {
        double now = KHMonotonicSeconds();
        if (now >= deadline) { errno = ETIMEDOUT; return -1; }
        int ms = (int)((deadline - now) * 1000.0);
        if (ms < 1) ms = 1;
        if (ms > 500) ms = 500;
        struct pollfd pfd;
        memset(&pfd, 0, sizeof(pfd));
        pfd.fd = fd;
        pfd.events = events;
        int rc = poll(&pfd, 1, ms);
        if (rc > 0) {
            if (pfd.revents & (POLLERR | POLLNVAL)) { errno = EIO; return -1; }
            if (pfd.revents & (POLLHUP | events)) return 0;
            continue;
        }
        if (rc == 0) continue;
        if (errno == EINTR) continue;
        return -1;
    }
}

static int kh_send_all(int fd, const void *buffer, size_t length, double deadline) {
    const uint8_t *p = (const uint8_t *)buffer;
    size_t left = length;
    while (left > 0) {
        ssize_t n = send(fd, p, left, 0);
        if (n > 0) { p += n; left -= (size_t)n; continue; }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (kh_wait_fd(fd, POLLOUT, deadline) != 0) return -1;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        return -1;
    }
    return 0;
}

static int kh_recv_all(int fd, void *buffer, size_t length, double deadline) {
    uint8_t *p = (uint8_t *)buffer;
    size_t left = length;
    while (left > 0) {
        ssize_t n = recv(fd, p, left, 0);
        if (n > 0) { p += n; left -= (size_t)n; continue; }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (kh_wait_fd(fd, POLLIN, deadline) != 0) return -1;
            continue;
        }
        if (n == 0) { errno = ECONNRESET; return -1; }
        if (n < 0 && errno == EINTR) continue;
        return -1;
    }
    return 0;
}

#pragma mark - SOCKS5 handshake (RFC 1928)

static NSString *kh_socks5_error(uint8_t rep) {
    switch (rep) {
        case 0x01: return @"代理一般性失败";
        case 0x02: return @"规则禁止连接";
        case 0x03: return @"网络不可达";
        case 0x04: return @"主机不可达";
        case 0x05: return @"目标拒绝连接";
        case 0x06: return @"TTL 过期";
        case 0x07: return @"不支持的命令";
        case 0x08: return @"不支持的地址类型";
        default:   return [NSString stringWithFormat:@"SOCKS5 错误 0x%02X", rep];
    }
}

static int kh_socks5_handshake(int fd, const struct sockaddr *dst, NSString *hostname,
                                KHRuntimeConfig *cfg, double deadline,
                                NSString **outError) {
    uint8_t reply[2] = {0};
    const BOOL useAuth = cfg.username.length > 0;

    if (useAuth) {
        uint8_t greeting[4] = {0x05, 0x02, 0x00, 0x02}; // no-auth + user/pass
        if (kh_send_all(fd, greeting, sizeof(greeting), deadline) != 0) {
            *outError = @"发送 SOCKS5 协商失败"; return -1;
        }
        if (kh_recv_all(fd, reply, 2, deadline) != 0 || reply[0] != 0x05) {
            *outError = @"SOCKS5 协商响应无效"; return -1;
        }
        if (reply[1] == 0x02) {
            const char *user = cfg.username.UTF8String;
            const char *pass = cfg.password.UTF8String ?: "";
            size_t ulen = strlen(user), plen = strlen(pass);
            if (ulen > 255 || plen > 255) { *outError = @"认证字段过长"; return -1; }
            uint8_t auth[515];
            size_t n = 0;
            auth[n++] = 0x01;
            auth[n++] = (uint8_t)ulen;
            memcpy(auth + n, user, ulen); n += ulen;
            auth[n++] = (uint8_t)plen;
            memcpy(auth + n, pass, plen); n += plen;
            if (kh_send_all(fd, auth, n, deadline) != 0) {
                *outError = @"发送代理认证失败"; return -1;
            }
            uint8_t authReply[2] = {0};
            if (kh_recv_all(fd, authReply, 2, deadline) != 0 || authReply[1] != 0x00) {
                *outError = @"代理认证失败（用户名/密码）"; return -1;
            }
        } else if (reply[1] != 0x00) {
            *outError = @"代理不支持可用的认证方式"; return -1;
        }
    } else {
        uint8_t greeting[3] = {0x05, 0x01, 0x00};
        if (kh_send_all(fd, greeting, sizeof(greeting), deadline) != 0) {
            *outError = @"发送 SOCKS5 协商失败"; return -1;
        }
        if (kh_recv_all(fd, reply, 2, deadline) != 0 || reply[0] != 0x05 || reply[1] != 0x00) {
            *outError = @"SOCKS5 协商被拒绝"; return -1;
        }
    }

    // Prefer ATYP=DOMAIN so the proxy resolves DNS remotely. connect() only
    // gives us an IP, which is often polluted on restricted networks.
    NSData *hostData = hostname.length ? [hostname dataUsingEncoding:NSUTF8StringEncoding] : nil;
    BOOL useDomain = hostData.length > 0 && hostData.length <= 255 &&
                     !kh_is_numeric_host(hostname.UTF8String);

    uint8_t request[262] = {0};
    size_t n = 0;
    request[n++] = 0x05;
    request[n++] = 0x01;
    request[n++] = 0x00;
    if (useDomain) {
        request[n++] = 0x03;
        request[n++] = (uint8_t)hostData.length;
        memcpy(request + n, hostData.bytes, hostData.length);
        n += hostData.length;
    } else if (dst->sa_family == AF_INET) {
        request[n++] = 0x01;
        memcpy(request + n, &((const struct sockaddr_in *)dst)->sin_addr.s_addr, 4); n += 4;
    } else if (dst->sa_family == AF_INET6) {
        request[n++] = 0x04;
        memcpy(request + n, &((const struct sockaddr_in6 *)dst)->sin6_addr, 16); n += 16;
    } else {
        *outError = @"目标地址族不支持"; return -1;
    }
    uint16_t netPort = htons((uint16_t)kh_port(dst));
    memcpy(request + n, &netPort, 2); n += 2;

    if (kh_send_all(fd, request, n, deadline) != 0) {
        *outError = @"发送 SOCKS5 CONNECT 失败"; return -1;
    }

    uint8_t head[4] = {0};
    if (kh_recv_all(fd, head, 4, deadline) != 0 || head[0] != 0x05) {
        *outError = @"SOCKS5 CONNECT 响应无效"; return -1;
    }
    if (head[1] != 0x00) {
        *outError = kh_socks5_error(head[1]); return -1;
    }

    size_t remaining = 2; // BND.PORT
    if (head[3] == 0x01) remaining += 4;
    else if (head[3] == 0x04) remaining += 16;
    else if (head[3] == 0x03) {
        uint8_t length = 0;
        if (kh_recv_all(fd, &length, 1, deadline) != 0) {
            *outError = @"读取 SOCKS5 绑定地址失败"; return -1;
        }
        remaining += length;
    } else {
        *outError = @"SOCKS5 响应地址类型无效"; return -1;
    }
    uint8_t tail[300] = {0};
    if (kh_recv_all(fd, tail, remaining, deadline) != 0) {
        *outError = @"读取 SOCKS5 响应尾失败"; return -1;
    }
    return 0;
}

#pragma mark - HTTP CONNECT handshake

static int kh_http_connect_handshake(int fd, const struct sockaddr *dst, NSString *hostname,
                                      KHRuntimeConfig *cfg, double deadline,
                                      NSString **outError) {
    int port = kh_port(dst);
    NSString *ip = kh_ip_string(dst) ?: @"0.0.0.0";
    BOOL useDomain = hostname.length > 0 && !kh_is_numeric_host(hostname.UTF8String);
    NSString *targetHost = useDomain ? hostname : ip;
    NSString *target = [NSString stringWithFormat:@"%@:%d", targetHost, port];

    NSMutableString *request = [NSMutableString stringWithFormat:
        @"CONNECT %@ HTTP/1.1\r\nHost: %@\r\nProxy-Connection: Keep-Alive\r\n",
        target, target];
    if (cfg.username.length) {
        NSString *credentials = [NSString stringWithFormat:@"%@:%@", cfg.username, cfg.password ?: @""];
        NSData *data = [credentials dataUsingEncoding:NSUTF8StringEncoding];
        [request appendFormat:@"Proxy-Authorization: Basic %@\r\n",
         [data base64EncodedStringWithOptions:0]];
    }
    [request appendString:@"\r\n"];

    const char *raw = request.UTF8String;
    if (kh_send_all(fd, raw, strlen(raw), deadline) != 0) {
        *outError = @"发送 HTTP CONNECT 失败"; return -1;
    }

    // Read byte-by-byte: the proxy may start forwarding the TLS payload
    // immediately after the blank line, and we must not consume it.
    char response[2048] = {0};
    size_t total = 0;
    while (total + 1 < sizeof(response)) {
        ssize_t n = recv(fd, response + total, 1, 0);
        if (n > 0) {
            total += (size_t)n;
            response[total] = '\0';
            if (total >= 4 && (strstr(response, "\r\n\r\n") || strstr(response, "\n\n"))) break;
            continue;
        }
        if (n == 0) { *outError = @"代理在响应前关闭连接"; return -1; }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (kh_wait_fd(fd, POLLIN, deadline) != 0) {
                *outError = @"等待代理响应超时"; return -1;
            }
            continue;
        }
        if (errno == EINTR) continue;
        *outError = @"读取代理响应失败"; return -1;
    }

    int code = 0;
    char *line = strstr(response, "HTTP/");
    if (line) sscanf(line, "HTTP/%*s %d", &code);
    NSString *firstLine = [[NSString stringWithUTF8String:response]
                           componentsSeparatedByString:@"\r\n"].firstObject;
    KHLogDebug(@"HTTP CONNECT 响应: %@", firstLine ?: @"(空)");

    if (code == 0) { *outError = @"代理响应不是有效 HTTP"; return -1; }
    if (code < 200 || code >= 300) {
        if (code == 407)      *outError = @"代理认证失败 (407)";
        else if (code == 403) *outError = @"代理拒绝 CONNECT (403)";
        else                  *outError = [NSString stringWithFormat:@"代理返回 HTTP %d", code];
        return -1;
    }
    return 0;
}

static int kh_handshake(int fd, const struct sockaddr *dst, NSString *hostname,
                         KHRuntimeConfig *cfg, double deadline, NSString **outError) {
    if (cfg.proxyType == KHProxyTypeHTTPS) {
        KHLogThrottled(@"https-tls", 30.0, KHLogLevelWarning, @"net",
            @"HTTPS(TLS) 代理在低级重定向中按普通 HTTP CONNECT 处理；若代理要求 TLS 包装，请改用 SOCKS5 或关闭低级重定向");
    }
    if (cfg.proxyType == KHProxyTypeSOCKS5) {
        return kh_socks5_handshake(fd, dst, hostname, cfg, deadline, outError);
    }
    return kh_http_connect_handshake(fd, dst, hostname, cfg, deadline, outError);
}

#pragma mark - Circuit breaker (stop repeated 4s timeouts from stalling the app)

static volatile double g_breakUntil = 0.0;
static pthread_mutex_t g_breakerLock = PTHREAD_MUTEX_INITIALIZER;
static int g_failStreak = 0;

static void kh_breaker_record(BOOL success) {
    BOOL tripped = NO;
    pthread_mutex_lock(&g_breakerLock);
    if (success) {
        g_failStreak = 0;
        g_breakUntil = 0.0;
    } else if (++g_failStreak >= 3) {
        g_failStreak = 0;
        g_breakUntil = KHMonotonicSeconds() + 8.0;
        tripped = YES;
    }
    pthread_mutex_unlock(&g_breakerLock);
    if (tripped) {
        KHLogWrite(KHLogLevelWarning, @"net",
                    @"连续握手失败 3 次，熔断 8 秒（期间直连放行，避免每个连接都等待超时）");
    }
}

#pragma mark - connect() replacement

static void kh_track_connection(int fd, NSString *target);

/** YES when `address` (a return address) lives in Keyhole.dylib itself. The
 *  embedded Go core (sing-box) calls connect() from code compiled INTO this
 *  dylib; those connections must never be re-hooked. Without this check the
 *  core's own dial to the node server would be sent to 127.0.0.1:10808 (our
 *  own mixed inbound) -> core dials again -> hooked again -> infinite loop.
 *  Each iteration blocks a Go thread in the SOCKS5 handshake, so the Go
 *  runtime keeps spawning OS threads until pthread_create fails and
 *  _cgo_sys_thread_start aborts the process (observed: 1024 threads). */
static int kh_address_in_own_image(void *address) {
    if (!address) return 0;
    Dl_info info;
    if (!dladdr(address, &info) || !info.dli_fbase) return 0;
    static void *ownBase = NULL;
    if (!ownBase) {
        Dl_info self;
        if (dladdr((const void *)&kh_address_in_own_image, &self)) {
            ownBase = self.dli_fbase;
        }
    }
    return ownBase && info.dli_fbase == ownBase;
}

static int kh_connect(int fd, const struct sockaddr *addr, socklen_t length) {
    if (!kh_orig_connect) { errno = EIO; return -1; }

    KHRuntimeConfig *cfg = [KHRuntimeConfig current];
    // Only the master switch gates the cheap checks. TCP redirection is gated
    // separately further down: QUIC blocking must NOT depend on it, otherwise
    // the default-on "阻断 QUIC" switch is a silent no-op for every user who
    // leaves the experimental low-level redirection off (the common case).
    // `kh_address_in_own_image` keeps the embedded Go core's own outbound
    // connects out of the hook (no self-loop through our own SOCKS inbound).
    if (kh_bypass || !cfg.enabled || !addr ||
        kh_address_in_own_image(__builtin_return_address(0))) {
        return kh_orig_connect(fd, addr, length);
    }

    int socketType = 0;
    socklen_t typeLength = sizeof(socketType);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &socketType, &typeLength) != 0) {
        return kh_orig_connect(fd, addr, length);
    }
    int destinationPort = kh_port(addr);

    // QUIC is UDP/443. An HTTP or SOCKS TCP proxy cannot carry it, so refuse
    // the association and let Cronet fall back to TCP/TLS where we can see it.
    // Independent of socketHookEnabled on purpose.
    if (socketType == SOCK_DGRAM) {
        if (cfg.blockQUIC && destinationPort == 443) {
            NSString *endpoint = [NSString stringWithFormat:@"%@:%d",
                                  kh_ip_string(addr) ?: @"?", destinationPort];
            KHLogRecordBlockedQUIC(endpoint);
            KHLogThrottled([NSString stringWithFormat:@"quic-%@", endpoint], 3.0,
                            KHLogLevelInfo, @"net",
                            @"阻断 QUIC UDP/443 → %@", endpoint);
            errno = ECONNREFUSED;
            return -1;
        }
        return kh_orig_connect(fd, addr, length);
    }

    // TCP proxying is the experimental opt-in part. With this off we still
    // block QUIC above, but every TCP connect goes through untouched and is
    // (hopefully) handled by NSURLSession's connectionProxyDictionary.
    if (!cfg.socketHookEnabled || !cfg.proxyValid) {
        return kh_orig_connect(fd, addr, length);
    }

    if (socketType != SOCK_STREAM ||
        (addr->sa_family != AF_INET && addr->sa_family != AF_INET6) ||
        kh_is_loopback(addr)) {
        return kh_orig_connect(fd, addr, length);
    }

    double now = KHMonotonicSeconds();
    if (now < g_breakUntil) {
        KHLogThrottled(@"breaker-open", 3.0, KHLogLevelInfo, @"net",
                        @"熔断中，直连放行（代理连续失败）");
        return kh_orig_connect(fd, addr, length);
    }

    struct sockaddr_storage proxy;
    socklen_t proxyLen = 0;
    if (!kh_resolve_proxy(cfg.host, cfg.port, &proxy, &proxyLen)) {
        return kh_orig_connect(fd, addr, length);
    }
    const struct sockaddr *proxyAddr = (const struct sockaddr *)&proxy;
    // An AF_INET6 socket (the app resolved an IPv6 address for the host) cannot
    // connect to our 127.0.0.1 (AF_INET) proxy: that fails at once with EPERM,
    // so every IPv6-resolved host paid a wasted round trip first. Hand the
    // same socket the v4-mapped form (::ffff:127.0.0.1) instead.
    struct sockaddr_storage proxyMapped;
    if (addr->sa_family == AF_INET6 && proxyAddr->sa_family == AF_INET) {
        struct sockaddr_in6 *m6 = (struct sockaddr_in6 *)&proxyMapped;
        memset(m6, 0, sizeof(*m6));
        m6->sin6_len = sizeof(struct sockaddr_in6);
        m6->sin6_family = AF_INET6;
        m6->sin6_port = ((const struct sockaddr_in *)proxyAddr)->sin_port;
        uint8_t *b = (uint8_t *)&m6->sin6_addr;
        b[10] = 0xff;
        b[11] = 0xff;
        memcpy(b + 12, &((const struct sockaddr_in *)proxyAddr)->sin_addr.s_addr, 4);
        proxyAddr = (const struct sockaddr *)m6;
        proxyLen = sizeof(struct sockaddr_in6);
    }
    if (kh_sockaddr_equal(addr, proxyAddr)) {
        return kh_orig_connect(fd, addr, length);
    }

    NSString *hostname = kh_hostname_for_addr(addr);
    NSString *target = hostname.length
        ? [NSString stringWithFormat:@"%@:%d", hostname, destinationPort]
        : [NSString stringWithFormat:@"%@:%d", kh_ip_string(addr) ?: @"?", destinationPort];

    // Handshakes must never block for the kernel's default TCP timeout
    // (which can be ~75s). If we cannot make the fd non-blocking, bail out
    // to a direct connection rather than stall the caller's network thread.
    int savedFlags = fcntl(fd, F_GETFL, 0);
    BOOL madeNonBlocking = NO;
    if (savedFlags >= 0 && !(savedFlags & O_NONBLOCK)) {
        madeNonBlocking = (fcntl(fd, F_SETFL, savedFlags | O_NONBLOCK) == 0);
    }
    BOOL alreadyNonBlocking = (savedFlags >= 0) && (savedFlags & O_NONBLOCK);
    if (!madeNonBlocking && !alreadyNonBlocking) {
        KHLogThrottled(@"fd-not-nonblocking", 15.0, KHLogLevelWarning, @"net",
                        @"无法将 fd 设为非阻塞，直连放行: %@", target);
        return kh_orig_connect(fd, addr, length);
    }

    double start = KHMonotonicSeconds();
    double deadline = start + kHandshakeTimeout;
    NSString *failure = nil;

    int rc = kh_orig_connect(fd, proxyAddr, proxyLen);
    if (rc != 0 && errno != EINPROGRESS) {
        failure = [NSString stringWithFormat:@"连接代理失败 errno=%d", errno];
    } else {
        if (rc != 0) { // EINPROGRESS -> wait for writability
            if (kh_wait_fd(fd, POLLOUT, deadline) != 0) {
                failure = @"连接代理超时";
            } else {
                int soError = 0;
                socklen_t elen = sizeof(soError);
                if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &elen) != 0 || soError != 0) {
                    failure = [NSString stringWithFormat:@"代理 TCP 连接错误 %d", soError];
                }
            }
        }
        if (!failure) {
            NSString *handshakeError = nil;
            if (kh_handshake(fd, addr, hostname, cfg, deadline, &handshakeError) != 0) {
                failure = handshakeError ?: @"代理握手失败";
            }
        }
    }

    if (madeNonBlocking) fcntl(fd, F_SETFL, savedFlags);
    double elapsedMs = (KHMonotonicSeconds() - start) * 1000.0;

    if (failure) {
        KHLogRecordConnection(target, YES, NO, elapsedMs, failure);
        KHLogThrottled([NSString stringWithFormat:@"fail-%@", target], 5.0,
                        KHLogLevelWarning, @"net",
                        @"代理失败 %@ → %@ (%.0fms)", target, failure, elapsedMs);
        kh_breaker_record(NO);
        errno = ECONNREFUSED;
        return -1;
    }

    // An IP with no hostname means the caller resolved DNS somewhere we did
    // not observe. The image that called connect() tells us which resolver to
    // look at next (and its IPs can be compared against DNS-poisoning pools).
    NSString *callerNote = hostname.length ? @"" :
        [NSString stringWithFormat:@", 调用方=%@", kh_caller_image(__builtin_return_address(0))];
    kh_track_connection(fd, target);
    KHLogRecordConnection(target, YES, YES, elapsedMs, nil);
    KHLogThrottled([NSString stringWithFormat:@"ok-%@", hostname.length ? hostname : target], 5.0,
                    KHLogLevelInfo, @"net",
                    @"已代理 %@ 经 %@:%ld (%@, %.0fms%@)", target, cfg.host, (long)cfg.port,
                    hostname.length ? @"域名" : @"IP", elapsedMs, callerNote);
    KHLogDebug(@"connect ok fd=%d %@ %.1fms", fd, target, elapsedMs);
    kh_breaker_record(YES);
    return 0; // caller believes it is connected to the original destination
}

#pragma mark - Per-connection stats (lifetime + bytes)

/* Video quality depends on how much a proxied connection actually moves and
 * how long it lives. Remember each fd we proxied, then read the kernel's
 * per-connection counters (TCP_CONNECTION_INFO) at close(): a healthy stream
 * shows a long lifetime with megabytes received; a connection that dies after
 * a few hundred ms with almost no data means the far end (or TLS) rejected us. */
typedef struct kh_conn_stat {
    int inUse;
    double start;
    char host[200];
    int logged2;      /* "at 2 s" sample already printed */
    int logged6;      /* "at 6 s" sample already printed */
} kh_conn_stat;
static kh_conn_stat g_connStats[1024];
static pthread_mutex_t g_connStatsLock = PTHREAD_MUTEX_INITIALIZER;

static unsigned long long kh_conn_rx_bytes(int fd, unsigned int *outState) {
    unsigned long long rx = 0;
#ifdef TCP_CONNECTION_INFO
    struct tcp_connection_info info;
    socklen_t ilen = sizeof(info);
    memset(&info, 0, sizeof(info));
    if (getsockopt(fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &ilen) == 0) {
        rx = info.tcpi_rxbytes;
        if (outState) *outState = info.tcpi_state;
    }
#else
    if (outState) *outState = 0;
#endif
    return rx;
}

/* close() is often reached via close$NOCANCEL or abandoned fds, so "at close"
 * never fired on YouTube. Sample instead: 2 s and 6 s after a proxied connect
 * succeeds, read the kernel's byte counter for that fd. A stream that works
 * shows kilobytes within 2 s; a connection that dies or stalls shows ~0. */
static void kh_connstats_tick(void) {
    double now = KHMonotonicSeconds();
    for (int fd = 0; fd < 1024; fd++) {
        int inUse = 0, logged2 = 0, logged6 = 0;
        double start = 0;
        char host[200] = {0};
        pthread_mutex_lock(&g_connStatsLock);
        if (g_connStats[fd].inUse) {
            inUse = 1;
            start = g_connStats[fd].start;
            logged2 = g_connStats[fd].logged2;
            logged6 = g_connStats[fd].logged6;
            memcpy(host, g_connStats[fd].host, sizeof(host));
        }
        pthread_mutex_unlock(&g_connStatsLock);
        if (!inUse) continue;
        double elapsed = now - start;
        if (elapsed > 12.0) {
            pthread_mutex_lock(&g_connStatsLock);
            g_connStats[fd].inUse = 0;
            pthread_mutex_unlock(&g_connStatsLock);
            continue;
        }
        if (logged6) continue;
        BOOL sample2 = (elapsed >= 2.0 && !logged2);
        BOOL sample6 = (elapsed >= 6.0 && !logged6);
        if (!sample2 && !sample6) continue;
        unsigned int state = 0;
        unsigned long long rx = kh_conn_rx_bytes(fd, &state);
        double kbps = elapsed > 0.1 ? ((double)rx / 1024.0) / elapsed : 0.0;
        // NOTE: host is a C string; %@ with a char* would send ObjC messages to
        // the raw bytes (UB — it crashed the app on the next table layout).
        NSString *hostString = [NSString stringWithUTF8String:host] ?: @"?";
        KHLogThrottled([NSString stringWithFormat:@"connsample-%@-%d", hostString, sample2 ? 2 : 6], 3.0,
                        KHLogLevelInfo, @"net",
                        @"连接采样 %@ 存活 %.1fs 收 %lluKB (%.0f KB/s) state=%u",
                        hostString, elapsed, rx / 1024, kbps, state);
        pthread_mutex_lock(&g_connStatsLock);
        if (sample2) g_connStats[fd].logged2 = 1;
        if (sample6) g_connStats[fd].logged6 = 1;
        pthread_mutex_unlock(&g_connStatsLock);
    }
}

/* ARC: a dispatch_source_t held only in a local variable is released (and
 * the timer cancelled) as soon as the block returns, so it must live in a
 * static. The first build of this sampler never fired for exactly that
 * reason. */
static dispatch_source_t gConnStatsTimer = NULL;

static void kh_connstats_timer_start(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_queue_t q = dispatch_queue_create("com.sociart.keyhole.connstats",
                                                   DISPATCH_QUEUE_SERIAL);
        gConnStatsTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        if (!gConnStatsTimer) return;
        dispatch_source_set_timer(gConnStatsTimer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                                   NSEC_PER_SEC, NSEC_PER_SEC / 2);
        dispatch_source_set_event_handler(gConnStatsTimer, ^{
            @autoreleasepool { kh_connstats_tick(); }
        });
        dispatch_resume(gConnStatsTimer);
    });
}

static void kh_track_connection(int fd, NSString *target) {
    if (fd < 0 || fd >= 1024) return;
    pthread_mutex_lock(&g_connStatsLock);
    g_connStats[fd].inUse = 1;
    g_connStats[fd].start = KHMonotonicSeconds();
    g_connStats[fd].logged2 = 0;
    g_connStats[fd].logged6 = 0;
    snprintf(g_connStats[fd].host, sizeof(g_connStats[fd].host), "%s",
             (target ?: @"?").UTF8String ?: "?");
    pthread_mutex_unlock(&g_connStatsLock);
    kh_connstats_timer_start();
}

static int (*kh_orig_close)(int);

static int kh_close(int fd) {
    if (fd >= 0 && fd < 1024) {
        kh_conn_stat snapshot;
        BOOL have = NO;
        pthread_mutex_lock(&g_connStatsLock);
        if (g_connStats[fd].inUse) {
            snapshot = g_connStats[fd];
            g_connStats[fd].inUse = 0;
            have = YES;
        }
        pthread_mutex_unlock(&g_connStatsLock);
        if (have) {
            double elapsed = KHMonotonicSeconds() - snapshot.start;
            unsigned long long rx = 0, tx = 0, retrans = 0;
#ifdef TCP_CONNECTION_INFO
            struct tcp_connection_info info;
            socklen_t ilen = sizeof(info);
            memset(&info, 0, sizeof(info));
            if (getsockopt(fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &ilen) == 0) {
                rx = info.tcpi_rxbytes;
                tx = info.tcpi_txbytes;
                retrans = info.tcpi_txretransmitbytes;
            }
#endif
            double kbps = elapsed > 0.05 ? ((double)rx / 1024.0) / elapsed : 0.0;
            KHLogThrottled([NSString stringWithFormat:@"connend-%@", snapshot.host], 3.0,
                            KHLogLevelInfo, @"net",
                            @"连接结束 %@ 存活 %.1fs 收 %lluKB 发 %lluKB 重传 %lluKB (%.0f KB/s)",
                            [NSString stringWithUTF8String:snapshot.host],
                            elapsed, rx / 1024, tx / 1024, retrans / 1024, kbps);
        }
    }
    if (!kh_orig_close) return -1;
    return kh_orig_close(fd);
}

#pragma mark - connectx() observation

/** Network.framework (nw_connection) opens TCP with connectx() instead of
 *  connect(), so the connect() hook above never sees that traffic. Log every
 *  call (destination, socket type, flags) and pass it straight through: this
 *  build only answers "does anything in this app use connectx at all".
 *  Once that is known, the same proxy handshake as connect() can be applied. */
static int kh_connectx(int fd, const kh_connectx_endpoints_t *endpoints,
                        uint32_t associd, unsigned int flags,
                        const struct iovec *iov, unsigned int iovcnt,
                        size_t *len, uint32_t *connid) {
    if (!kh_orig_connectx) { errno = ENOSYS; return -1; }

    if (endpoints && endpoints->sae_dstaddr) {
        const struct sockaddr *dst = endpoints->sae_dstaddr;
        if (dst->sa_family == AF_INET || dst->sa_family == AF_INET6) {
            NSString *target = [NSString stringWithFormat:@"%@:%d",
                                kh_ip_string(dst) ?: @"?", kh_port(dst)];
            KHLogThrottled([NSString stringWithFormat:@"connectx-%@", target], 5.0,
                            KHLogLevelInfo, @"net",
                            @"connectx → %@ (fd=%d iov=%u flags=0x%x associd=%u)",
                            target, fd, iovcnt, flags, associd);
        }
    }
    return kh_orig_connectx(fd, endpoints, associd, flags, iov, iovcnt, len, connid);
}

#pragma mark - Latency probe (full proxy handshake, not just TCP connect)

void KHMeasureProxyLatency(KHProxyProfile *profile,
                            void (^completion)(NSInteger, BOOL, NSString * _Nullable)) {
    if (!completion) return;
    if (![profile isValid]) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(-1, NO, @"配置不完整"); });
        return;
    }
    // Never let the probe touch the mutable profile owned by the main thread.
    KHProxyProfile *p = [KHProxyProfile profileWithDictionary:[profile dictionaryValue]];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            double start = KHMonotonicSeconds();
            double deadline = start + kProbeTimeout;
            NSString *failure = nil;
            NSInteger resultMs = -1;
            NSString *detail = nil;

            NSString *host = [p.host stringByTrimmingCharactersInSet:
                              [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            struct sockaddr_storage proxy;
            socklen_t proxyLen = 0;
            if (!kh_orig_connect) {
                failure = @"connect hook 未就绪";
            } else if (!kh_resolve_host(host, p.port, &proxy, &proxyLen)) {
                failure = @"无法解析代理地址";
            } else {
                struct sockaddr_in target;
                memset(&target, 0, sizeof(target));
                target.sin_family = AF_INET;
                target.sin_port = htons(443);
                target.sin_addr.s_addr = 0;

                int fd = socket(((const struct sockaddr *)&proxy)->sa_family, SOCK_STREAM, 0);
                if (fd < 0) {
                    failure = @"无法创建 socket";
                } else {
                    int flags = fcntl(fd, F_GETFL, 0);
                    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

                    int saved = kh_bypass;
                    kh_bypass = 1;
                    int rc = kh_orig_connect(fd, (const struct sockaddr *)&proxy, proxyLen);
                    kh_bypass = saved;

                    if (rc != 0 && errno != EINPROGRESS) {
                        failure = [NSString stringWithFormat:@"连接代理失败 errno=%d", errno];
                    } else {
                        if (rc != 0) {
                            if (kh_wait_fd(fd, POLLOUT, deadline) != 0) {
                                failure = @"连接代理超时";
                            } else {
                                int soError = 0;
                                socklen_t elen = sizeof(soError);
                                if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &elen) != 0 ||
                                    soError != 0) {
                                    failure = [NSString stringWithFormat:@"代理 TCP 错误 %d", soError];
                                }
                            }
                        }
                        if (!failure) {
                            NSString *handshakeError = nil;
                            KHRuntimeConfig *cfg = [KHRuntimeConfig testConfigWithProfile:p];
                            if (kh_handshake(fd, (const struct sockaddr *)&target,
                                              kProbeHostname, cfg, deadline, &handshakeError) == 0) {
                                resultMs = (NSInteger)((KHMonotonicSeconds() - start) * 1000.0);
                                if (resultMs < 1) resultMs = 1;
                                detail = @"完整代理握手成功";
                            } else {
                                failure = handshakeError ?: @"代理握手失败";
                            }
                        }
                    }
                    close(fd);
                }
            }

            if (failure) {
                KHLogWrite(KHLogLevelWarning, @"ping", @"%@ %@:%ld → %@",
                            p.typeName, host, (long)p.port, failure);
                detail = failure;
                resultMs = -1;
            } else {
                KHLogWrite(KHLogLevelInfo, @"ping", @"%@ %@:%ld → %ld ms",
                            p.typeName, host, (long)p.port, (long)resultMs);
            }

            NSInteger ms = resultMs;
            BOOL reachable = (failure == nil);
            NSString *info = detail;
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(ms, reachable, info);
            });
        }
    });
}

#pragma mark - KHSocketHook

@implementation KHSocketHook

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        struct rebinding rebindings[] = {
            { "connect",     (void *)kh_connect,     (void **)&kh_orig_connect },
            { "getaddrinfo", (void *)kh_getaddrinfo, (void **)&kh_orig_getaddrinfo },
            { "connectx",    (void *)kh_connectx,    (void **)&kh_orig_connectx },
            { "DNSServiceGetAddrInfo", (void *)kh_DNSServiceGetAddrInfo,
              (void **)&kh_orig_DNSServiceGetAddrInfo },
            { "close", (void *)kh_close, (void **)&kh_orig_close },
        };
        kh_rebind_symbols(rebindings, sizeof(rebindings) / sizeof(rebindings[0]));

        // Fallbacks for the (unlikely) case no image had a lazy binding for
        // these symbols: dlsym returns the real implementation, bypassing
        // the symbol stub entirely.
        if (!kh_orig_connect) {
            kh_orig_connect = (int (*)(int, const struct sockaddr *, socklen_t))
                dlsym(RTLD_DEFAULT, "connect");
        }
        if (!kh_orig_getaddrinfo) {
            kh_orig_getaddrinfo = (int (*)(const char *, const char *,
                                            const struct addrinfo *, struct addrinfo **))
                dlsym(RTLD_DEFAULT, "getaddrinfo");
        }
        if (!kh_orig_connectx) {
            kh_orig_connectx = (int (*)(int, const kh_connectx_endpoints_t *,
                                         uint32_t, unsigned int,
                                         const struct iovec *, unsigned int,
                                         size_t *, uint32_t *))
                dlsym(RTLD_DEFAULT, "connectx");
        }
        if (!kh_orig_DNSServiceGetAddrInfo) {
            kh_orig_DNSServiceGetAddrInfo = (kh_dnsgetaddrinfo_fn)
                dlsym(RTLD_DEFAULT, "DNSServiceGetAddrInfo");
        }
        if (!kh_orig_close) {
            kh_orig_close = (int (*)(int))dlsym(RTLD_DEFAULT, "close");
        }
        KHLogWrite(KHLogLevelInfo, @"hook",
                    @"socket hook installed (connect=%@ getaddrinfo=%@ connectx=%@ dnsget=%@) | TCP 代理需开启「低级重定向」；QUIC 阻断随总开关独立生效",
                    kh_orig_connect ? @"OK" : @"MISSING",
                    kh_orig_getaddrinfo ? @"OK" : @"MISSING",
                    kh_orig_connectx ? @"OK" : @"MISSING",
                    kh_orig_DNSServiceGetAddrInfo ? @"OK" : @"MISSING");
    });
}

@end
