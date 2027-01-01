import Foundation
import CryptoKit
import Darwin

// MARK: - Shared constants

public enum ClashDefaults {
    public static let mixedPort = 7897
    public static let socksPort = 7898
    public static let httpPort = 7899
    public static let controllerHost = "127.0.0.1"
    public static let controllerPort = 9097
    public static let controllerAddress = "\(controllerHost):\(controllerPort)"
    public static let defaultBypass = "127.0.0.1,192.168.0.0/16,10.0.0.0/8,172.16.0.0/12,localhost,*.local,*.crashlytics.com,<local>"
    public static let latencyTestURL = "https://www.gstatic.com/generate_204"
    public static let latencyTimeout = 5000
    public static let appVersion = "2.6.1-native"
    public static let itemLocalTemplate = """
    # Profile Template for Clash Verge

    proxies: []

    proxy-groups: []

    rules: []
    """
    public static let itemMergeTemplate = """
    # Profile Enhancement Merge Template for Clash Verge

    profile:
      store-selected: true
    """
    public static let itemScriptTemplate = """
    // Define main function (script entry)

    function main(config, profileName) {
      return config;
    }
    """
    public static let itemSequenceTemplate = """
    # Profile Enhancement Template for Clash Verge

    prepend: []

    append: []

    delete: []
    """
    public static let defaultDNSConfigTemplate = """
    dns:
      enable: true
      listen: 127.0.0.1:1053
      ipv6: true
      enhanced-mode: fake-ip
      fake-ip-range: 198.18.0.1/16
      fake-ip-filter:
        - "*.lan"
        - "*.local"
        - "localhost.ptlogin2.qq.com"
      default-nameserver:
        - 223.5.5.5
        - 119.29.29.29
      nameserver:
        - https://doh.pub/dns-query
        - https://dns.alidns.com/dns-query
      fallback:
        - https://dns.google/dns-query
        - https://cloudflare-dns.com/dns-query
    hosts: {}
    """
}

public enum ProfileUpdateLimits {
    /// One year; keeps `updated + interval * 60` far away from integer overflow.
    public static let maxIntervalMinutes = 525_600
}

public enum ClashMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case rule
    case global
    case direct

    public var id: String { rawValue }
    public var titleKey: String { "home.components.clashMode.labels.\(rawValue)" }
    public var descriptionKey: String { "home.components.clashMode.descriptions.\(rawValue)" }
    public var systemImage: String {
        switch self {
        case .rule: return "arrow.triangle.branch"
        case .global: return "globe"
        case .direct: return "arrow.right"
        }
    }
}

public enum ThemeMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case system, light, dark
    public var id: String { rawValue }
}

public enum AppPage: String, CaseIterable, Codable, Sendable, Identifiable {
    case home
    case proxies
    case profiles
    case connections
    case rules
    case logs
    case unlock
    case settings

    public var id: String { rawValue }
    public var path: String { rawValue == "home" ? "/" : "/\(rawValue)" }
    public var titleKey: String { "layout.components.navigation.tabs.\(rawValue)" }
    public var systemImage: String {
        switch self {
        case .home: return "house"
        case .proxies: return "point.3.connected.trianglepath.dotted"
        case .profiles: return "doc.on.doc"
        case .connections: return "network"
        case .rules: return "arrow.triangle.branch"
        case .logs: return "text.alignleft"
        case .unlock: return "lock.open"
        case .settings: return "gearshape"
        }
    }

    public static func page(forPath path: String) -> AppPage {
        switch path {
        case "/proxies": return .proxies
        case "/profiles": return .profiles
        case "/connections": return .connections
        case "/rules": return .rules
        case "/logs": return .logs
        case "/unlock": return .unlock
        case "/settings": return .settings
        default: return .home
        }
    }
}

public enum CoreRunState: Equatable, Sendable {
    case stopped
    case starting
    case running
    case stopping
    case failed(String)
}

public enum ProfileItemType: String, Codable, Sendable, CaseIterable {
    case remote
    case local
    case merge
    case script
    case rules
    case proxies
    case groups
}

// MARK: - Verge settings

public struct UnlockTestItem: Codable, Equatable, Sendable, Identifiable {
    public var uid: String
    public var name: String
    public var icon: String?
    public var url: String

    public var id: String { uid }

    public init(uid: String = UUID().uuidString, name: String, icon: String? = nil, url: String) {
        self.uid = uid
        self.name = name
        self.icon = icon
        self.url = url
    }
}

public struct VergeThemeSettings: Equatable, Sendable {
    public var primaryColor: String?
    public var secondaryColor: String?
    public var primaryText: String?
    public var secondaryText: String?
    public var infoColor: String?
    public var errorColor: String?
    public var warningColor: String?
    public var successColor: String?
    public var fontFamily: String?
    public var cssInjection: String?
    /// Unknown keys from `theme_setting` (preserved across round trips).
    public var extra: [String: YAMLValue] = [:]

    public init() {}

    init(yaml: YAMLValue?) {
        guard let map = yaml?.objectValue else { return }
        primaryColor = map["primary_color"]?.stringValue
        secondaryColor = map["secondary_color"]?.stringValue
        primaryText = map["primary_text"]?.stringValue
        secondaryText = map["secondary_text"]?.stringValue
        infoColor = map["info_color"]?.stringValue
        errorColor = map["error_color"]?.stringValue
        warningColor = map["warning_color"]?.stringValue
        successColor = map["success_color"]?.stringValue
        fontFamily = map["font_family"]?.stringValue
        cssInjection = map["css_injection"]?.stringValue
        let known: Set<String> = [
            "primary_color", "secondary_color", "primary_text", "secondary_text",
            "info_color", "error_color", "warning_color", "success_color",
            "font_family", "css_injection",
        ]
        extra = map.filter { !known.contains($0.key) }
    }

    func yaml() -> YAMLValue {
        var map: [String: YAMLValue] = extra
        if let primaryColor { map["primary_color"] = .string(primaryColor) }
        if let secondaryColor { map["secondary_color"] = .string(secondaryColor) }
        if let primaryText { map["primary_text"] = .string(primaryText) }
        if let secondaryText { map["secondary_text"] = .string(secondaryText) }
        if let infoColor { map["info_color"] = .string(infoColor) }
        if let errorColor { map["error_color"] = .string(errorColor) }
        if let warningColor { map["warning_color"] = .string(warningColor) }
        if let successColor { map["success_color"] = .string(successColor) }
        if let fontFamily { map["font_family"] = .string(fontFamily) }
        if let cssInjection { map["css_injection"] = .string(cssInjection) }
        return .object(map)
    }
}

