# Clash Verge for macOS

Clash Verge 的 macOS 原生重写版：界面完全由 **SwiftUI + AppKit** 构建，使用 Swift Concurrency、Swift Charts、CoreImage、Security（钥匙串）、ServiceManagement、NetworkExtension、SystemExtensions、JavaScriptCore 等 Apple 系统框架。项目不再包含 Tauri、React、HTML/CSS/TypeScript 前端，也不使用 `WKWebView` / `WebKit`，且没有任何第三方 Swift Package 依赖。

mihomo 内核以当前用户的本地子进程方式运行（Sidecar），应用通过回环 HTTP / WebSocket 控制器管理它。TUN 模式由内置的 **macOS 网络扩展**（`NETransparentProxyProvider` 系统扩展）实现：不需要 root 辅助服务，也不让 mihomo 创建 `utun` 设备。激活 TUN 本身不调用 `osascript` 提权；系统代理通过 `networksetup` 修改，在需要管理员权限时仍会通过 `osascript` 请求一次授权，这是修改系统代理的正常行为。数据目录与旧版 Clash Verge 保持一致，已有的配置、订阅和规则可以直接继续使用。

## 功能

- **主页**：当前配置与订阅用量、当前节点、系统代理 / TUN 开关、代理模式、实时流量图表（下载 / 上传）、活动连接与内存、自定义网站测试速测、公网 IP 信息、内核与系统信息、卡片显示设置。
- **代理**：按代理组浏览节点、在 Selector 组中切换节点、单个 / 整组 / 全部延迟测试、延迟排序与筛选、代理提供者更新与健康检查。
- **配置**：订阅链接导入、本地 YAML 导入、创建本地配置、启用 / 更新 / 全部更新、通过代理更新、用量与到期信息、二维码分享、排序、删除确认。
- **配置编辑**：内置编辑器用于订阅 YAML、扩展配置（Merge）、扩展脚本（JavaScript，由独立辅助进程中的 JavaScriptCore 执行，带 5 秒超时）、规则 / 代理 / 代理组序列覆盖，以及全局 Merge / Script；并支持查看运行时配置。
- **连接**：实时连接列表、搜索、排序、暂停刷新、单条关闭、全部关闭（带确认）、连接详情（规则、链路、进程、目标等）。
- **规则**：规则搜索、按类型 / 策略筛选、规则提供者列表与更新。
- **日志**：应用日志与内核日志、级别过滤、搜索、新旧排序、清空、打开日志目录。
- **测试**：内置 Netflix / YouTube / Disney+ / ChatGPT / Claude / Gemini / Spotify / TikTok / Bilibili / Bahamut / Prime Video / Muse 解锁检测与自定义 URL 测试。
- **设置**：系统代理与 TUN（macOS 网络扩展）、开机启动、静默启动、Clash 运行时开关（局域网、DNS 覆写、IPv6、统一延迟、日志级别）、端口（Mixed / SOCKS / HTTP）、外部控制器、Web UI（内置三个默认面板）、GeoData 更新、网络接口、隧道、主题强调色、布局、延迟测试参数、备份（本地 zip / WebDAV 与自动备份计划）、诊断导出、更新检查、菜单栏常驻、搜索。
- **菜单栏与深链**：菜单栏图标显示状态 / 可选实时网速，快速切换模式、配置、系统代理 / TUN、停止 / 重启内核；支持 `clash://`、`clash-verge://` 订阅链接（保留订阅 URL 自带的 `&` 参数并支持二次编码）与 YAML 文件打开。
- **多语言**：复用原项目的 15 套界面翻译资源，新增文案提供中文与英文，其余语言回退到英文。

## 环境要求

- macOS 13 Ventura 或更新版本（Apple Silicon 或 Intel，默认按当前主机架构构建，也可通过 `ARCHS` 指定多架构）
- Swift 6.1 工具链（Xcode 或 Command Line Tools 均可，`swift build` 不需要完整 Xcode 工程）
- `python3`（`scripts/build-app.sh` 校验 provisioning profile 与语言 JSON、以及仅安装 Command Line Tools 时生成独立测试宿主均需要）
- 可选的 mihomo 内核可执行文件
- 启用 TUN 模式需要带 Network Extension 权限的签名构建（见下文“TUN 模式与网络扩展”）

