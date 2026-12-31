<p align="center"><img src="docs/icon/icon-light.png" width="128" alt="Keyhole"></p>

<h1 align="center">Keyhole</h1>

**一个把 dylib 注入进其它 App 的独立 iOS App。** 在 Apps 里选一个 App，导入并勾选 dylib，点 Inject：内核读写通道进入目标 App 进程、放一小段 engine 进去，再在 App 里把 dylib `dlopen` 起来。

它是 [34306/jinsb](https://github.com/34306/jinsb) 的精简 fork，只保留「往 App 里注入」这一件事（内置 tweak、源、JS tweak 全删了）。

[English](README.md)

## 要求

- **只支持 iOS 27.0 – 27.2.1**；其它系统打开直接全屏遮罩提示不支持。
- 内核读写原语支持的设备（同样范围）。

## 用法

1. **Log** 页 → **Inject**（内核读写 + SpringBoard 通道）。
2. **Apps** 页 → 选一个 App。
3. **Dylibs** → **导入 dylib…**（文件选择器）→ 勾选要注入的 dylib。
4. **Inject** → dylib 被拷进该 App 的 `tmp/` 并在其进程里加载，直到 App 关闭。

## 状态

开发中：

- 拷贝 + `dlopen` 已经接好，但注入没和 App 同 Team 签名的 dylib 还需要 AMFI / 代码签名绕过（还没做）；
- 还没有真机验证。

## 构建

GitHub Actions（`.github/workflows/injector.yml`，macOS runner）出 **未签名 arm64e IPA**（`DylibInjector-unsigned.ipa`），自己签（SideStore / Sideloadly 等）。

本机：

    TEAM=<team id> BID=com.sociart.keyhole ./build.sh

## 目录

| 路径 | 内容 |
|---|---|
| `injector/inject/` | App 主体（Xcode 工程 `injector/inject.xcodeproj`，scheme `inject`） |
| `injector/inject/AppEngine/` | 每个 App 一份的 engine 拷贝（由 `tools/make_app_engine.py` 生成） |
| `injector/inject/DylibStore.*` | `Documents/Dylibs` 里的 dylib 与按 App 的选择 |
| `injector/inject/DylibLoad.m` | 在目标 App 里 `dlopen` |
| `injector/inject/terminus/` | 内核读写（Terminus） |

## 分支

- **`injector`（默认）** — 这个 App。
- `main` — Keyhole 单 App 代理插件（dylib）。

## 许可

注入器是上游项目（上方链接）的 fork，基于 Terminus（GPL-3.0），许可文本在 `injector/inject/terminus/`。
