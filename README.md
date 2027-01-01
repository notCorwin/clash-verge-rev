# Clash Verge for macOS

Clash Verge 的 macOS 原生重写版：界面完全由 **SwiftUI + AppKit** 构建，使用 Swift Concurrency、Swift Charts、CoreImage、Security（钥匙串）、ServiceManagement、NetworkExtension、SystemExtensions、JavaScriptCore 等 Apple 系统框架。项目不再包含 Tauri、React、HTML/CSS/TypeScript 前端，也不使用 `WKWebView` / `WebKit`，且没有任何第三方 Swift Package 依赖。

mihomo 内核以当前用户的本地子进程方式运行（Sidecar），应用通过回环 HTTP / WebSocket 控制器管理它。TUN 模式由内置的 **macOS 网络扩展**（`NETransparentProxyProvider` 系统扩展）实现：不再需要 root 辅助服务，也不再让 mihomo 创建 `utun` 设备。数据目录与旧版 Clash Verge 保持一致，已有的配置、订阅和规则可以直接继续使用。

## 功能

- **主页**：当前配置与订阅用量、当前节点、系统代理 / TUN 开关、代理模式、实时流量图表（下载 / 上传）、活动连接与内存、自定义网站测试速测、公网 IP 信息、内核与系统信息、卡片显示设置。
- **代理**：按代理组浏览节点、在 Selector 组中切换节点、单个 / 整组 / 全部延迟测试、延迟排序与筛选、代理提供者更新与健康检查。
- **配置**：订阅链接导入、本地 YAML 导入、创建本地配置、启用 / 更新 / 全部更新、通过代理更新、用量与到期信息、二维码分享、排序、删除确认。
- **配置编辑**：内置编辑器用于订阅 YAML、扩展配置（Merge）、扩展脚本（JavaScript，由独立辅助进程中的 JavaScriptCore 执行，带 5 秒超时）、规则 / 代理 / 代理组序列覆盖，以及全局 Merge / Script；并支持查看运行时配置。
- **连接**：实时连接列表、搜索、排序、暂停刷新、单条 / 全部关闭（带确认）、连接详情（规则、链路、进程、目标等）。
- **规则**：规则搜索、按类型 / 策略筛选、规则提供者列表与更新。
- **日志**：应用日志与内核日志、级别过滤、搜索、新旧排序、清空、打开日志目录。
- **测试**：内置 Netflix / YouTube / Disney+ / ChatGPT / Claude / Gemini / Spotify / TikTok / Bilibili / Bahamut / Prime Video / Muse 解锁检测与自定义 URL 测试。
- **设置**：系统代理与 TUN（macOS 网络扩展）、开机启动、静默启动、Clash 运行时开关（局域网、DNS 覆写、IPv6、统一延迟、日志级别）、端口、外部控制器、Web UI（内置三个默认面板）、GeoData 更新、网络接口、隧道、主题强调色、布局、延迟测试参数、备份（本地 zip 与 WebDAV）、诊断导出、更新检查、菜单栏常驻、搜索。
- **菜单栏与深链**：菜单栏图标显示状态 / 可选实时网速，快速切换模式、配置、系统代理 / TUN、停止 / 重启内核；支持 `clash://`、`clash-verge://` 订阅链接（保留订阅 URL 自带的 `&` 参数并支持二次编码）与 YAML 文件打开。
- **多语言**：复用原项目的 15 套界面翻译资源，新增文案提供中文与英文，其余语言回退到英文。

## 环境要求

- macOS 13 Ventura 或更新版本（Apple Silicon 或 Intel，按当前主机架构构建）
- Swift 6.1 工具链（Xcode 或 Command Line Tools 均可，`swift build` 不需要完整 Xcode 工程）
- 可选的 mihomo 内核可执行文件
- 启用 TUN 模式需要带 Network Extension 权限的签名构建（见下文“TUN 模式与网络扩展”）

> 仅安装 Command Line Tools 时系统不提供 `XCTest` 模块，裸 `swift test` 会失败；`make test` / `./scripts/run-tests.sh` 会自动检测并在临时 SwiftPM 包中用内置的兼容测试宿主运行同一套测试。安装 Xcode 或完整 Swift 工具链后则直接走 `swift test`。