public struct TailscaleSettings: Equatable, Sendable {
    public var enabled: Bool = false
    public var hostname: String = ""
    public var controlURL: String = ""
    public var magicDNS: String = ""
    public var defaultRanges: Bool = false
    public var routes: [String] = []
    /// Old Clash Verge defaulted a missing `accept_routes` to `false`.
    public var acceptRoutes: Bool = false
    public var exitNodeMode: String = "off"
    public var exitNode: String = ""
    public var exitNodeAllowLANAccess: Bool = true
    /// Unknown keys from `tailscale` (preserved across round trips).
    public var extra: [String: YAMLValue] = [:]

    public init() {}

    init(yaml: YAMLValue?) {
        guard let map = yaml?.objectValue else { return }
        enabled = map["enabled"]?.boolValue ?? false
        hostname = map["hostname"]?.stringValue ?? ""
        controlURL = map["control_url"]?.stringValue ?? ""
        magicDNS = map["magic_dns"]?.stringValue ?? ""
        defaultRanges = map["default_ranges"]?.boolValue ?? false
        routes = map["routes"]?.arrayValue?.compactMap(\.stringValue) ?? []
        acceptRoutes = map["accept_routes"]?.boolValue ?? false
        exitNodeMode = map["exit_node_mode"]?.stringValue ?? "off"
        exitNode = map["exit_node"]?.stringValue ?? ""
        exitNodeAllowLANAccess = map["exit_node_allow_lan_access"]?.boolValue ?? true
        let known: Set<String> = [
            "enabled", "hostname", "control_url", "magic_dns", "default_ranges",
            "routes", "accept_routes", "exit_node_mode", "exit_node",
            "exit_node_allow_lan_access",
            // Write-only / runtime-only legacy fields are never persisted.
            "auth_key", "session_id",
        ]
        extra = map.filter { !known.contains($0.key) }
    }

    func yaml() -> YAMLValue {
        var map: [String: YAMLValue] = extra
        map["enabled"] = .bool(enabled)
        map["hostname"] = .string(hostname)
        map["control_url"] = .string(controlURL)
        map["magic_dns"] = .string(magicDNS)
        map["default_ranges"] = .bool(defaultRanges)
        map["routes"] = .array(routes.map { .string($0) })
        map["accept_routes"] = .bool(acceptRoutes)
        map["exit_node_mode"] = .string(exitNodeMode)
        map["exit_node"] = .string(exitNode)
        map["exit_node_allow_lan_access"] = .bool(exitNodeAllowLANAccess)
        return .object(map)
    }
}

/// The user-facing application settings stored in `verge.yaml`.
///
/// Unknown keys are kept in `extra` so files written by other Clash Verge versions survive a round trip.
public struct VergeConfig: Equatable, Sendable {
    public var appLogLevel: String = "info"
    public var appLogMaxSize: Int = 128
    public var appLogMaxCount: Int = 8
    public var language: String = "en"
    public var themeMode: ThemeMode = .system
    public var trayEvent: String = "main_window"
    public var envType: String = "bash"
    public var startPage: String = "/"
    public var startupScript: String = ""
    public var trafficGraph: Bool = true
    public var enableMemoryUsage: Bool = true
    public var enableGroupIcon: Bool = true
    public var pauseRenderTrafficStatsOnBlur: Bool = true
    public var trayIcon: String = "monochrome"
    public var collapseNavbar: Bool = false
    public var enableTunMode: Bool = false
    public var enableAutoLaunch: Bool = false
    public var enableSilentStart: Bool = false
    public var enableSystemProxy: Bool = false
    public var enableDnsSettings: Bool = false
    /// Legacy-compatible per-profile DNS override switch.
    public var profileDnsSettings: [String: Bool] = [:]
    /// Confirmation digests for `profileDnsSettings`, keyed by profile UID.
    public var profileDnsConfirmations: [String: String] = [:]
    /// Unknown per-profile DNS keys preserved across round trips.
    public var profileDnsExtras: [String: [String: YAMLValue]] = [:]
    public var useDefaultBypass: Bool = true
    public var systemProxyBypass: String = ""
    public var proxyHost: String = "127.0.0.1"
    public var themeSetting: VergeThemeSettings = .init()
    public static let defaultWebUIList: [String] = [
        "https://metacubex.github.io/metacubexd/#/setup?hostname=%host&port=%port&secret=%secret",
        "https://yacd.metacubex.one/?hostname=%host&port=%port&secret=%secret",
        "https://board.zash.run.place/#/setup?hostname=%host&port=%port&secret=%secret",
    ]
    public var webUIList: [String] = VergeConfig.defaultWebUIList
    public var clashCore: String = "verge-mihomo"
    public var hotkeys: [String] = []
    public var enableGlobalHotkey: Bool = true
    public var homeCards: [String: Bool] = [:]
    public var autoCloseConnection: Bool = true
    public var autoSwitchSelectorGroup: Bool = true
    public var autoCheckUpdate: Bool = true
    public var defaultLatencyTest: String = ClashDefaults.latencyTestURL
    public var defaultLatencyTimeout: Int = ClashDefaults.latencyTimeout
    public var enableAutoDelayDetection: Bool = false
    public var autoDelayDetectionIntervalMinutes: Int = 10
    public var enableBuiltinEnhanced: Bool = true
    public var proxyLayoutColumn: Int = 0
    public var testList: [UnlockTestItem] = []
    public var autoLogClean: Int = 2
    public var enableAutoBackupSchedule: Bool = false
    public var autoBackupIntervalHours: Int = 24
    public var autoBackupOnChange: Bool = true
    public var vergeMixedPort: Int = ClashDefaults.mixedPort
    public var vergeSocksPort: Int = ClashDefaults.socksPort
    public var vergeSocksEnabled: Bool = false
    public var vergePort: Int = ClashDefaults.httpPort
    public var vergeHttpEnabled: Bool = false
    public var enableTraySpeed: Bool = false
    public var trayProxyGroupsDisplayMode: String = "default"
    public var trayInlineOutboundModes: Bool = false
    public var enableAutoLightWeightMode: Bool = false
    public var autoLightWeightMinutes: Int = 10
    public var enableHoverJumpNavigator: Bool = true
    public var hoverJumpNavigatorDelay: Int = 280
    public var enableExternalController: Bool = false
    public var webdavURL: String = ""
    public var webdavUsername: String = ""
    public var tailscale: TailscaleSettings = .init()
    public var extra: [String: YAMLValue] = [:]

