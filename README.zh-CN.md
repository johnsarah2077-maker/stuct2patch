# Keyhole

**iOS 单 App 代理插件**：把 [PerAppProxy](https://github.com/Keminls/PerAppProxy) 注入层、内嵌的 [sing-box](https://github.com/SagerNet/sing-box) 核心以及 Clash API 打成一个注入用 dylib——订阅、延迟测试、切节点都在宿主 App 的进程里完成，不需要 VPN entitlement，也不开系统隧道。

[English](README.md) · [设计说明](docs/DESIGN.md)

## 工作原理

```
宿主 App
  │  NSURLSession / 原生 connect()
  ▼
Keyhole hook 层（fishhook connect/getaddrinfo + NSURLSession swizzle）
  │  代理指向 127.0.0.1:10808（mixed 入口）
  ▼
内嵌 sing-box 核心（gomobile 桥，同进程）
  │  selector「proxy」→ 订阅里的某个节点
  ▼
节点服务器 → 外网
```

Clash API（`127.0.0.1:9090`）给面板用：切节点 `PUT /proxies/proxy`，
延迟测试 `GET /proxies/{name}/delay`。

## 目录结构

| 路径 | 内容 |
|------|------|
| `src/` | Objective-C 注入层、设置、面板（产出 `Keyhole.dylib`） |
| `src/KHCore.*` | 核心生命周期、订阅导入、Clash API 客户端 |
| `mobile/` | Go 桥：`ParseSubscription`、`BuildConfig`、`Start`、`Stop` |
| `Makefile` | `make core`（gomobile xcframework）+ `make package`（dylib） |
| `.github/workflows/build.yml` | macOS CI：编核心 + dylib，上传 artifact |

## 构建

CI（GitHub Actions，`macos-15` runner）全流程：

1. 装 Go + `gomobile@v0.1.12`（SagerNet fork）
2. `make core` → `build/Keyholecore.xcframework`
3. `make package` → `build/Keyhole.dylib` + `.zip` + `VERSION.txt`

本机（Mac）手动构建：

```bash
go install github.com/sagernet/gomobile/cmd/gomobile@v0.1.12
go install github.com/sagernet/gomobile/cmd/gobind@v0.1.12
gomobile init
make core
make package          # WITH_CORE=0 只编 hook 层，不嵌核心
```

## 安装

- **LiveContainer（TweakLoader）**：导入（已解密的）IPA，把 `Keyhole.dylib` 作为 tweak 加入。PerAppProxy 在 iOS 27 上验证过这条路。
- **TrollFools / dylib 注入器**：导入 `Keyhole.dylib` 后选择目标 App。

## 面板

双指长按呼出面板。「内置核心」一栏：

| 行 | 作用 |
|----|------|
| 内置核心 (sing-box) | 打开后核心在本机 `127.0.0.1:10808` 起 mixed 入口 |
| 订阅地址 | 填订阅链接（Clash YAML 或 base64 节点串） |
| 更新订阅 | 下载并解析节点，用新节点重启核心 |
| 节点 | 节点列表：点按切换，「测速」逐个测延迟 |

核心运行时，上方的「代理类型 / 连接信息」手动配置不生效——运行时快照直接指向本机回环入口。

## 已知限制

- `WKWebView`、`SFSafariViewController`、`AVPlayer` 在独立进程里，hook 不到。
- UDP/443（QUIC）不走代理；用现有的「阻断 QUIC」开关强制回落 TCP。
- 没有 TUN：只代理经过本进程的流量。
- 宿主 App 自身已内嵌 sing-box（libbox）时，同进程两份 Go 运行时可能冲突——暂不支持。
- 核心随进程存活；节点与选中项存在 NSUserDefaults（按 bundle id 加前缀隔离）。

## 状态

hook 层、核心桥、面板与 CI 构建已就位；内嵌核心的真机验证（启动 → 订阅 → 延迟 → 切换）待做。

## 许可

Keyhole 代码为 MIT。内嵌核心链接 sing-box（GPL-3.0），分发内嵌 libbox 的二进制需遵守 GPL-3.0。详见 [LICENSE](LICENSE)。