> 仅安装 Command Line Tools 时系统不提供 `XCTest` 模块，裸 `swift test` 会失败。`make test` / `./scripts/run-tests.sh` 会先构建 `ClashVergeScriptRunner` 并注入 `CLASH_VERGE_SCRIPT_RUNNER`，支持 `--filter <regex>`；在 Xcode 或完整 Swift 工具链下转发给 `swift test`，在 CLT 环境下则用 `python3` 运行 `scripts/test-harness/gen_runner.py`，在临时 SwiftPM 包中编译同一套 `Sources` / `Tests` 并运行内置的 XCTest 兼容测试宿主，两种方式执行同一测试集。测试脚本会自动提供脚本辅助进程，运行 ScriptRunner 相关测试无需额外设置环境变量或跳过测试；独立测试宿主会在汇总前短暂等待异步任务收敛，并检查全局失败计数（包括测试返回后由后台任务/expectation 记录的失败）再决定退出码。

## 准备内核

本仓库不内置 mihomo 二进制，应用会按以下顺序查找内核：

1. 环境变量 `CLASH_VERGE_CORE`
2. 应用包内可执行文件同目录（`Contents/MacOS/`）的 `verge-mihomo` / `mihomo`，或 `Contents/Resources/`（含 `Contents/Resources/bin/`）下的同名文件
3. 应用数据目录下的 `cores/mihomo`（设置页“选择内核文件”会以原子替换方式复制并赋予可执行权限，优先于已下载版本）
4. `~/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev-cores/` 中对应版本的已下载内核
5. Homebrew 与固定系统路径中的 `mihomo`（开发构建还会搜索仓库开发目录与 `PATH`）

推荐直接安装：

```shell
brew install mihomo
```

或者在打包时把内核嵌入应用包：

```shell
MIHOMO_BINARY=/path/to/mihomo make app
```

也可以把可执行文件放到 `Resources/verge-mihomo`、`Resources/bin/verge-mihomo` 或 `bin/verge-mihomo` 后执行 `make app`（这些打包暂存路径已加入 `.gitignore`；`scripts/build-app.sh` 按环境变量 `MIHOMO_BINARY` → `Resources/verge-mihomo` → `Resources/bin/verge-mihomo` → `bin/verge-mihomo` 的顺序查找，并校验其包含 `ARCHS` 要求的全部架构）。

## 构建与运行

```shell
make build         # 构建应用、网络扩展与脚本辅助进程（Debug）
make test          # 运行全部核心单元测试（自动适配 CLT / Xcode）
make test TEST_ARGS='--filter YAML'   # 只运行匹配的测试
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
./scripts/run-tests.sh --filter YAML
swift build -c release --product ClashVerge
swift build -c release --product ClashVergeNetworkExtension
./scripts/build-app.sh release
```

`make run` / 裸二进制运行使用独立的开发数据目录（`io.github.clash-verge-rev.clash-verge-rev.dev`）；正式 `.app` 使用原版目录 `~/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev`。`make run` 会先构建 `ClashVerge`、`ClashVergeNetworkExtension` 与 `ClashVergeScriptRunner`，因此脚本辅助进程可直接使用；若直接运行 `swift run ClashVerge`，需要先执行 `swift build --product ClashVergeScriptRunner`（或 `make build`）让辅助进程出现在同一构建目录中，否则扩展脚本不会执行并保留原配置（仅调试时可显式设置 `CLASH_VERGE_ALLOW_INPROCESS_SCRIPT=1` 启用进程内回退）。

`build-app.sh` 会把网络扩展作为系统扩展嵌入
`Contents/Library/SystemExtensions/io.github.clash-verge-rev.clash-verge-rev.network-extension.systemextension`，把脚本辅助进程嵌入 `Contents/MacOS/`，把 SwiftPM 资源包与 `PrivacyInfo.xcprivacy` 放入 `Contents/Resources/`（资源包内也包含同一份隐私清单并校验一致），校验生成的 `Info.plist` 与语言 JSON；在签名前从主程序、脚本辅助进程、嵌入的 mihomo 与系统扩展中删除非 `@loader_path` / `@executable_path` 的显式绝对 LC_RPATH，再先签名嵌套可执行文件与系统扩展、最后签名应用本身；公证/最终阶段会独立验证系统扩展（`codesign --verify --strict --verbose=2`）与应用（`codesign --verify --deep --strict`），并再次检查没有残留非可移植 rpath。

### 签名与公证

默认 `make app` 使用 ad-hoc 签名，应用可以在本机启动、系统代理与其它功能可用，但 macOS 不允许未授权受限权限的构建激活网络扩展：

- **TUN 模式需要签名构建**。在 Apple Developer 后台为以下两个 Bundle ID 开启 **Network Extensions** 能力（主应用还需开启 **System Extension** 能力），并生成包含对应权限的 provisioning profile：
  - `io.github.clash-verge-rev.clash-verge-rev`（主应用）
  - `io.github.clash-verge-rev.clash-verge-rev.network-extension`（网络扩展）