    public init() {}

    public init(yaml: YAMLValue?) {
        guard let map = yaml?.objectValue else { return }
        func string(_ key: String, _ fallback: String) -> String { map[key]?.stringValue ?? fallback }
        func bool(_ key: String, _ fallback: Bool) -> Bool { map[key]?.boolValue ?? fallback }
        func int(_ key: String, _ fallback: Int) -> Int { map[key]?.intValue ?? fallback }

        appLogLevel = string("app_log_level", appLogLevel)
        appLogMaxSize = int("app_log_max_size", appLogMaxSize)
        appLogMaxCount = int("app_log_max_count", appLogMaxCount)
        language = string("language", language)
        themeMode = ThemeMode(rawValue: string("theme_mode", themeMode.rawValue)) ?? .system
        trayEvent = string("tray_event", trayEvent)
        envType = string("env_type", envType)
        startPage = string("start_page", startPage)
        if startPage == "/home" { startPage = "/" }
        startupScript = string("startup_script", startupScript)
        trafficGraph = bool("traffic_graph", trafficGraph)
        enableMemoryUsage = bool("enable_memory_usage", enableMemoryUsage)
        enableGroupIcon = bool("enable_group_icon", enableGroupIcon)
        pauseRenderTrafficStatsOnBlur = bool("pause_render_traffic_stats_on_blur", pauseRenderTrafficStatsOnBlur)
        trayIcon = string("tray_icon", trayIcon)
        collapseNavbar = bool("collapse_navbar", collapseNavbar)
        enableTunMode = bool("enable_tun_mode", enableTunMode)
        enableAutoLaunch = bool("enable_auto_launch", enableAutoLaunch)
        enableSilentStart = bool("enable_silent_start", enableSilentStart)
        enableSystemProxy = bool("enable_system_proxy", enableSystemProxy)
        enableDnsSettings = bool("enable_dns_settings", enableDnsSettings)
        if let values = map["profile_dns_settings"]?.objectValue {
            for (uid, value) in values {
                if let object = value.objectValue {
                    profileDnsSettings[uid] = object["enabled"]?.boolValue ?? false
                    if let confirmation = object["confirmation"]?.stringValue, !confirmation.isEmpty {
                        profileDnsConfirmations[uid] = confirmation
                    }
                    let extras = object.filter { $0.key != "enabled" && $0.key != "confirmation" }
                    if !extras.isEmpty { profileDnsExtras[uid] = extras }
                } else if let enabled = value.boolValue {
                    profileDnsSettings[uid] = enabled
                }
            }
        }
        useDefaultBypass = bool("use_default_bypass", useDefaultBypass)
        systemProxyBypass = string("system_proxy_bypass", systemProxyBypass)
        proxyHost = string("proxy_host", proxyHost)
        themeSetting = VergeThemeSettings(yaml: map["theme_setting"])
        webUIList = map["web_ui_list"]?.arrayValue?.compactMap(\.stringValue) ?? webUIList
        clashCore = string("clash_core", clashCore)
        if !["verge-mihomo", "verge-mihomo-alpha"].contains(clashCore) { clashCore = "verge-mihomo" }
        hotkeys = map["hotkeys"]?.arrayValue?.compactMap(\.stringValue) ?? hotkeys
        enableGlobalHotkey = bool("enable_global_hotkey", enableGlobalHotkey)
        if let cards = map["home_cards"]?.objectValue {
            homeCards = cards.compactMapValues(\.boolValue)
        }
        autoCloseConnection = bool("auto_close_connection", autoCloseConnection)
        autoSwitchSelectorGroup = bool("auto_switch_selector_group", autoSwitchSelectorGroup)
        autoCheckUpdate = bool("auto_check_update", autoCheckUpdate)
        defaultLatencyTest = string("default_latency_test", defaultLatencyTest)
        defaultLatencyTimeout = int("default_latency_timeout", defaultLatencyTimeout)
        enableAutoDelayDetection = bool("enable_auto_delay_detection", enableAutoDelayDetection)
        autoDelayDetectionIntervalMinutes = max(1, int("auto_delay_detection_interval_minutes", autoDelayDetectionIntervalMinutes))
        enableBuiltinEnhanced = bool("enable_builtin_enhanced", enableBuiltinEnhanced)
        proxyLayoutColumn = int("proxy_layout_column", proxyLayoutColumn)
        if let list = map["test_list"]?.arrayValue {
            testList = list.compactMap { value in
                guard let item = value.objectValue, let url = item["url"]?.stringValue else { return nil }
                return UnlockTestItem(
                    uid: item["uid"]?.stringValue ?? UUID().uuidString,
                    name: item["name"]?.stringValue ?? url,
                    icon: item["icon"]?.stringValue,
                    url: url
                )
            }
        }
        autoLogClean = int("auto_log_clean", autoLogClean)
        enableAutoBackupSchedule = bool("enable_auto_backup_schedule", enableAutoBackupSchedule)
        autoBackupIntervalHours = min(max(1, int("auto_backup_interval_hours", autoBackupIntervalHours)), 24 * 365)
        autoBackupOnChange = bool("auto_backup_on_change", autoBackupOnChange)
        vergeMixedPort = int("verge_mixed_port", vergeMixedPort)
        vergeSocksPort = int("verge_socks_port", vergeSocksPort)
        vergeSocksEnabled = bool("verge_socks_enabled", vergeSocksEnabled)
        vergePort = int("verge_port", vergePort)
        vergeHttpEnabled = bool("verge_http_enabled", vergeHttpEnabled)
        enableTraySpeed = bool("enable_tray_speed", enableTraySpeed)
        trayProxyGroupsDisplayMode = string("tray_proxy_groups_display_mode", trayProxyGroupsDisplayMode)
        trayInlineOutboundModes = bool("tray_inline_outbound_modes", trayInlineOutboundModes)
        enableAutoLightWeightMode = bool("enable_auto_light_weight_mode", enableAutoLightWeightMode)
        autoLightWeightMinutes = int("auto_light_weight_minutes", autoLightWeightMinutes)
        enableHoverJumpNavigator = bool("enable_hover_jump_navigator", enableHoverJumpNavigator)
        hoverJumpNavigatorDelay = int("hover_jump_navigator_delay", hoverJumpNavigatorDelay)
        enableExternalController = bool("enable_external_controller", enableExternalController)
        webdavURL = string("webdav_url", webdavURL)
        webdavUsername = string("webdav_username", webdavUsername)
        tailscale = TailscaleSettings(yaml: map["tailscale"])

        let known: Set<String> = [
            "app_log_level", "app_log_max_size", "app_log_max_count", "language", "theme_mode", "tray_event",
            "env_type", "start_page", "startup_script", "traffic_graph", "enable_memory_usage", "enable_group_icon",
            "pause_render_traffic_stats_on_blur", "tray_icon", "collapse_navbar", "enable_tun_mode",
            "enable_auto_launch", "enable_silent_start", "enable_system_proxy",
            "enable_dns_settings", "profile_dns_settings", "use_default_bypass",
            "system_proxy_bypass", "proxy_host",
            "theme_setting", "web_ui_list", "clash_core", "hotkeys", "enable_global_hotkey", "home_cards",
            "auto_close_connection", "auto_switch_selector_group", "auto_check_update", "default_latency_test",
            "default_latency_timeout", "enable_auto_delay_detection", "auto_delay_detection_interval_minutes",
            "enable_builtin_enhanced", "proxy_layout_column", "test_list", "auto_log_clean",
            "enable_auto_backup_schedule", "auto_backup_interval_hours", "auto_backup_on_change",
            "verge_mixed_port", "verge_socks_port", "verge_socks_enabled", "verge_port",
            "verge_http_enabled", "enable_tray_speed", "tray_proxy_groups_display_mode", "tray_inline_outbound_modes",
            "enable_auto_light_weight_mode", "auto_light_weight_minutes", "enable_hover_jump_navigator",
            "hover_jump_navigator_delay", "enable_external_controller", "webdav_url", "webdav_username",
            "webdav_password", "tailscale",
        ]
        extra = map.filter { !known.contains($0.key) }
    }