## 准备内核

本仓库不内置 mihomo 二进制，应用会按以下顺序查找内核：

1. 环境变量 `CLASH_VERGE_CORE`
2. 应用包内可执行文件同目录的 `verge-mihomo` / `mihomo`，或 `Contents/Resources/` 下的同名文件
3. 应用数据目录下的 `cores/mihomo`（设置页“选择内核文件”会以原子替换方式复制并赋予可执行权限，优先于已下载版本）
4. `~/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev-cores/` 中对应版本的已下载内核
5. Homebrew / PATH / 仓库开发目录中的 `mihomo`

推荐直接安装：

```shell
brew install mihomo
```

或者在打包时把内核嵌入应用包：

```shell
MIHOMO_BINARY=/path/to/mihomo make app
```

也可以把可执行文件放到 `Resources/verge-mihomo` 或 `bin/verge-mihomo` 后执行 `make app`（这些路径已加入 `.gitignore`）。

## 构建与运行

```shell
make build         # 构建应用、网络扩展与脚本辅助进程（Debug）
make test          # 运行全部核心单元测试（自动适配 CLT / Xcode）
make run           # 使用独立 .dev 数据目录启动应用
make app           # 生成 build/ClashVerge.app（release，默认 ad-hoc 签名并通过 codesign --verify）
open build/ClashVerge.app
```

等价的 Swift 命令：

```shell
swift build
swift build --product ClashVergeNetworkExtension
swift build --product ClashVergeScriptRunner
./scripts/run-tests.sh
swift build -c release --product ClashVerge
swift build -c release --product ClashVergeNetworkExtension
./scripts/build-app.sh release
```

`make run` / 裸二进制运行使用独立的开发数据目录（`io.github.clash-verge-rev.clash-verge-rev.dev`）；正式 `.app` 使用原版目录 `~/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev`。

`build-app.sh` 会把网络扩展作为系统扩展嵌入
`Contents/Library/SystemExtensions/io.github.clash-verge-rev.clash-verge-rev.network-extension.systemextension`，把脚本辅助进程嵌入 `Contents/MacOS/`，把 SwiftPM 资源包放入 `Contents/Resources/`，先签名嵌套可执行文件与系统扩展再签名应用本身，并执行 `codesign --verify --deep --strict`。

### 签名与公证

默认 `make app` 使用 ad-hoc 签名，应用可以在本机启动、系统代理与其它功能可用，但 macOS 不允许未授权受限权限的构建激活网络扩展：

- **TUN 模式需要签名构建**。在 Apple Developer 后台为以下两个 Bundle ID 开启 **Network Extensions** 能力，并生成包含对应权限的 provisioning profile：
  - `io.github.clash-verge-rev.clash-verge-rev`（主应用）
  - `io.github.clash-verge-rev.clash-verge-rev.network-extension`（网络扩展，系统扩展使用 `app-proxy-provider-systemextension`）
- 使用 Developer ID 或 Apple Development 身份构建：

```shell
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
APP_PROVISIONING_PROFILE=/path/to/app.provisionprofile \
EXTENSION_PROVISIONING_PROFILE=/path/to/extension.provisionprofile \
make app
```

脚本会为系统扩展与主应用分别嵌入 provisioning profile，并分别使用
`scripts/entitlements/ClashVergeNetworkExtension.entitlements` 和
`scripts/entitlements/ClashVerge.entitlements` 签名。公开发布仍需按既有流程配置 Hardened Runtime、公证（notarytool）与 stapling，本仓库不自动执行发布或修改开发者账号配置。

网络扩展必须从 `/Applications` 等被 macOS 接受的位置加载；首次启用 TUN 模式时，系统会要求在“系统设置 → 通用 → 登录项与扩展 → 网络扩展”中允许 Clash Verge。若当前构建缺少权限或未嵌入 provision profile，TUN 模式会失败并在设置页显示原因，不会影响普通 Sidecar 模式。

### 环境变量

