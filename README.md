# Keyhole

**Per-app proxy plugin for iOS.** A single injected dylib that combines the [PerAppProxy](https://github.com/Keminls/PerAppProxy) hook layer with an embedded [sing-box](https://github.com/SagerNet/sing-box) core and its Clash API — subscriptions, latency tests and node switching, all inside the host app's process. No VPN entitlement, no system tunnel.

[中文说明](README.zh-CN.md) · [Design notes](docs/DESIGN.md)

## How it works

```
Host app
  │  NSURLSession / raw connect()
  ▼
Keyhole hook layer (fishhook connect/getaddrinfo + NSURLSession swizzle)
  │  proxy = 127.0.0.1:10808 (mixed inbound)
  ▼
Embedded sing-box core (gomobile bridge, same process)
  │  selector "proxy" → node from the subscription
  ▼
Node server → internet
```

The Clash API (`127.0.0.1:9090`) is what the panel talks to for node
switching (`PUT /proxies/proxy`) and latency tests
(`GET /proxies/{name}/delay`).

## Layout

| Path | What |
|------|------|
| `src/` | Objective-C hook layer, settings, panel (`Keyhole.dylib`) |
| `src/KHCore.*` | Core lifecycle, subscription import, Clash API client |
| `mobile/` | Go bridge: `ParseSubscription`, `BuildConfig`, `Start`, `Stop` |
| `Makefile` | `make core` (gomobile xcframework) + `make package` (dylib) |
| `.github/workflows/build.yml` | macOS CI: build core + dylib, upload artifacts |

## Build

CI (GitHub Actions, `macos-15` runner) does everything:

1. installs Go + `gomobile@v0.1.12` (SagerNet fork)
2. `make core` → `build/Keyholecore.xcframework`
3. `make package` → `build/Keyhole.dylib` + `.zip` + `VERSION.txt`

To build locally on a Mac:

```bash
go install github.com/sagernet/gomobile/cmd/gomobile@v0.1.12
go install github.com/sagernet/gomobile/cmd/gobind@v0.1.12
gomobile init
make core
make package          # WITH_CORE=0 for hook layer only
```

## Install

- **LiveContainer (TweakLoader)**: import the (decrypted) IPA, add
  `Keyhole.dylib` as a tweak. Verified path for PerAppProxy on iOS 27.
- **TrollFools / dylib injectors**: import `Keyhole.dylib` and select the app.

## Panel

Two-finger long press opens the panel. The **内置核心 (Core)** section:

| Row | Action |
|-----|--------|
| 内置核心 (sing-box) | Enable the core. It starts `mixed` inbound on `127.0.0.1:10808` |
| 订阅地址 | Enter the subscription URL (Clash YAML or base64 URI list) |
| 更新订阅 | Download + parse nodes, restart the core with the new list |
| 节点 | Node list: tap to switch, 测速 runs per-node delay tests |

When the core is running, the manual profile (proxy type / host / port) is
ignored: the runtime snapshot points at the loopback inbound.

## Limitations

- `WKWebView`, `SFSafariViewController` and `AVPlayer` run in separate
  processes and are not reached by the hooks.
- UDP/443 (QUIC) is not tunnelled; use the existing **阻断 QUIC** switch to
  force TCP fallback.
- No TUN: only traffic that goes through this process is proxied.
- If the host app already embeds its own sing-box (libbox), two Go runtimes in
  one process can conflict — not supported yet.
- The core lives and dies with the process; nodes and selection are persisted
  in NSUserDefaults (namespaced by bundle id).

## Status

Hook layer, core bridge, panel and CI build are in place. On-device
verification of the embedded core (start → subscription → delay → switch) is
pending.

## License

MIT for Keyhole code. The embedded core links sing-box, which is GPL-3.0 —
binaries embedding libbox must comply with GPL-3.0. See [LICENSE](LICENSE).