    public func yaml() -> YAMLValue {
        var map: [String: YAMLValue] = extra
        map["app_log_level"] = .string(appLogLevel)
        map["app_log_max_size"] = .int(appLogMaxSize)
        map["app_log_max_count"] = .int(appLogMaxCount)
        map["language"] = .string(language)
        map["theme_mode"] = .string(themeMode.rawValue)
        map["tray_event"] = .string(trayEvent)
        map["env_type"] = .string(envType)
        map["start_page"] = .string(startPage)
        map["startup_script"] = .string(startupScript)
        map["traffic_graph"] = .bool(trafficGraph)
        map["enable_memory_usage"] = .bool(enableMemoryUsage)
        map["enable_group_icon"] = .bool(enableGroupIcon)
        map["pause_render_traffic_stats_on_blur"] = .bool(pauseRenderTrafficStatsOnBlur)
        map["tray_icon"] = .string(trayIcon)
        map["collapse_navbar"] = .bool(collapseNavbar)
        map["enable_tun_mode"] = .bool(enableTunMode)
        map["enable_auto_launch"] = .bool(enableAutoLaunch)
        map["enable_silent_start"] = .bool(enableSilentStart)
        map["enable_system_proxy"] = .bool(enableSystemProxy)
        map["enable_dns_settings"] = .bool(enableDnsSettings)
        let dnsMap = profileDnsSettings.reduce(into: [String: YAMLValue]()) { result, pair in
            var entry = profileDnsExtras[pair.key] ?? [:]
            entry["enabled"] = .bool(pair.value)
            if let confirmation = profileDnsConfirmations[pair.key], !confirmation.isEmpty {
                entry["confirmation"] = .string(confirmation)
            } else {
                entry.removeValue(forKey: "confirmation")
            }
            result[pair.key] = .object(entry)
        }
        map["profile_dns_settings"] = .object(dnsMap)
        map["use_default_bypass"] = .bool(useDefaultBypass)
        map["system_proxy_bypass"] = .string(systemProxyBypass)
        map["proxy_host"] = .string(proxyHost)
        map["theme_setting"] = themeSetting.yaml()
        map["web_ui_list"] = .array(webUIList.map { .string($0) })
        map["clash_core"] = .string(clashCore)
        map["hotkeys"] = .array(hotkeys.map { .string($0) })
        map["enable_global_hotkey"] = .bool(enableGlobalHotkey)
        map["home_cards"] = .object(homeCards.mapValues { .bool($0) })
        map["auto_close_connection"] = .bool(autoCloseConnection)
        map["auto_switch_selector_group"] = .bool(autoSwitchSelectorGroup)
        map["auto_check_update"] = .bool(autoCheckUpdate)
        map["default_latency_test"] = .string(defaultLatencyTest)
        map["default_latency_timeout"] = .int(defaultLatencyTimeout)
        map["enable_auto_delay_detection"] = .bool(enableAutoDelayDetection)
        map["auto_delay_detection_interval_minutes"] = .int(autoDelayDetectionIntervalMinutes)
        map["enable_builtin_enhanced"] = .bool(enableBuiltinEnhanced)
        map["proxy_layout_column"] = .int(proxyLayoutColumn)
        map["test_list"] = .array(testList.map { item in
            var entry: [String: YAMLValue] = ["uid": .string(item.uid), "name": .string(item.name), "url": .string(item.url)]
            if let icon = item.icon { entry["icon"] = .string(icon) }
            return .object(entry)
        })
        map["auto_log_clean"] = .int(autoLogClean)
        map["enable_auto_backup_schedule"] = .bool(enableAutoBackupSchedule)
        map["auto_backup_interval_hours"] = .int(autoBackupIntervalHours)
        map["auto_backup_on_change"] = .bool(autoBackupOnChange)
        map["verge_mixed_port"] = .int(vergeMixedPort)
        map["verge_socks_port"] = .int(vergeSocksPort)
        map["verge_socks_enabled"] = .bool(vergeSocksEnabled)
        map["verge_port"] = .int(vergePort)
        map["verge_http_enabled"] = .bool(vergeHttpEnabled)
        map["enable_tray_speed"] = .bool(enableTraySpeed)
        map["tray_proxy_groups_display_mode"] = .string(trayProxyGroupsDisplayMode)
        map["tray_inline_outbound_modes"] = .bool(trayInlineOutboundModes)
        map["enable_auto_light_weight_mode"] = .bool(enableAutoLightWeightMode)
        map["auto_light_weight_minutes"] = .int(autoLightWeightMinutes)
        map["enable_hover_jump_navigator"] = .bool(enableHoverJumpNavigator)
        map["hover_jump_navigator_delay"] = .int(hoverJumpNavigatorDelay)
        map["enable_external_controller"] = .bool(enableExternalController)
        map["webdav_url"] = .string(webdavURL)
        map["webdav_username"] = .string(webdavUsername)
        map["tailscale"] = tailscale.yaml()
        return .object(map)
    }