| 变量 | 作用 |
| --- | --- |
| `CLASH_VERGE_HOME` | 覆盖应用数据目录（调试 / 测试时常用，同时视为开发模式） |
| `CLASH_VERGE_DEV=1` | 使用 `.dev` 数据目录 |
| `CLASH_VERGE_CORE` | 指定 mihomo 可执行文件路径 |
| `CLASH_VERGE_SCRIPT_RUNNER` | 覆盖脚本辅助进程路径（测试 / 调试用） |
| `SIGN_IDENTITY` | `build-app.sh` 的签名身份；缺省为 ad-hoc `-` |
| `APP_PROVISIONING_PROFILE` | 主应用的 provisioning profile 路径（非 ad-hoc 构建必填） |
| `EXTENSION_PROVISIONING_PROFILE` | 网络扩展的 provisioning profile 路径（非 ad-hoc 构建必填） |

## TUN 模式与网络扩展

TUN 模式完全由 `ClashVergeNetworkExtension` 系统扩展承担，不再调用 `osascript` 提权，也不需要 root 服务或 mihomo 自己的 TUN 栈：

- 主应用通过 `OSSystemExtensionManager`（`OSSystemExtensionRequest`）安装 / 激活系统扩展，再通过 `NETransparentProxyManager` 启动 `NETransparentProxyProvider`（`com.apple.networkextension.app-proxy`）。
- 扩展对所有出站 TCP / UDP 流进行透明接管：TCP 通过 SOCKS5 CONNECT 转发到 mihomo 的本地混合端口；UDP 通过 SOCKS5 UDP ASSOCIATE 转发；目标端口 53 的 DNS 查询（UDP 与 TCP）转发到 mihomo 的本地 DNS 监听端口（`127.0.0.1:10553`，开发数据目录为 `10554`），以便 Fake-IP 与规则分流继续生效。
- 系统代理的绕过列表（默认列表与自定义列表）同时作为 TUN 的绕过规则：匹配域名、`*.suffix`、`<local>`、IP 或 CIDR 的连接直接交给系统网络栈，不经过扩展。DNS 劫持优先于绕过规则。
- 扩展根据 flow 的 `sourceAppAuditToken` 识别并排除 mihomo 自身进程以及扩展进程的连接，避免代理流量回环到自身。
- 运行时配置（`clash-verge.yaml`）中的 `tun.enable` 始终被渲染为 `false`；`config.yaml` 中旧的 TUN 字段会保留以兼容旧数据，但不再用于创建 `utun`。TUN 模式开启且 DNS 启用时，`dns.listen` 由设置托管并强制指向回环端口。
- TUN 模式与系统代理在 UI 中互斥；切换配置 / 重启内核会先停止网络扩展、重启 mihomo，再用新的 mihomo PID 与端口重新启动扩展。退出应用、停止内核或内核意外退出时也会停止扩展。
- 网络扩展状态（未启用、启动中、已启用、等待批准、不可用）会显示在“设置 → 系统 → TUN 设置”中，并提供打开系统“网络扩展”设置面板的按钮。

### 激活失败与排查

- 系统扩展是全局网络组件，需要一次性用户批准；未批准时 TUN 开关会回滚并提示到系统设置批准后重试。
- ad-hoc 构建会报“缺少 Network Extension 权限”，这是预期的安全限制；请使用上面的签名构建流程。
- 系统扩展从应用包的 `Contents/Library/SystemExtensions` 加载；应用需要位于 `/Applications` 等受支持位置，否则会提示移动应用。
- 扩展日志通过统一日志系统输出，子系统为 `io.github.clash-verge-rev.clash-verge-rev.network-extension`，可在“控制台”中查看。

## 项目结构