- 使用 Developer ID 或 Apple Development / App Store 身份构建，`SIGN_IDENTITY` 缺省为 ad-hoc `-`；非 ad-hoc 构建可由身份名称推断 `SIGNING_TYPE`，也可显式设置 `SIGNING_TYPE=developer-id|development|app-store`。显式设置的 `SIGNING_TYPE` 若与 `SIGN_IDENTITY` 名称中的证书类型明显矛盾（例如 `Developer ID Application` 配 `development`）会被直接拒绝；Installer 证书不能用于签名应用：
  - `developer-id` 使用 `app-proxy-provider-systemextension`，对应 `scripts/entitlements/ClashVerge.entitlements` 与 `scripts/entitlements/ClashVergeNetworkExtension.entitlements`。
  - `development` 与 `app-store` 使用 `app-proxy-provider`，对应 `scripts/entitlements/ClashVerge-AppleDevelopment.entitlements` 与 `scripts/entitlements/ClashVergeNetworkExtension-AppleDevelopment.entitlements`。当前主应用未启用 App Sandbox，`app-store` 分支虽保留用于本地签名/测试并会提示，但不能直接提交 App Store；正式上架需要额外的 App Sandbox、entitlements 与打包改造。
  - 扩展 entitlements 同时包含 `com.apple.security.app-sandbox`、`com.apple.security.network.client` 与 `com.apple.security.network.server`；主应用 entitlements 包含 `com.apple.developer.system-extension.install`。

```shell
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
SIGNING_TYPE=developer-id \
APP_PROVISIONING_PROFILE=/path/to/app.provisionprofile \
EXTENSION_PROVISIONING_PROFILE=/path/to/extension.provisionprofile \
make app
```

脚本会用 `security cms -D -i` 解码两个 provisioning profile，并校验：`Platform` 必须包含 `OSX`；`ExpirationDate` 必须为有效的 `datetime` 且未过期；`Name`、`UUID`、`TeamIdentifier` 必须存在；`ApplicationIdentifierPrefix`、`TeamIdentifier` 与 `entitlements` 中的 `application-identifier` / `com.apple.application-identifier` 必须以同一 Team ID 为前缀并匹配对应 Bundle ID；主应用与扩展 profile 的 `TeamIdentifier` 必须一致；`TeamIdentifier` 还必须与签名使用的 Team ID 一致。签名 Team ID 从 `SIGN_IDENTITY` 末尾的 `(TEAMID)` 解析，或由显式 `TEAM_ID` 提供/校验；若身份是证书哈希或不含 `(TEAMID)` 且未设置 `TEAM_ID`，脚本会明确报错而不是静默放行。随后脚本还会校验所需的 Network Extension entitlement 值、主应用的 System Extension 权限，嵌入 profile，按嵌套顺序使用 `--options runtime --timestamp` 与对应 entitlements 签名，并分别验证签名与整体 `codesign --verify --deep --strict`。非 ad-hoc 构建缺少 profile 或校验失败会直接中止。`security cms -D` 只负责解码 CMS，不验证 profile 的 Apple 签名链；请始终使用 Apple 签发的有效 profile。

- **公证（可选，仅 Developer ID）**：设置 `NOTARY_PROFILE` 或 `NOTARY_KEYCHAIN_PROFILE` 为 `notarytool` 钥匙串配置名后，仅 `SIGNING_TYPE=developer-id` 构建会自动用 `ditto` 压缩应用、执行 `xcrun notarytool submit --wait`、`xcrun stapler staple` / `validate`，并再次验证签名与 `spctl --assess`。ad-hoc 构建会忽略该设置并给出提示；`development` / `app-store` 设置该变量会直接报错并说明原因。
- **版本与架构**：`APP_VERSION`（默认 `2.6.1`）和 `BUILD_NUMBER`（默认 `1`）写入应用与扩展的 `Info.plist` 并进行数字格式校验；`ARCHS`（如 `"arm64 x86_64"`）控制构建架构，默认仅当前主机架构。多架构构建需要支持多个 `--arch` 的 Swift 工具链（通常为完整 Xcode）；脚本会按 `ARCHS`（未设置时按主机架构）校验主程序、脚本辅助进程、扩展与嵌入的 mihomo 内核，缺少任一目标架构会报错中止。
- **隐私清单**：`Sources/ClashVerge/Resources/PrivacyInfo.xcprivacy` 声明不追踪、不收集数据；文件时间戳 API 声明 `C617.1`（应用数据目录、日志、备份与临时文件）、`3B52.1`（用户通过打开面板选择导入的备份 zip 的大小/元数据）与 `DDA9.1`（在备份列表中向用户显示本地备份文件的修改时间）。源码未使用 UserDefaults、磁盘空间或系统启动时间 API，因此未申报这些类别。打包脚本会用 `plutil -lint` 校验，并复制到应用 `Contents/Resources/` 根目录与 SwiftPM 资源包内并确认两者一致。