    public mutating func setDNSOverride(enabled: Bool, profileUID: String?) {
        if let profileUID {
            profileDnsSettings[profileUID] = enabled
            if !enabled {
                profileDnsConfirmations.removeValue(forKey: profileUID)
            }
        } else {
            enableDnsSettings = enabled
        }
    }

    /// Sets the override switch together with a confirmation digest. Passing a
    /// `nil` confirmation clears any previously saved confirmation.
    public mutating func setDNSOverride(enabled: Bool, profileUID: String?, confirmation: String?) {
        if let profileUID {
            profileDnsSettings[profileUID] = enabled
            if enabled, let confirmation, !confirmation.isEmpty {
                profileDnsConfirmations[profileUID] = confirmation
            } else {
                profileDnsConfirmations.removeValue(forKey: profileUID)
            }
        } else {
            enableDnsSettings = enabled
        }
    }

    public func dnsOverrideEnabled(for profileUID: String?) -> Bool {
        if let profileUID, let saved = profileDnsSettings[profileUID] { return saved }
        return enableDnsSettings
    }

    public func dnsConfirmation(for profileUID: String?) -> String? {
        guard let profileUID, !profileUID.isEmpty else { return nil }
        return profileDnsConfirmations[profileUID]
    }

    /// Computes the old Clash Verge DNS override confirmation digest for a
    /// profile's provider DNS fields (`nameserver-policy`, etc.).
    public static func dnsOverrideSource(profileUID: String, profileConfig: YAMLValue) -> String? {
        guard let dns = profileConfig["dns"]?.objectValue else { return nil }
        let fields = ["proxy-server-nameserver", "proxy-server-nameserver-policy", "nameserver-policy"]
        var selected: [String: YAMLValue] = [:]
        for key in fields {
            guard let value = dns[key] else { continue }
            let nonempty: Bool
            switch value {
            case .array(let values):
                nonempty = !values.isEmpty
            case .object(let values):
                nonempty = !values.isEmpty
            case .string(let text):
                nonempty = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            default:
                nonempty = false
            }
            if nonempty { selected[key] = value }
        }
        guard !selected.isEmpty else { return nil }
        guard let canonical = CanonicalJSONWriter.string(.object(selected)) else { return nil }
        var data = Data()
        data.append(contentsOf: profileUID.utf8)
        data.append(0)
        data.append(contentsOf: canonical.utf8)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", Int($0)) }.joined()
    }

    /// True when the saved confirmation matches the profile's current DNS
    /// fields. Profiles without an identifier cannot be bound to a digest.
    /// When the profile no longer defines any provider DNS fields (`source == nil`),
    /// a stale confirmation must not disable an enabled override.
    public func authorizesDNSOverride(profileUID: String?, profileConfig: YAMLValue?) -> Bool {
        guard let profileUID, !profileUID.isEmpty, let profileConfig else { return true }
        guard let source = Self.dnsOverrideSource(profileUID: profileUID, profileConfig: profileConfig) else {
            return true
        }
        return source == profileDnsConfirmations[profileUID]
    }

    /// Resolves the effective DNS override state including confirmation checks.
    public func effectiveDNSOverrideEnabled(for profileUID: String?, profileConfig: YAMLValue?) -> Bool {
        guard dnsOverrideEnabled(for: profileUID) else { return false }
        return authorizesDNSOverride(profileUID: profileUID, profileConfig: profileConfig)
    }

    /// Confirms the current provider DNS fields and enables the override.
    /// When the profile defines no provider DNS fields, there is nothing to bind
    /// to a digest: enable the override and clear any stale confirmation.
    @discardableResult
    public mutating func confirmDNSOverride(profileUID: String, profileConfig: YAMLValue) -> String? {
        guard let source = Self.dnsOverrideSource(profileUID: profileUID, profileConfig: profileConfig) else {
            profileDnsSettings[profileUID] = true
            profileDnsConfirmations.removeValue(forKey: profileUID)
            return nil
        }
        profileDnsSettings[profileUID] = true
        profileDnsConfirmations[profileUID] = source
        return source
    }

    /// Reconciles saved DNS override state with the profile. If the provider DNS
    /// fields changed since confirmation, the override is disabled and its stale
    /// confirmation cleared (matching old Clash Verge startup protection).
    /// If the profile no longer has provider DNS fields, keep the override enabled
    /// and clear any stale confirmation instead of disabling it.
    @discardableResult
    public mutating func reconcileDNSOverride(profileUID: String, profileConfig: YAMLValue) -> Bool {
        guard dnsOverrideEnabled(for: profileUID) else {
            if profileDnsSettings[profileUID] != nil {
                profileDnsConfirmations.removeValue(forKey: profileUID)
            }
            return false
        }
        let source = Self.dnsOverrideSource(profileUID: profileUID, profileConfig: profileConfig)
        guard let source else {
            profileDnsSettings[profileUID] = true
            profileDnsConfirmations.removeValue(forKey: profileUID)
            return true
        }
        if source == profileDnsConfirmations[profileUID] {
            return true
        }
        profileDnsSettings[profileUID] = false
        profileDnsConfirmations.removeValue(forKey: profileUID)
        return false
    }
}

