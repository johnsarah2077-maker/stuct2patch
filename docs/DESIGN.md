# Keyhole — design notes

## Goal

A single injected dylib that gives one host app a full proxy client:
subscription import, node list, latency test, node switching — inside the
app's own process, with no VPN entitlement.

## Pieces

| Piece | Source | Role |
|-------|--------|------|
| Hook layer | PerAppProxy (MIT), renamed `PPP` → `KH` | `fishhook` connect/getaddrinfo, `NSURLSessionConfiguration` swizzle, two-finger long-press panel, QUIC block, video relay |
| Core | sing-box v1.13.7 via gomobile | `mixed` inbound on 127.0.0.1:10808, selector outbound, Clash API on 127.0.0.1:9090 |
| Bridge | `mobile/` (Go) | `ParseSubscription`, `BuildConfig`, `Start`, `Stop` |
| Glue | `src/KHCore.*` | lifecycle, subscription import (bypassing our own hooks), Clash API client |

## Why a custom gomobile bridge instead of prebuilt libbox

libbox's `PlatformInterface` in 1.13 has 15 methods and in 1.14 grew past 30
(`OpenTun`, interface monitors, shell sessions, bridges...). All of it exists
for the Network Extension tunnel case, which Keyhole does not use.

sing-box's `box.New` works with **no** platform interface registered
(`box.go` guards every platform call with `if platformInterface != nil`), so
the bridge can build a box straight from config JSON:

```go
ctx = box.Context(ctx, include.InboundRegistry(), include.OutboundRegistry(),
    include.EndpointRegistry(), include.DNSTransportRegistry(), include.ServiceRegistry())
opts := json.UnmarshalExtendedContext[option.Options](ctx, []byte(configJSON))
inst, err := box.New(box.Options{Context: ctx, Options: opts})
err = inst.Start()
```

That removes the whole PlatformInterface surface and lets the Go side own the
subscription parsing (YAML / base64 URIs), which would be painful in ObjC.

Build tags: `with_quic,with_utls,with_wireguard,with_clash_api`.
Go: 1.24.7, gomobile: `github.com/sagernet/gomobile@v0.1.12` (SagerNet fork
with xcframework support).

## Core as a "special profile"

`KHRuntimeConfig` already feeds two consumers: the `connectionProxyDictionary`
and the socket hook. Instead of adding a second path, core mode swaps the
*effective profile* at publish time:

```
settings.coreEnabled && core.running  →  SOCKS5 127.0.0.1:10808 (no auth)
```

Everything downstream (proxy dictionary, socket hook, latency probe) keeps
working unchanged. `KHRuntimeConfig.coreActive` exposes which mode is active.

`KHSettings` gains four keys (all namespaced by the existing `KH.<bundleid>.`
prefix): `coreEnabled`, `coreSubscriptionURL`, `coreNodesJSON`,
`coreSelected`.

## Subscription import without a proxy chicken-and-egg

Import needs a direct connection, but the NSURLSession swizzle injects the
proxy dictionary into every configuration. `KHProxyEngineBypassBegin/End`
maintains an atomic depth counter: while > 0 the factories, the
`connectionProxyDictionary` getter/setter and
`CFNetworkCopySystemProxySettings` pass through untouched. The Clash API
client uses the same bypass.

## Clash API usage

| Operation | Request |
|-----------|---------|
| Switch node | `PUT /proxies/proxy` body `{"name": "<node>"}` |
| Delay test | `GET /proxies/<node>/delay?timeout=5000&url=http://www.gstatic.com/generate_204` |
| Auth | `Authorization: Bearer <secret>` (random per launch) |

The selector outbound is tagged `proxy`, so the route's `final: proxy` sends
all non-private traffic through the selected node.

## Generated config

```json
{
  "log": {"level": "warn"},
  "inbounds": [{"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 10808}],
  "outbounds": [
    {"type": "selector", "tag": "proxy", "outbounds": ["<node names>"], "default": "<selected>"},
    "<node outbounds, tag = node name>",
    {"type": "direct", "tag": "direct"}
  ],
  "route": {"final": "proxy", "auto_detect_interface": false,
            "rules": [{"ip_is_private": true, "outbound": "direct"}]},
  "experimental": {"clash_api": {"external_controller": "127.0.0.1:9090",
                                  "secret": "<random>", "default_mode": "Rule"}}
}
```

## Supported subscription formats

- Clash / mihomo YAML (`proxies:`) — ss, vmess, vless, trojan, hysteria,
  hysteria2, tuic, socks5, http
- base64 URI list or plain URI list — `ss://`, `vmess://`, `vless://`,
  `trojan://`, `hysteria2://` (`hy2://`), `tuic://`

## Known limits / next steps

- No TUN. Only this process's traffic.
- WKWebView / AVPlayer / SFSafariViewController live in other processes.
- QUIC is not tunnelled — rely on the existing QUIC block switch.
- If the host app also embeds libbox, two Go runtimes in one process may
  conflict. Mitigation ideas: `-Wl,-exported_symbols_list` to hide Go symbols,
  or check for existing libbox at runtime.
- Ports are fixed (10808 / 9090); make them configurable / probe a free port
  if the host app binds those.
- On-device verification pending.