网络扩展必须从 `/Applications` 等 macOS 接受的位置加载；首次启用 TUN 模式时，系统会要求在“系统设置 → 通用 → 登录项与扩展 → 网络扩展”中允许 Clash Verge。若当前构建缺少权限、未嵌入 provisioning profile 或扩展签名不匹配，TUN 模式会失败并在设置页显示原因，不会影响普通 Sidecar 模式。

### 环境变量

| 变量 | 作用 |
| --- | --- |
| `CLASH_VERGE_HOME` | 覆盖应用数据目录（调试 / 测试时常用，同时视为开发模式） |
| `CLASH_VERGE_DEV=1` | 使用 `.dev` 数据目录与开发 bundle ID |
| `CLASH_VERGE_CORE` | 指定 mihomo 可执行文件路径 |
| `CLASH_VERGE_SCRIPT_RUNNER` | 覆盖脚本辅助进程路径（测试 / 调试用） |
| `CLASH_VERGE_ALLOW_INPROCESS_SCRIPT=1` | 仅调试 / 测试：显式允许在缺少脚本辅助进程时回退到进程内 JavaScriptCore；默认生产路径不回退，缺少辅助进程时扩展脚本失败并保留原配置 |
| `CLASH_VERGE_SETTINGS_CATEGORY` / `CLASH_VERGE_SETTINGS_SHEET` | 仅 DEBUG 构建：启动设置页时定位到指定分类或弹窗 |
| `KEEP_TEST_HARNESS=1` | 仅 CLT 测试模式：保留临时测试宿主目录便于排查 |
| `TEST_ARGS` | `make test` 的附加参数（例如 `--filter <regex>`） |
| `MIHOMO_BINARY` | `build-app.sh` / `make app` 嵌入应用包的内核路径；未设置时依次查找 `Resources/verge-mihomo`、`Resources/bin/verge-mihomo`、`bin/verge-mihomo`（均被 `.gitignore` 忽略） |
| `SIGN_IDENTITY` | `build-app.sh` 的签名身份；缺省为 ad-hoc `-`。完整证书名末尾应含 `(TEAMID)`；证书哈希需配合 `TEAM_ID` |
| `SIGNING_TYPE` | `developer-id`、`development`、`app-store` 或 `adhoc`；非 ad-hoc 且未设置时从身份名称推断，显式值若与身份类型矛盾会被拒绝；`app-store` 当前仅用于本地签名/测试 |
| `TEAM_ID` | 10 位 Apple Team ID；可选，用于校验/覆盖从 `SIGN_IDENTITY` 末尾 `(TEAMID)` 解析出的 Team ID，必须与两个 provisioning profile 的 `TeamIdentifier` 一致；身份无法解析 Team ID 时必须设置 |
| `APP_PROVISIONING_PROFILE` | 主应用的 provisioning profile 路径（非 ad-hoc 构建必填） |
| `EXTENSION_PROVISIONING_PROFILE` | 网络扩展的 provisioning profile 路径（非 ad-hoc 构建必填） |
| `NOTARY_PROFILE` / `NOTARY_KEYCHAIN_PROFILE` | `notarytool` 钥匙串配置名；仅 `SIGNING_TYPE=developer-id` 用于自动公证并 stapling，ad-hoc 忽略并提示，development / app-store 设置会报错 |
| `APP_VERSION` | `CFBundleShortVersionString`，默认 `2.6.1` |
| `BUILD_NUMBER` | `CFBundleVersion`，默认 `1` |
| `ARCHS` | 以空格或逗号分隔的目标架构（`arm64`、`x86_64`）；默认主机架构；多架构需要支持多 `--arch` 的完整 Swift 工具链，嵌入内核也必须包含全部目标架构 |

构建与测试还要求系统可用的 `python3`（不是环境变量）：`scripts/build-app.sh` 用于校验 provisioning profile 与语言 JSON，独立测试宿主生成器 `scripts/test-harness/gen_runner.py` 也依赖它。

启动脚本运行时应用会注入内部环境变量 `CLASH_VERGE_PROXY`（指向当前本地混合端口），一般无需手动设置。

## TUN 模式与网络扩展

TUN 模式完全由 `ClashVergeNetworkExtension` 系统扩展承担；激活 TUN 不调用 `osascript` 提权，也不需要 root 服务或 mihomo 自己的 TUN 栈。系统代理仍由应用通过 `networksetup` 设置，在需要管理员权限时会通过 `osascript` 请求一次授权，这与 TUN 无关，属正常行为。