/// Compact canonical JSON used by the DNS override digest. Keys are sorted by
/// UTF-8 bytes recursively to match serde_json's sorted object output.
private enum CanonicalJSONWriter {
    static func string(_ value: YAMLValue) -> String? {
        switch value {
        case .null:
            return "null"
        case .bool(let flag):
            return flag ? "true" : "false"
        case .int(let number):
            return String(number)
        case .double(let number):
            guard number.isFinite else { return nil }
            return String(number)
        case .string(let text):
            return quoted(text)
        case .array(let items):
            var parts: [String] = []
            parts.reserveCapacity(items.count)
            for item in items {
                guard let encoded = string(item) else { return nil }
                parts.append(encoded)
            }
            return "[" + parts.joined(separator: ",") + "]"
        case .object(let map):
            let keys = map.keys.sorted { lhs, rhs in
                Array(lhs.utf8).lexicographicallyPrecedes(Array(rhs.utf8))
            }
            var parts: [String] = []
            parts.reserveCapacity(keys.count)
            for key in keys {
                guard let item = map[key], let encoded = string(item) else { return nil }
                parts.append(quoted(key) + ":" + encoded)
            }
            return "{" + parts.joined(separator: ",") + "}"
        }
    }

    private static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00...0x1F:
                out += String(format: "\\u%04x", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }
}

// MARK: - Clash core configuration

/// A lossless dictionary-backed view of the app-managed mihomo settings (`config.yaml`).
public struct ClashConfig: Equatable, Sendable {
    public var mapping: [String: YAMLValue]

    public init(mapping: [String: YAMLValue] = [:]) {
        self.mapping = mapping
    }

    public init(yaml: YAMLValue?) {
        var values = Self.template().mapping
        if let incoming = yaml?.objectValue {
            for (key, value) in incoming { values[key] = value }
        }
        self.mapping = values
        normalise()
    }

    public static func defaultControllerUnixSocketPath() -> String {
        URL(fileURLWithPath: FileManager.default.temporaryDirectory.path, isDirectory: true)
            .appendingPathComponent("verge-mihomo.sock")
            .path
    }

    private static func defaultControllerCORS() -> [String: YAMLValue] {
        [
            "allow-private-network": .bool(true),
            "allow-origins": .array([
                .string("tauri://localhost"),
                .string("http://tauri.localhost"),
                .string("https://yacd.metacubex.one"),
                .string("https://metacubex.github.io"),
                .string("https://board.zash.run.place"),
            ]),
        ]
    }

    public static func template() -> ClashConfig {
        return ClashConfig(mapping: [
            "mixed-port": .int(ClashDefaults.mixedPort),
            "socks-port": .int(ClashDefaults.socksPort),
            "port": .int(ClashDefaults.httpPort),
            "log-level": .string("info"),
            "allow-lan": .bool(false),
            "ipv6": .bool(true),
            "mode": .string(ClashMode.rule.rawValue),
            "external-controller": .string(ClashDefaults.controllerAddress),
            "external-controller-unix": .string(Self.defaultControllerUnixSocketPath()),
            "external-controller-cors": .object(defaultControllerCORS()),
            "secret": .string(Self.randomSecret()),
            "unified-delay": .bool(true),
        ])
    }