```text
Package.swift                     SwiftPM 描述：Core 库、共享模型、网络扩展、应用、脚本辅助进程、测试目标
Sources/
  ClashVergeTunnelShared/         应用、配置渲染与网络扩展共享的纯 Swift 逻辑
    TunnelConstants.swift         扩展 Bundle ID、DNS 端口等常量
    TunnelConfiguration.swift     传给网络扩展的 providerConfiguration 与凭据解析
    TunnelBypassRules.swift       绕过规则匹配（CIDR / 域名 / 通配符 / <local>）
    SOCKS5.swift                  SOCKS5 握手、CONNECT、UDP ASSOCIATE 与 UDP 封装编解码
  ClashVergeNetworkExtensionShim/ 网络扩展使用的 Objective-C 兼容层（审计令牌 PID、旧版 NWEndpoint）
  ClashVergeNetworkExtension/     macOS 网络扩展（系统扩展）
    main.swift                    NEProvider.startSystemExtensionMode() 入口
    ClashVergeTransparentProxyProvider.swift  NETransparentProxyProvider 实现与流分类
    TCPRelay.swift                SOCKS5 TCP / 本地 DNS TCP 转发
    UDPRelay.swift                SOCKS5 UDP / 本地 DNS UDP / 绕过直连转发
    FlowCompat.swift              macOS 13–15+ 网络扩展 API 兼容
    FlowEndpoint.swift            端点解析与表示
  ClashVergeCore/                 无 UI 的核心逻辑
    Models.swift                  Verge / Clash / 配置订阅数据模型
    YAML.swift                    纯 Swift、带深度与大小限制的 YAML 解析 / 序列化与 JSON 桥接
    AppPaths.swift                数据目录与内核查找
    ConfigStore.swift             YAML 文件安全读写、默认配置初始化与异步轮转 FileLogger
    ConfigRenderer.swift          运行时配置渲染、Merge、隔离的 JavaScriptCore 扩展脚本与网络扩展 DNS 托管
    Subscription.swift            订阅下载、响应头解析、Base64 / 分享链接解码
    DeepLinkParser.swift          `clash://` / `clash-verge://` 深链解析
    ProfileService.swift          配置 CRUD、扩展文件、自动更新调度
    MihomoAPI.swift               REST 客户端、响应模型与有界缓冲 WebSocket 流
    CoreManager.swift             mihomo 子进程生命周期管理
    SystemProxy.swift             networksetup 系统代理控制（必要时管理员授权）
    NetworkExtensionController.swift  系统扩展激活、NETransparentProxyManager 生命周期与状态映射
    NetworkInfo.swift             网卡信息与公网 IP 查询
    LaunchAtLogin.swift           SMAppService / LaunchAgent 开机启动
    BackupService.swift           本地 zip 备份与 WebDAV 备份（解压前校验符号链接与大小）
    MediaUnlock.swift             流媒体 / AI 服务解锁检测
    UpdateService.swift           GitHub Release 更新检查与版本比较
    Diagnostics.swift             诊断信息导出与脱敏
    KeychainStore.swift           钥匙串密码保存
  ClashVergeScriptRunner/         独立 JavaScriptCore 脚本宿主（父进程 5 秒超时后终止）
  ClashVerge/                     SwiftUI + AppKit 应用层
    ClashVergeApp.swift           应用入口、菜单栏、命令菜单、AppDelegate
    AppResources.swift            在 `swift run` 与 .app 中定位 SwiftPM 资源包
    AppModel*.swift               主状态管理与业务动作
    RootView.swift                导航分栏、侧边栏与状态栏
    HomeView / ProxiesView / ProfilesView / ConnectionsView /
    RulesView / LogsView / UnlockView / SettingsView / SettingsSheets
    Components.swift / Theme.swift / Localization.swift
    Resources/locales/            15 种语言的 JSON 翻译资源