- 主应用通过 `OSSystemExtensionManager`（`OSSystemExtensionRequest`）安装 / 激活系统扩展，再通过 `NETransparentProxyManager` 启动 `NETransparentProxyProvider`（`com.apple.networkextension.app-proxy`）。
- 扩展对所有出站 TCP / UDP 流进行透明接管：TCP 通过 SOCKS5 CONNECT 转发到 mihomo 的本地混合端口；UDP 通过 SOCKS5 UDP ASSOCIATE 转发；目标端口 53 的 DNS 查询（UDP 与 TCP）转发到 mihomo 的本地 DNS 监听端口（`127.0.0.1:10553`，开发数据目录为 `10554`），以便 Fake-IP 与规则分流继续生效。
- 系统代理的绕过列表（默认列表与自定义列表）同时作为 TUN 的绕过规则：匹配域名、`*.suffix`、`<local>`、IP 或 CIDR 的连接直接交给系统网络栈，不经过扩展。DNS 劫持优先于绕过规则。
- 扩展根据 flow 的 `sourceAppAuditToken` 识别并排除 mihomo 自身进程以及扩展进程的连接，避免代理流量回环到自身。
- 运行时配置（`clash-verge.yaml`）中的 `tun` 仅保留 `{enable: false}`，不会让 mihomo 创建 `utun` 设备；TUN 模式开启且 DNS 启用时，`dns.listen` 由设置托管并强制指向回环 DNS 监听端口。
- TUN 模式与系统代理在 UI 中互斥；切换配置 / 重启内核会先停止网络扩展、重启 mihomo，再用新的 mihomo PID 与端口重新启动扩展。退出应用、停止内核或内核意外退出时也会停止扩展。
- 网络扩展状态（未启用、启动中、已启用、等待批准、不可用）会显示在“设置 → 系统 → TUN 设置”中，并提供打开系统“网络扩展”设置面板的按钮。

### 激活失败与排查

- 系统扩展是全局网络组件，需要一次性用户批准；未批准时 TUN 开关会回滚并提示到系统设置批准后重试。
- ad-hoc 构建会报“缺少 Network Extension 权限”，这是预期的安全限制；请使用上面的签名构建流程。
- 系统扩展从应用包的 `Contents/Library/SystemExtensions` 加载；应用需要位于 `/Applications` 等受支持位置，否则会提示移动应用。
- 扩展日志通过统一日志系统输出，子系统为 `io.github.clash-verge-rev.clash-verge-rev.network-extension`，可在“控制台”中查看。

## 项目结构

```text
Package.swift                     SwiftPM 描述：Core 库、共享模型、网络扩展、应用、脚本辅助进程、测试目标（含资源与隐私清单）
Makefile                          常用构建、测试、运行与打包目标（`build` / `test` / `run` / `app`）
Sources/
  ClashVergeTunnelShared/         应用、配置渲染与网络扩展共享的纯 Swift 逻辑
    TunnelConstants.swift         扩展 Bundle ID、DNS 端口等常量
    TunnelConfiguration.swift     传给网络扩展的 providerConfiguration 与凭据解析
    TunnelBypassRules.swift       绕过规则匹配（CIDR / 域名 / 通配符 / <local>）
    SOCKS5.swift                  SOCKS5 握手、CONNECT、UDP ASSOCIATE 与 UDP 封装编解码
    RelaySupport.swift            TCP / UDP 转发共用辅助
    BoundedDirectTable.swift     带容量 / 字节 / 空闲过期限制的直连端点表
  ClashVergeNetworkExtensionShim/ 网络扩展使用的 Objective-C 兼容层（审计令牌 PID、旧版 NWEndpoint）
  ClashVergeNetworkExtension/      macOS 网络扩展（系统扩展）
    main.swift                    NEProvider.startSystemExtensionMode() 入口
    ClashVergeTransparentProxyProvider.swift  NETransparentProxyProvider 实现与流分类
    TCPRelay.swift                SOCKS5 TCP / 本地 DNS TCP 转发
    UDPRelay.swift                SOCKS5 UDP / 本地 DNS UDP / 绕过直连转发
    FlowCompat.swift              macOS 13–15+ 网络扩展 API 兼容
    FlowEndpoint.swift            端点解析与表示
  ClashVergeCore/                 无 UI 的核心逻辑
    Models.swift                  Verge / Clash / 配置订阅数据模型
    YAML.swift                    纯 Swift、带深度与大小限制的 YAML 解析 / 序列化与 JSON 桥接
    AppPaths.swift                数据目录与内核查找（含开发构建回退路径）
    ConfigStore.swift             YAML 文件安全读写、默认配置初始化、旧版 WebDAV 字段迁移与异步轮转 FileLogger
    ConfigRenderer.swift          运行时配置渲染、Merge、隔离的 JavaScriptCore 扩展脚本与网络扩展 DNS 托管
    Subscription.swift            订阅下载、响应头解析、Base64 / 分享链接解码
    DeepLinkParser.swift          `clash://` / `clash-verge://` 深链解析
    ProfileService.swift          配置 CRUD、扩展文件、自动更新调度
    MihomoAPI.swift               REST 客户端、响应模型与有界缓冲 WebSocket 流
    CoreManager.swift             mihomo 子进程生命周期管理
    SystemProxy.swift             networksetup 系统代理控制（必要时通过 osascript 请求管理员授权）
    NetworkExtensionController.swift  系统扩展激活、NETransparentProxyManager 生命周期与状态映射
    NetworkInfo.swift             网卡信息与公网 IP 查询
    LaunchAtLogin.swift           SMAppService / LaunchAgent 开机启动
    BackupService.swift           本地 zip / WebDAV 备份、安全校验与恢复（同源重定向、大小限制、归档安全检查）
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
    Resources/locales/            15 种语言的 JSON 翻译资源（native 覆盖仅 en / zh；zhtw 回退简体中文，其余语言与未翻译 key 回退英文）
    Resources/icon.png            应用图标资源
    Resources/PrivacyInfo.xcprivacy  隐私清单（随 SwiftPM 资源包与应用 Resources 根目录分发）