    private static func randomSecret() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(20).description
    }

    public subscript(key: String) -> YAMLValue? {
        get { mapping[key] }
        set { mapping[key] = newValue }
    }

    public subscript(bool key: String) -> Bool {
        get { mapping[key]?.boolValue ?? false }
        set { mapping[key] = .bool(newValue) }
    }

    public subscript(int key: String) -> Int {
        get { mapping[key]?.intValue ?? 0 }
        set { mapping[key] = .int(newValue) }
    }

    public subscript(string key: String) -> String {
        get { mapping[key]?.stringValue ?? "" }
        set { mapping[key] = .string(newValue) }
    }

    public var mixedPort: Int {
        get { Self.validPort(mapping["mixed-port"]?.intValue, fallback: ClashDefaults.mixedPort) }
        set { mapping["mixed-port"] = .int(Self.validPort(newValue, fallback: ClashDefaults.mixedPort)) }
    }
    public var socksPort: Int {
        get { Self.validPort(mapping["socks-port"]?.intValue, fallback: ClashDefaults.socksPort) }
        set { mapping["socks-port"] = .int(Self.validPort(newValue, fallback: ClashDefaults.socksPort)) }
    }
    public var httpPort: Int {
        get { Self.validPort(mapping["port"]?.intValue, fallback: ClashDefaults.httpPort) }
        set { mapping["port"] = .int(Self.validPort(newValue, fallback: ClashDefaults.httpPort)) }
    }
    public var mode: ClashMode {
        get { ClashMode(rawValue: (mapping["mode"]?.stringValue ?? "rule").lowercased()) ?? .rule }
        set { self[string: "mode"] = newValue.rawValue }
    }
    public var logLevel: String {
        get { mapping["log-level"]?.stringValue ?? "info" }
        set { self[string: "log-level"] = newValue }
    }
    public var allowLan: Bool {
        get { mapping["allow-lan"]?.boolValue ?? false }
        set { self[bool: "allow-lan"] = newValue }
    }
    public var ipv6: Bool {
        get { mapping["ipv6"]?.boolValue ?? true }
        set { self[bool: "ipv6"] = newValue }
    }
    public var unifiedDelay: Bool {
        get { mapping["unified-delay"]?.boolValue ?? true }
        set { self[bool: "unified-delay"] = newValue }
    }
    public var secret: String {
        get { mapping["secret"]?.stringValue ?? mapping["secret"]?.intValue.map(String.init) ?? "" }
        set { self[string: "secret"] = newValue }
    }
    public var externalController: String {
        get {
            let raw = mapping["external-controller"]?.stringValue ?? ""
            return Self.normalizedControllerValue(raw)
        }
        set { self[string: "external-controller"] = Self.normalizedControllerValue(newValue) }
    }
    /// Parses `host:port`, `:port`, `[ipv6]:port` or an unbracketed `ipv6:port`.
    /// Returns nil for malformed addresses, invalid ports, or host characters that
    /// could confuse URL construction.
    public static func parseControllerAddress(_ raw: String) -> (host: String, port: Int)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("://"), !trimmed.contains("/"), !trimmed.contains("?"), !trimmed.contains("#"), !trimmed.contains("@") else { return nil }
        var host = ""
        var portText = ""
        if trimmed.hasPrefix("[") {
            guard let close = trimmed.firstIndex(of: "]") else { return nil }
            host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let rest = trimmed[trimmed.index(after: close)...]
            guard rest.hasPrefix(":"), !host.isEmpty else { return nil }
            portText = String(rest.dropFirst())
        } else if trimmed.hasPrefix(":") {
            host = ClashDefaults.controllerHost
            portText = String(trimmed.dropFirst())
        } else {
            guard let colon = trimmed.lastIndex(of: ":") else { return nil }
            host = String(trimmed[..<colon])
            portText = String(trimmed[trimmed.index(after: colon)...])
            if host.isEmpty { host = ClashDefaults.controllerHost }
        }
        guard !portText.isEmpty, portText.allSatisfy(\.isNumber), let port = Int(portText), (1...65535).contains(port) else { return nil }
        guard !host.contains(where: { $0.isWhitespace }) else { return nil }
        guard Self.isValidControllerHost(host) else { return nil }
        return (host, port)
    }

    private static func isValidControllerHost(_ host: String) -> Bool {
        guard !host.isEmpty else { return false }
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return true }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 { return true }
        return false
    }

    static func normalizedControllerValue(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ClashDefaults.controllerAddress }
        let candidate = trimmed.hasPrefix(":") ? "\(ClashDefaults.controllerHost)\(trimmed)" : trimmed
        guard let parsed = parseControllerAddress(candidate) else { return ClashDefaults.controllerAddress }
        return normalizedControllerAddress(host: parsed.host, port: parsed.port)
    }

    public static func normalizedControllerAddress(host: String, port: Int) -> String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    public var controllerHost: String {
        let value = mapping["external-controller"]?.stringValue ?? ClashDefaults.controllerAddress
        let host = Self.parseControllerAddress(value)?.host ?? ClashDefaults.controllerHost
        return (host.isEmpty || host == "0.0.0.0" || host == "::" || host == "[::]") ? ClashDefaults.controllerHost : host
    }
    public var controllerPort: Int {
        let value = mapping["external-controller"]?.stringValue ?? ClashDefaults.controllerAddress
        return Self.parseControllerAddress(value)?.port ?? ClashDefaults.controllerPort
    }

    public func yaml() -> YAMLValue { .object(mapping) }

    public mutating func normalise() {
        mapping["mixed-port"] = .int(Self.normalizedPortValue(mapping["mixed-port"], fallback: ClashDefaults.mixedPort))
        mapping["socks-port"] = .int(Self.normalizedPortValue(mapping["socks-port"], fallback: ClashDefaults.socksPort))
        mapping["port"] = .int(Self.normalizedPortValue(mapping["port"], fallback: ClashDefaults.httpPort))
        let rawController = mapping["external-controller"]?.stringValue ?? ""
        mapping["external-controller"] = .string(Self.normalizedControllerValue(rawController))
        if mapping["external-controller-unix"]?.stringValue?.isEmpty ?? true {
            mapping["external-controller-unix"] = .string(Self.defaultControllerUnixSocketPath())
        }
        if mapping["external-controller-cors"] == nil || mapping["external-controller-cors"]?.isNull == true {
            mapping["external-controller-cors"] = .object(Self.defaultControllerCORS())
        }
        let existingSecret = mapping["secret"]?.stringValue ?? mapping["secret"]?.intValue.map(String.init)
        if existingSecret?.isEmpty ?? true {
            mapping["secret"] = .string(Self.randomSecret())
        }
        if mapping["mode"] == nil { mapping["mode"] = .string(ClashMode.rule.rawValue) }
        if mapping["allow-lan"] == nil { mapping["allow-lan"] = .bool(false) }
        if mapping["ipv6"] == nil { mapping["ipv6"] = .bool(true) }
        if mapping["unified-delay"] == nil { mapping["unified-delay"] = .bool(true) }
        if mapping["log-level"] == nil { mapping["log-level"] = .string("info") }
    }

    static func normalizedPortValue(_ value: YAMLValue?, fallback: Int) -> Int {
        guard let value else { return fallback }
        switch value {
        case .int(let port):
            return (1...65535).contains(port) ? port : fallback
        case .string(let text):
            guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let port = Int(text), (1...65535).contains(port) else { return fallback }
            return port
        default:
            return fallback
        }
    }

    private static func validPort(_ value: Int?, fallback: Int) -> Int {
        guard let value, (1...65535).contains(value) else { return fallback }
        return value
    }
}

// MARK: - Profiles

public struct ProfileExtra: Equatable, Sendable {
    /// Keeps `upload + download` and `total - used` comfortably inside `Int` even for
    /// hostile subscription headers or hand-edited `profiles.yaml` files.
    public static let maxUsageValue = 1_000_000_000_000_000_000
    public static let maxExpireValue = 32_503_680_000 // year 3000

    public var upload: Int = 0
    public var download: Int = 0
    public var total: Int = 0
    public var expire: Int = 0

    public init(upload: Int = 0, download: Int = 0, total: Int = 0, expire: Int = 0) {
        self.upload = min(max(0, upload), Self.maxUsageValue)
        self.download = min(max(0, download), Self.maxUsageValue)
        self.total = min(max(0, total), Self.maxUsageValue)
        self.expire = min(max(0, expire), Self.maxExpireValue)
    }

    init(yaml: YAMLValue?) {
        let map = yaml?.objectValue ?? [:]
        self.init(
            upload: map["upload"]?.intValue ?? 0,
            download: map["download"]?.intValue ?? 0,
            total: map["total"]?.intValue ?? 0,
            expire: map["expire"]?.intValue ?? 0
        )
    }

    func yaml() -> YAMLValue {
        .object([
            "upload": .int(upload), "download": .int(download), "total": .int(total), "expire": .int(expire),
        ])
    }
}

public struct ProfileOption: Equatable, Sendable {
    public var userAgent: String?
    public var withProxy: Bool?
    public var selfProxy: Bool?
    public var updateInterval: Int?
    public var timeoutSeconds: Int?
    public var acceptInvalidCerts: Bool?
    public var allowAutoUpdate: Bool?
    public var merge: String?
    public var script: String?
    public var rules: String?
    public var proxies: String?
    public var groups: String?

    public init() {}

    public func companionUID(_ kind: ProfileCompanionKind) -> String? {
        switch kind {
        case .merge: return merge
        case .script: return script
        case .rules: return rules
        case .proxies: return proxies
        case .groups: return groups
        }
    }

    init(yaml: YAMLValue?) {
        guard let map = yaml?.objectValue else { return }
        userAgent = map["user_agent"]?.stringValue
        withProxy = map["with_proxy"]?.boolValue
        selfProxy = map["self_proxy"]?.boolValue
        updateInterval = map["update_interval"]?.intValue.map { min(max(0, $0), ProfileUpdateLimits.maxIntervalMinutes) }
        timeoutSeconds = map["timeout_seconds"]?.intValue
        acceptInvalidCerts = map["danger_accept_invalid_certs"]?.boolValue
        allowAutoUpdate = map["allow_auto_update"]?.boolValue
        merge = map["merge"]?.stringValue
        script = map["script"]?.stringValue
        rules = map["rules"]?.stringValue
        proxies = map["proxies"]?.stringValue
        groups = map["groups"]?.stringValue
    }