Tests/ClashVergeCoreTests/        YAML、订阅、渲染、深链、配置、API、备份、网络扩展共享逻辑等单元测试
scripts/build-app.sh             零 Xcode 依赖的 .app 打包脚本（嵌入并签名系统扩展）
scripts/entitlements/            主应用与网络扩展的签名权限文件
scripts/run-tests.sh             XCTest / 独立测试宿主自动切换
assets/icon.icns                 应用图标
```

## 数据与兼容性

应用读写原有文件布局：

```text
~/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/
├── verge.yaml            应用设置
├── config.yaml           Clash / mihomo 控制面配置（端口、控制器密钥、旧版 TUN 字段等）
├── profiles.yaml         配置列表、扩展关联、订阅用量与已选节点
├── clash-verge.yaml      每次生成的运行时配置（tun.enable 恒为 false；TUN 开启时注入 dns.listen）
├── dns_config.yaml       可选的 DNS 覆写配置
├── profiles/             订阅 YAML、扩展脚本与规则覆盖文件
├── logs/                 应用与内核日志
└── clash-verge-rev-backup/  本地备份 zip
```

- 保留 `verge.yaml` 的顶层未知键与 `profiles.yaml` 条目的未知键（例如旧版 `proxy_chains`）。
- 已有文件解析失败时应用不会覆盖原文件：启动时跳过自动启动内核并提示修复，退出时也不会写回默认配置。
- 配置文件中的 `file` 字段仅允许位于 `profiles/` 下的纯文件名，拒绝路径穿越。
- WebDAV 密码存储在 macOS 钥匙串中，不再写入 `verge.yaml`；新建备份会剥离 WebDAV 地址与用户名，恢复备份不会把钥匙串密码发送到备份中指定的其他主机。旧版加密保存的 WebDAV 字段不会自动解密，升级后需要重新填写 WebDAV 设置。
- 配置扩展脚本在独立进程 `ClashVergeScriptRunner` 中通过系统 JavaScriptCore 执行，入口为 `main(config, profileName)`，支持 `console.log/info/warn/error/debug/table`；脚本超过 5 秒会被终止并按异常处理（保留原配置）。
- `config.yaml` 中旧的 `tun.stack` / `tun.device` / `tun.auto-route` 等字段会被保留读取，但 TUN 流量接管由网络扩展负责，这些旧字段不再生效；旧版 TUN 设置页已替换为网络扩展状态与说明。

## 说明与限制

- **TUN 模式依赖网络扩展签名与批准**：系统扩展需要主应用和扩展都具备 Network Extension 权限的 provisioning profile，并需要在“系统设置 → 通用 → 登录项与扩展 → 网络扩展”中批准一次。默认 ad-hoc `make app` 仅用于开发调试，无法激活扩展；这不是运行时绕过可以解决的问题。
- **透明代理的范围**：系统扩展接管 TCP、UDP 与目标端口 53 的 DNS 连接；ICMP（例如 `ping`）不属于 `NETransparentProxyProvider` 的 flow 模型，不会被代理，仍走系统直连。回环地址流量不会被接管。扩展通过源进程 PID 排除 mihomo 自身和扩展进程，其他应用（包括主应用）的流量按规则接管。
- **DNS**：启用 TUN 且 DNS 配置启用时，DNS 查询会被重定向到 mihomo 的本地 DNS 监听端口，Fake-IP 与 DNS 规则继续生效；若配置明确禁用 DNS（例如 `dns.enable: false` 且非 fake-ip），不会启用 DNS 劫持，DNS 流量按绕过规则或普通 UDP/TCP 规则处理。DoH / DoT 等加密 DNS 走普通 TCP/443 或 UDP/853 规则。
- **WebDAV 与备份归档**：出于凭据安全考虑，WebDAV 仅允许 HTTPS，或本机回环地址上的 HTTP；旧版位于 `<base>/clash-verge-rev-backup/` 子目录的远端备份不会被自动发现，需要将应用指向对应目录。恢复的 zip 备份必须是 Unix 格式（由 macOS `ditto` / `zip` 等生成），包含符号链接、非常规文件、路径穿越或非 Unix 来源条目的归档会被拒绝。
- **脚本辅助进程**：`.app` 与 `make run` 始终包含 `ClashVergeScriptRunner` 并强制执行 5 秒超时；若绕过 `make build` 直接对单个 `ClashVerge` 目标执行 `swift run`，脚本会回退到进程内 JavaScriptCore 执行。
- **更新检查**：只提示并打开发布页面，不包含自动下载安装。
- **未迁移的旧版功能**：全局快捷键、PAC 模式、代理守卫、自动延迟检测、自动切换选择组、Tailscale 集成、内核服务安装/修复与自动更新安装未在本次原生化中实现；相关配置键会保留在文件中但不会生效。
- **架构**：默认仅构建当前主机架构（本机为 arm64），未提供 universal binary 打包参数。
- 应用完全不含 WebKit：界面渲染只使用 SwiftUI / AppKit / CoreAnimation / Swift Charts，没有嵌入浏览器或网页视图。

## 许可证

GPL-3.0，详见 [LICENSE](./LICENSE)。