Tests/ClashVergeCoreTests/        YAML、订阅、渲染、深链、配置、API、备份、网络扩展共享逻辑等单元测试
scripts/build-app.sh             零 Xcode 工程依赖的 .app 打包脚本（校验并嵌入 profile、清理绝对 rpath、签名/公证系统扩展）
scripts/entitlements/            ClashVerge.entitlements、ClashVerge-AppleDevelopment.entitlements、ClashVergeNetworkExtension.entitlements、ClashVergeNetworkExtension-AppleDevelopment.entitlements（Developer ID 与 Apple Development / App Store 两套）
scripts/run-tests.sh             XCTest / 独立测试宿主自动切换（构建脚本辅助进程并支持 --filter）
scripts/test-harness/XCTest.swift 仅 CLT 环境使用的 XCTest 兼容宿主（含全局失败记录）
scripts/test-harness/gen_runner.py 从 Tests 源码生成测试入口与 --filter / 全局失败汇总逻辑
assets/icon.icns                 应用图标
```

## 数据与兼容性

应用读写原有文件布局：

```text
~/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/
├── verge.yaml            应用设置
├── verge.yaml.pre-migration.bak  旧版 WebDAV 字段自动迁移前生成的备份（仅在迁移时出现）
├── config.yaml           Clash / mihomo 控制面配置（旧版 tun / redir / tproxy 字段仅保留）
├── profiles.yaml         配置列表、扩展关联、订阅用量与已选节点
├── clash-verge.yaml      每次生成的运行时配置（tun 仅 {enable: false}；TUN 开启时托管 dns.listen）
├── dns_config.yaml       可选的 DNS 覆写配置
├── profiles/             订阅 YAML、扩展脚本与规则覆盖文件
├── logs/                 应用与内核日志
└── clash-verge-rev-backup/  本地备份 zip
```

- 保留 `verge.yaml` 的顶层未知键与 `profiles.yaml` 条目的未知键（例如旧版 `proxy_chains`）。旧版 PAC / 代理守卫 / Redir / 绕过校验等未迁移键（`proxy_auto_config`、`pac_file_content`、`enable_proxy_guard`、`proxy_guard_duration`、`enable_bypass_check`、`verge_redir_port`、`verge_redir_enabled`）仅通过未知键机制原样保留并写回文件，不会进入默认配置，也不参与运行时行为。
- `config.yaml` 中遗留的 `tun.*`、`redir-port`、`tproxy-port` 如果已存在会原样保留在文件中，但不参与运行时渲染，也不会被写入新生成的默认配置或新配置；新生成的配置不包含旧 TUN 字段。运行时配置 `clash-verge.yaml` 的 `tun` 仅保留 `{enable: false}`，TUN 开启时由设置注入托管 `dns.listen`。`verge.yaml` 中的 `enable_tun_mode` 现在只是网络扩展 TUN 偏好，不再控制 mihomo 的 TUN。
- 已有文件解析失败时应用不会覆盖原文件：启动时跳过自动启动内核并提示修复，退出时也不会写回默认配置。
- 配置文件中的 `file` 字段仅允许位于 `profiles/` 下的纯文件名，拒绝路径穿越。
- DNS 覆写按 profile 保存开关；启用时与 profile 的 provider DNS 字段（`proxy-server-nameserver`、`proxy-server-nameserver-policy`、`nameserver-policy`）的确认摘要绑定。订阅更新导致这些字段变化后旧确认失效，覆写会自动关闭并清除过期确认，需要重新确认启用。
- 应用日志级别、单文件大小上限、保留文件数与自动清理天数（`verge.yaml` 中的 `app_log_level`、`app_log_max_size`、`app_log_max_count`、`auto_log_clean`）目前没有界面设置控件，需编辑 `verge.yaml`；启动或恢复配置重新加载时会应用日志轮转参数，启动时按 `auto_log_clean` 清理一次旧日志。Clash 内核日志级别在设置页单独配置。
- WebDAV 密码存储在 macOS 钥匙串中，不再写入 `verge.yaml`；新建备份会剥离 WebDAV 地址、用户名与密码，恢复备份时会保留当前运行中的 WebDAV 地址 / 用户名与启动脚本（`startup_script`）设置，不会把钥匙串密码发送到备份中指定的其他主机。旧版 AES-GCM 加密保存的 `webdav_url`、`webdav_username`、`webdav_password` 会在启动时自动迁移：使用数据目录的 `.encryption_key` 解密，将密码写入钥匙串、地址 / 用户名写入 `verge.yaml`，修改前生成权限为 0600 的 `verge.yaml.pre-migration.bak` 备份；若 `.encryption_key` 缺失、解密失败或钥匙串写入失败，则保留原始加密字段并在日志中提示，迁移可重复执行，不会丢失原密文。
- WebDAV 仅允许 HTTPS，或本机回环地址上的 HTTP；重定向仅允许同源，HTTPS 不会降级为 HTTP，最多跟随 5 次；列表 / 上传前会在需要时通过 `MKCOL` 自动创建基目录。旧版位于 `<base>/clash-verge-rev-backup/` 子目录的远端备份不会被自动发现，可用 `BackupService.legacyWebDAVBase` 生成旧目录地址后手动迁移，并将应用指向对应目录。
- 本地与远端备份 zip 未加密，包含 `verge.yaml`、`config.yaml`、`profiles.yaml`、`dns_config.yaml` 及 `profiles/` 文件；其中订阅与节点定义含服务器、密码、UUID 等节点凭据明文，请妥善保管备份文件与 WebDAV 账户权限。
- 配置扩展脚本在独立进程 `ClashVergeScriptRunner` 中通过系统 JavaScriptCore 执行，入口为 `main(config, profileName)`，支持 `console.log/info/warn/error/debug/table`；脚本超过 5 秒会被终止并按异常处理（保留原配置）。
- 旧的 TUN 设置页已替换为网络扩展状态与说明，界面中不再提供旧版 mihomo TUN 字段控件；旧的 TUN 配置字段不再生效。

## 说明与限制

- **TUN 模式依赖网络扩展签名与批准**：系统扩展需要主应用和扩展都具备 Network Extension 权限的 provisioning profile，并需要在“系统设置 → 通用 → 登录项与扩展 → 网络扩展”中批准一次。默认 ad-hoc `make app` 仅用于开发调试，无法激活扩展；这不是运行时绕过可以解决的问题。系统代理通过 `networksetup` 修改，权限不足时会通过 `osascript` 请求一次管理员授权；激活 TUN 本身不调用 `osascript`，两者互相独立。
- **App Store 分发**：主应用当前未启用 App Sandbox，`SIGNING_TYPE=app-store` 分支仅用于本地签名/测试并由脚本给出警告，不能直接提交 App Store；正式分发需要额外完成 App Sandbox、entitlements、系统扩展打包与 App Store 提交流程。
- **透明代理的范围**：系统扩展接管 TCP、UDP 与目标端口 53 的 DNS 连接；ICMP（例如 `ping`）不属于 `NETransparentProxyProvider` 的 flow 模型，不会被代理，仍走系统直连。回环地址流量不会被接管。扩展通过源进程审计令牌排除 mihomo 自身和扩展进程，其他应用（包括主应用）的流量按规则接管。
- **DNS**：启用 TUN 且 DNS 配置启用时，DNS 查询会被重定向到 mihomo 的本地 DNS 监听端口，Fake-IP 与 DNS 规则继续生效；若配置明确禁用 DNS（例如 `dns.enable: false` 且非 fake-ip），不会启用 DNS 劫持，DNS 流量按绕过规则或普通 UDP/TCP 规则处理。DoH / DoT 等加密 DNS 走普通 TCP/443 或 UDP/853 规则。
- **扩展配置中的凭据**：当 mihomo 混合端口启用 `authentication` 时，扩展启动期间代理用户名/密码会写入系统网络扩展配置 `NETunnelProviderProtocol.providerConfiguration`；停止、启动失败或取消后会清理该配置中的凭据，但运行期间系统仍会保存该扩展偏好。请为本地混合端口设置强认证并保护本机账户安全。
- **ATS**：主应用 `Info.plist` 保留 `NSAllowsArbitraryLoads` 以兼容任意主机上的 HTTP 订阅地址；应用自身不信任非法证书，订阅下载与 API 请求均执行系统 TLS 校验。
- **备份归档安全**：恢复的 zip 备份必须是 Unix 格式（由 macOS `ditto` / `zip` 等生成），包含符号链接、非常规文件、路径穿越或非 Unix 来源条目的归档会被拒绝；归档解压前后都会校验大小与条目集合。备份 zip 未加密，含节点凭据明文，请妥善保管。
- **脚本辅助进程**：`.app` 与 `make run` 始终包含 `ClashVergeScriptRunner` 并强制执行 5 秒超时；生产路径在缺少辅助进程时不会回退到进程内 JavaScriptCore，扩展脚本校验/渲染会失败并保留原配置。若直接执行 `swift run ClashVerge`，需先构建 `ClashVergeScriptRunner`（或使用 `make build` / `make run`）；仅调试 / 测试时显式设置 `CLASH_VERGE_ALLOW_INPROCESS_SCRIPT=1` 才允许进程内回退。
- **更新检查与内核管理**：应用更新只检查版本并打开发布页面，不包含自动下载/安装更新，也没有内核自动更新、下载安装或旧内核服务安装/修复流程；内核切换通过选择本地文件实现。订阅自动更新与本地自动备份计划已提供独立调度。
- **未迁移的旧版功能**：全局快捷键注册（`hotkeys`、`enable_global_hotkey`）、PAC 模式（`proxy_auto_config`、`pac_file_content`）、代理守卫（`enable_proxy_guard`、`proxy_guard_duration`）、绕过校验（`enable_bypass_check`）、Redir / TProxy 端口（`verge_redir_port`、`verge_redir_enabled` 与 `config.yaml` 的 `redir-port` / `tproxy-port`）、旧 mihomo TUN 设置、自动延迟检测（`enable_auto_delay_detection`、`auto_delay_detection_interval_minutes`）、自动切换选择组（`auto_switch_selector_group`）、Tailscale 集成（`tailscale.*`）、`tray_event` 左键动作、CSS 注入与字体设置（`theme_setting.css_injection`、`font_family`）、暂停渲染流量统计（`pause_render_traffic_stats_on_blur`）、悬停跳转（`enable_hover_jump_navigator`、`hover_jump_navigator_delay`）以及 `profiles.yaml` 中的 `proxy_chains` 等旧字段均未实现运行时行为；相关配置键会保留在文件中但不会生效。菜单栏使用 SwiftUI `MenuBarExtra(.menu)`，左键固定打开菜单，因此 `tray_event` 左键动作无法生效。
- **acceptInvalidCerts**：`danger_accept_invalid_certs` / `acceptInvalidCerts` 已不再生效，订阅下载与更新始终执行正常的 TLS 证书校验，不会跳过无效证书；旧字段仍按选项/未知键保留，界面中的证书开关已移除。
- **日志设置 UI**：应用日志设置（`app_log_level`、`app_log_max_size`、`app_log_max_count`、`auto_log_clean`）没有界面控件，需编辑 `verge.yaml`；启动时应用轮转参数并清理一次过期日志。Clash 内核日志级别仍可在设置页单独调整。
- **轻量模式**：关闭主窗口后应用默认继续在菜单栏运行（不退出、不停止内核）；`enable_auto_light_weight_mode` 默认关闭，可在设置 → 高级中开关；开启后仅在关闭窗口达到 `auto_light_weight_minutes`（默认 10 分钟，需编辑 `verge.yaml`）延迟时把应用切换为菜单栏 accessory（隐藏 Dock 图标），不会停止内核或释放运行时。
- **架构与依赖**：默认仅构建当前主机架构；可通过 `ARCHS` 指定 `arm64 x86_64`，需要支持多个 `--arch` 的完整 Swift 工具链（通常为完整 Xcode），且嵌入的 mihomo 内核必须包含全部目标架构，否则 `build-app.sh` 会报错中止。`python3` 需要可用于 `build-app.sh` 的 profile / JSON 校验与独立测试宿主生成。
- 应用完全不含 WebKit：界面渲染只使用 SwiftUI / AppKit / CoreAnimation / Swift Charts，没有嵌入浏览器或网页视图。

## 许可证

GPL-3.0，详见 [LICENSE](./LICENSE)。