    func yaml() -> YAMLValue {
        var map: [String: YAMLValue] = [:]
        if let userAgent { map["user_agent"] = .string(userAgent) }
        if let withProxy { map["with_proxy"] = .bool(withProxy) }
        if let selfProxy { map["self_proxy"] = .bool(selfProxy) }
        if let updateInterval { map["update_interval"] = .int(updateInterval) }
        if let timeoutSeconds { map["timeout_seconds"] = .int(timeoutSeconds) }
        if let acceptInvalidCerts { map["danger_accept_invalid_certs"] = .bool(acceptInvalidCerts) }
        if let allowAutoUpdate { map["allow_auto_update"] = .bool(allowAutoUpdate) }
        if let merge { map["merge"] = .string(merge) }
        if let script { map["script"] = .string(script) }
        if let rules { map["rules"] = .string(rules) }
        if let proxies { map["proxies"] = .string(proxies) }
        if let groups { map["groups"] = .string(groups) }
        return .object(map)
    }
}

public enum ProfileCompanionKind: String, CaseIterable, Sendable {
    case merge, script, rules, proxies, groups
}

public struct ProfileItem: Equatable, Sendable, Identifiable {
    public var uid: String
    public var type: ProfileItemType
    public var name: String
    public var file: String?
    public var desc: String?
    public var url: String?
    public var selected: [String: String]
    public var extra: ProfileExtra?
    public var updated: Int?
    public var option: ProfileOption?
    public var home: String?
    /// Unknown keys from `profiles.yaml` (for example legacy `proxy_chains`).
    public var unknownFields: [String: YAMLValue] = [:]

    public var id: String { uid }

    public init(uid: String, type: ProfileItemType, name: String) {
        self.uid = uid
        self.type = type
        self.name = name
        self.selected = [:]
    }

    init(yaml: YAMLValue) {
        let map = yaml.objectValue ?? [:]
        uid = map["uid"]?.stringValue ?? UUID().uuidString
        type = ProfileItemType(rawValue: (map["type"]?.stringValue ?? "").lowercased()) ?? .local
        name = map["name"]?.stringValue ?? "Profile"
        if let rawFile = map["file"]?.stringValue, ConfigStore.isSafeProfileFileName(rawFile) {
            file = rawFile
        } else {
            file = nil
        }
        desc = map["desc"]?.stringValue
        url = map["url"]?.stringValue
        selected = [:]
        if let selections = map["selected"]?.arrayValue {
            for entry in selections {
                if let group = entry.objectValue?["name"]?.stringValue, let now = entry.objectValue?["now"]?.stringValue {
                    selected[group] = now
                }
            }
        }
        extra = map["extra"] == nil ? nil : ProfileExtra(yaml: map["extra"])
        updated = map["updated"]?.intValue
        option = map["option"] == nil ? nil : ProfileOption(yaml: map["option"])
        home = map["home"]?.stringValue
        let known: Set<String> = ["uid", "type", "name", "file", "desc", "url", "selected", "extra", "updated", "option", "home"]
        unknownFields = map.filter { !known.contains($0.key) }
    }

    func yaml() -> YAMLValue {
        var map: [String: YAMLValue] = unknownFields
        map["uid"] = .string(uid)
        map["type"] = .string(type.rawValue)
        map["name"] = .string(name)
        if let file { map["file"] = .string(file) }
        if let desc { map["desc"] = .string(desc) }
        if let url { map["url"] = .string(url) }
        if !selected.isEmpty {
            map["selected"] = .array(selected.map { .object(["name": .string($0.key), "now": .string($0.value)]) })
        }
        if let extra { map["extra"] = extra.yaml() }
        if let updated { map["updated"] = .int(updated) }
        if let option { map["option"] = option.yaml() }
        if let home { map["home"] = .string(home) }
        return .object(map)
    }

    public var isUserProfile: Bool { type == .remote || type == .local }
}

public struct ProfileIndex: Equatable, Sendable {
    public var current: String?
    public var items: [ProfileItem]
    public var extra: [String: YAMLValue] = [:]

    public init(current: String? = nil, items: [ProfileItem] = []) {
        self.current = current
        self.items = items
    }

    public init(yaml: YAMLValue?) {
        let map = yaml?.objectValue ?? [:]
        current = map["current"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        items = map["items"]?.arrayValue?.map(ProfileItem.init(yaml:)) ?? []
        extra = map.filter { $0.key != "current" && $0.key != "items" }
    }

    public func yaml() -> YAMLValue {
        var map = extra
        if let current { map["current"] = .string(current) }
        map["items"] = .array(items.map { $0.yaml() })
        return .object(map)
    }

    public var userProfiles: [ProfileItem] { items.filter(\.isUserProfile) }
    public var currentProfile: ProfileItem? { items.first { $0.uid == current && $0.isUserProfile } }
    public func item(uid: String) -> ProfileItem? { items.first { $0.uid == uid } }
    public func companion(for profile: ProfileItem, kind: ProfileCompanionKind) -> ProfileItem? {
        guard let companionUID = profile.option?.companionUID(kind) else { return nil }
        return items.first { $0.uid == companionUID }
    }
}

// MARK: - Runtime configuration

public struct RenderedRuntimeConfig: Sendable {
    public let config: YAMLValue
    public let yaml: String
    public let scriptLogs: [String: [ScriptLogEntry]]
    public let discardedKeys: [String]

    public init(config: YAMLValue, yaml: String, scriptLogs: [String: [ScriptLogEntry]] = [:], discardedKeys: [String] = []) {
        self.config = config
        self.yaml = yaml
        self.scriptLogs = scriptLogs
        self.discardedKeys = discardedKeys
    }
}

public struct ScriptLogEntry: Equatable, Sendable {
    public let level: String
    public let message: String
    public init(level: String, message: String) {
        self.level = level
        self.message = message
    }
}

public struct ScriptError: Error, LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct AppError: Error, LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public init(_ error: Error) { self.message = error.localizedDescription }
    public var errorDescription: String? { message }
}
