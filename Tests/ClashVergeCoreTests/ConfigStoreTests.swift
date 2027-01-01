import XCTest
import Foundation
import Darwin
import CryptoKit
@testable import ClashVergeCore

final class ConfigStoreTests: XCTestCase {
    private func makeTemp() throws -> (AppPaths, ConfigStore) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("clash-verge-tests-\(UUID().uuidString)", isDirectory: true)
        let paths = AppPaths(home: url, isDevelopment: true)
        return (paths, ConfigStore(paths: paths))
    }

    func testBootstrapCreatesDefaultFilesAndCompanions() throws {
        let (paths, store) = try makeTemp()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        try store.bootstrap()

        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.configFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.clashFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.profilesFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.profileFile(named: "Merge.yaml").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.profileFile(named: "Script.js").path))

        let profiles = store.loadProfiles()
        XCTAssertNotNil(profiles.item(uid: "Merge"))
        XCTAssertNotNil(profiles.item(uid: "Script"))
        XCTAssertNil(profiles.current)
    }

    func testVergeConfigRoundTripPreservesUnknownKeys() throws {
        let yaml = """
        # existing settings
        app_log_level: debug
        theme_mode: dark
        language: zh
        enable_system_proxy: true
        verge_mixed_port: 7890
        custom_future_option: keep-me
        nested_unknown:
          answer: 42
        test_list:
          - uid: test-1
            name: Example
            url: https://example.com
        """
        let parsed = try YAMLValue.parse(yaml)
        let config = VergeConfig(yaml: parsed)
        XCTAssertEqual(config.appLogLevel, "debug")
        XCTAssertEqual(config.themeMode, .dark)
        XCTAssertEqual(config.language, "zh")
        XCTAssertTrue(config.enableSystemProxy)
        XCTAssertEqual(config.vergeMixedPort, 7890)
        XCTAssertEqual(config.testList.count, 1)
        XCTAssertEqual(config.testList.first?.uid, "test-1")
        XCTAssertEqual(config.extra["custom_future_option"]?.stringValue, "keep-me")
        XCTAssertEqual(config.extra["nested_unknown"]?["answer"]?.intValue, 42)

        let encoded = config.yaml()
        let reparsed = VergeConfig(yaml: encoded)
        XCTAssertEqual(reparsed.appLogLevel, "debug")
        XCTAssertEqual(reparsed.themeMode, .dark)
        XCTAssertEqual(reparsed.extra["custom_future_option"]?.stringValue, "keep-me")
        XCTAssertEqual(reparsed.testList.first?.url, "https://example.com")
        XCTAssertNil(reparsed.yaml().objectValue?["webdav_password"])
    }

    func testLegacyVergeGuardPacAndRedirKeysRoundTripWithoutDefaults() throws {
        let legacyYAML = """
        enable_proxy_guard: true
        proxy_guard_duration: 45
        proxy_auto_config: true
        pac_file_content: "function FindProxyForURL() { return 'PROXY 127.0.0.1:7897'; }"
        enable_bypass_check: false
        verge_redir_port: 7895
        verge_redir_enabled: true
        enable_system_proxy: true
        proxy_host: 127.0.0.1
        enable_tun_mode: true
        verge_mixed_port: 7897
        """
        let legacyKeys: [String: YAMLValue] = [
            "enable_proxy_guard": .bool(true),
            "proxy_guard_duration": .int(45),
            "proxy_auto_config": .bool(true),
            "pac_file_content": .string("function FindProxyForURL() { return 'PROXY 127.0.0.1:7897'; }"),
            "enable_bypass_check": .bool(false),
            "verge_redir_port": .int(7895),
            "verge_redir_enabled": .bool(true),
        ]
        let config = VergeConfig(yaml: try YAMLValue.parse(legacyYAML))
        for (key, value) in legacyKeys {
            XCTAssertEqual(config.extra[key], value, key)
        }
        XCTAssertTrue(config.enableSystemProxy)
        XCTAssertEqual(config.proxyHost, "127.0.0.1")
        XCTAssertTrue(config.enableTunMode)
        XCTAssertEqual(config.vergeMixedPort, 7897)

        let encoded = try XCTUnwrap(config.yaml().objectValue)
        for (key, value) in legacyKeys {
            XCTAssertEqual(encoded[key], value, key)
        }
        let reparsed = VergeConfig(yaml: config.yaml())
        for (key, value) in legacyKeys {
            XCTAssertEqual(reparsed.extra[key], value, key)
        }
        XCTAssertEqual(reparsed.yaml().objectValue?["enable_system_proxy"], .bool(true))
        XCTAssertEqual(reparsed.yaml().objectValue?["verge_mixed_port"], .int(7897))

        // Fresh and missing-key configs must not synthesize the retired keys.
        let fresh = try XCTUnwrap(VergeConfig().yaml().objectValue)
        let minimal = try XCTUnwrap(VergeConfig(yaml: try YAMLValue.parse("language: en\n")).yaml().objectValue)
        for key in legacyKeys.keys {
            XCTAssertNil(fresh[key], key)
            XCTAssertNil(minimal[key], key)
        }
    }

    func testVergeDNSSettingsArePerProfile() {
        var config = VergeConfig()
        config.enableDnsSettings = false
        XCTAssertFalse(config.dnsOverrideEnabled(for: "p1"))
        config.setDNSOverride(enabled: true, profileUID: "p1")
        XCTAssertTrue(config.dnsOverrideEnabled(for: "p1"))
        XCTAssertFalse(config.dnsOverrideEnabled(for: "p2"))
        config.setDNSOverride(enabled: false, profileUID: nil)
        XCTAssertFalse(config.dnsOverrideEnabled(for: "other"))
        XCTAssertTrue(config.dnsOverrideEnabled(for: "p1"))
    }

    func testClashConfigDefaultsAndRoundTrip() throws {
        let (paths, store) = try makeTemp()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        try store.bootstrap()

        var config = store.loadClash()
        XCTAssertEqual(config.mixedPort, 7897)
        XCTAssertEqual(config.socksPort, 7898)
        XCTAssertEqual(config.httpPort, 7899)
        XCTAssertEqual(config.mode, .rule)
        XCTAssertEqual(config.controllerPort, 9097)
        XCTAssertNil(config.mapping["tun"])
        XCTAssertNil(config.mapping["redir-port"])
        XCTAssertNil(config.mapping["tproxy-port"])
        XCTAssertEqual(config.secret.count, 20)
        XCTAssertTrue(config.ipv6)
        XCTAssertTrue(config.unifiedDelay)

        config.allowLan = true
        config.mode = .global
        config["custom-list"] = .array([.string("a"), .int(2), .bool(true)])
        try store.saveClash(config)

        let reloaded = store.loadClash()
        XCTAssertTrue(reloaded.allowLan)
        XCTAssertNil(reloaded.mapping["tun"])
        XCTAssertNil(reloaded.mapping["redir-port"])
        XCTAssertNil(reloaded.mapping["tproxy-port"])
        XCTAssertEqual(reloaded.mode, .global)
        XCTAssertEqual(reloaded["custom-list"]?.arrayValue?.count, 3)
        XCTAssertEqual(reloaded.secret, config.secret)
    }

    func testLegacyClashConfigPreservesTunRedirAndTproxyKeysOnDisk() throws {
        let (paths, store) = try makeTemp()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        try store.bootstrap()

        // New installations do not generate legacy TUN/redir/tproxy defaults.
        let bootstrapped = try YAMLValue.parse(String(contentsOf: paths.clashFile, encoding: .utf8))
        XCTAssertNil(bootstrapped["tun"])
        XCTAssertNil(bootstrapped["redir-port"])
        XCTAssertNil(bootstrapped["tproxy-port"])

        let legacyYAML = """
        mixed-port: 7897
        redir-port: 7895
        tproxy-port: 7893
        tun:
          enable: true
          stack: gvisor
          auto-route: true
          strict-route: false
          auto-detect-interface: true
          dns-hijack:
            - "any:53"
          mtu: 1400
          device: utun7
        """
        let legacy = try YAMLValue.parse(legacyYAML)
        try legacyYAML.write(to: paths.clashFile, atomically: false, encoding: .utf8)

        let loaded = try store.loadClash()
        XCTAssertEqual(loaded.mapping["redir-port"], .int(7895))
        XCTAssertEqual(loaded.mapping["tproxy-port"], .int(7893))
        XCTAssertEqual(loaded.mapping["tun"], legacy["tun"])
        try store.saveClash(loaded)

        let raw = try YAMLValue.parse(String(contentsOf: paths.clashFile, encoding: .utf8))
        XCTAssertEqual(raw["redir-port"], legacy["redir-port"])
        XCTAssertEqual(raw["tproxy-port"], legacy["tproxy-port"])
        XCTAssertEqual(raw["tun"], legacy["tun"])

        // New-style configs also never grow those legacy keys on save.
        let minimal = ClashConfig(yaml: try YAMLValue.parse("mixed-port: 7897\n"))
        XCTAssertNil(minimal.mapping["tun"])
        XCTAssertNil(minimal.mapping["redir-port"])
        XCTAssertNil(minimal.mapping["tproxy-port"])
    }

    func testProfileIndexRoundTrip() throws {
        let yaml = """
        current: R1
        items:
          - uid: Merge
            type: merge
            file: Merge.yaml
          - uid: R1
            type: remote
            name: Provider
            file: R1.yaml
            url: https://example.com/sub
            updated: 1700000000
            option:
              update_interval: 1440
              allow_auto_update: true
              self_proxy: true
              merge: m1
              script: s1
            extra:
              upload: 10
              download: 20
              total: 100
              expire: 1800000000
            selected:
              - name: Proxy
                now: Node A
        """
        let index = ProfileIndex(yaml: try YAMLValue.parse(yaml))
        XCTAssertEqual(index.current, "R1")
        XCTAssertEqual(index.items.count, 2)
        let remote = try XCTUnwrap(index.currentProfile)
        XCTAssertEqual(remote.name, "Provider")
        XCTAssertEqual(remote.option?.updateInterval, 1440)
        XCTAssertEqual(remote.option?.selfProxy, true)
        XCTAssertEqual(remote.extra?.total, 100)
        XCTAssertEqual(remote.selected["Proxy"], "Node A")
        XCTAssertEqual(index.yaml()["current"]?.stringValue, "R1")
        let reparsed = ProfileIndex(yaml: index.yaml())
        XCTAssertEqual(reparsed.currentProfile?.selected["Proxy"], "Node A")
    }

    func testAtomicWriteAndProfileFileHelpers() throws {
        let (paths, store) = try makeTemp()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        try store.bootstrap()
        try store.writeProfileFile("sample.yaml", contents: "proxies: []\n")
        XCTAssertEqual(try store.readProfileFile("sample.yaml"), "proxies: []\n")
        store.deleteProfileFile("sample.yaml")
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.profileFile(named: "sample.yaml").path))
        let merged = try store.makeCompanion(.merge)
        XCTAssertNotNil(merged.file)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.profileFile(named: merged.file!).path))
    }

    private func permissions(of url: URL) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return ((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
    }

    func testNestedThemeTailscaleAndDNSConfirmationsRoundTrip() throws {
        let yaml = """
        theme_setting:
          primary_color: "#112233"
          css_injection: ".verge { color: red; }"
          future_theme_key:
            nested: true
        tailscale:
          enabled: true
          hostname: node-a
          control_url: https://control.example.com
          magic_dns: tail.example
          default_ranges: true
          routes:
            - 10.0.0.0/8
            - fd00::/8
          exit_node_mode: fallback
          exit_node: 100.64.0.1
          exit_node_allow_lan_access: false
          future_tailscale_key: kept
        profile_dns_settings:
          p1:
            enabled: true
            confirmation: digest-p1
            preserved_extra:
              nested: yes
          p2:
            enabled: false
            confirmation: digest-p2
          legacy_bool: true
        """
        let parsed = VergeConfig(yaml: try YAMLValue.parse(yaml))
        XCTAssertEqual(parsed.themeSetting.cssInjection, ".verge { color: red; }")
        XCTAssertEqual(parsed.themeSetting.extra["future_theme_key"]?.objectValue?["nested"]?.boolValue, true)
        XCTAssertEqual(parsed.tailscale.controlURL, "https://control.example.com")
        XCTAssertEqual(parsed.tailscale.magicDNS, "tail.example")
        XCTAssertEqual(parsed.tailscale.defaultRanges, true)
        XCTAssertEqual(parsed.tailscale.routes, ["10.0.0.0/8", "fd00::/8"])
        XCTAssertEqual(parsed.tailscale.acceptRoutes, false)
        XCTAssertEqual(parsed.tailscale.exitNodeAllowLANAccess, false)
        XCTAssertEqual(parsed.tailscale.extra["future_tailscale_key"]?.stringValue, "kept")
        XCTAssertEqual(parsed.profileDnsSettings["p1"], true)
        XCTAssertEqual(parsed.profileDnsSettings["p2"], false)
        XCTAssertEqual(parsed.profileDnsSettings["legacy_bool"], true)
        XCTAssertEqual(parsed.profileDnsConfirmations["p1"], "digest-p1")
        XCTAssertEqual(parsed.profileDnsConfirmations["p2"], "digest-p2")
        XCTAssertNil(parsed.profileDnsConfirmations["legacy_bool"])
        XCTAssertEqual(parsed.profileDnsExtras["p1"]?["preserved_extra"]?.objectValue?["nested"]?.stringValue, "yes")

        let encoded = parsed.yaml()
        let dnsMap = try XCTUnwrap(encoded["profile_dns_settings"]?.objectValue)
        XCTAssertEqual(dnsMap["p1"]?.objectValue?["confirmation"]?.stringValue, "digest-p1")
        XCTAssertEqual(dnsMap["p1"]?.objectValue?["preserved_extra"]?.objectValue?["nested"]?.stringValue, "yes")
        XCTAssertEqual(dnsMap["p2"]?.objectValue?["confirmation"]?.stringValue, "digest-p2")
        XCTAssertNil(dnsMap["legacy_bool"]?.objectValue?["confirmation"])

        let reparsed = VergeConfig(yaml: encoded)
        XCTAssertEqual(reparsed.themeSetting.cssInjection, ".verge { color: red; }")
        XCTAssertEqual(reparsed.themeSetting.extra["future_theme_key"]?.objectValue?["nested"]?.boolValue, true)
        XCTAssertEqual(reparsed.tailscale.controlURL, "https://control.example.com")
        XCTAssertEqual(reparsed.tailscale.magicDNS, "tail.example")
        XCTAssertEqual(reparsed.tailscale.defaultRanges, true)
        XCTAssertEqual(reparsed.tailscale.routes, ["10.0.0.0/8", "fd00::/8"])
        XCTAssertEqual(reparsed.tailscale.acceptRoutes, false)
        XCTAssertEqual(reparsed.tailscale.exitNodeAllowLANAccess, false)
        XCTAssertEqual(reparsed.tailscale.extra["future_tailscale_key"]?.stringValue, "kept")
        XCTAssertEqual(reparsed.profileDnsConfirmations["p1"], "digest-p1")
        XCTAssertEqual(reparsed.profileDnsConfirmations["p2"], "digest-p2")
        XCTAssertEqual(reparsed.profileDnsExtras["p1"]?["preserved_extra"]?.objectValue?["nested"]?.stringValue, "yes")

        // Missing old fields get the legacy defaults.
        let defaults = TailscaleSettings(yaml: try YAMLValue.parse("enabled: true\n"))
        XCTAssertFalse(defaults.acceptRoutes)
        XCTAssertTrue(defaults.exitNodeAllowLANAccess)
        XCTAssertEqual(defaults.controlURL, "")
        XCTAssertEqual(defaults.routes, [])
        XCTAssertTrue(TailscaleSettings().acceptRoutes == false)
        let explicitRoutes = TailscaleSettings(yaml: try YAMLValue.parse("accept_routes: true\nexit_node_allow_lan_access: false\n"))
        XCTAssertTrue(explicitRoutes.acceptRoutes)
        XCTAssertFalse(explicitRoutes.exitNodeAllowLANAccess)
    }

    func testClashConfigTemplateAndPortControllerNormalisation() throws {
        let template = ClashConfig.template()
        let cors = try XCTUnwrap(template.mapping["external-controller-cors"]?.objectValue)
        XCTAssertEqual(cors["allow-private-network"]?.boolValue, true)
        XCTAssertFalse(cors["allow-origins"]?.arrayValue?.isEmpty ?? true)
        XCTAssertFalse(template.mapping["external-controller-unix"]?.stringValue?.isEmpty ?? true)
        XCTAssertNil(template.mapping["tun"])
        XCTAssertNil(template.mapping["redir-port"])
        XCTAssertNil(template.mapping["tproxy-port"])

        let parsed = ClashConfig(yaml: try YAMLValue.parse("""
        mixed-port: 0
        socks-port: 70000
        port: "abc"
        redir-port: "7895"
        external-controller: "  :9099  "
        secret: ""
        """))
        XCTAssertEqual(parsed.mapping["mixed-port"], .int(7897))
        XCTAssertEqual(parsed.mapping["socks-port"], .int(7898))
        XCTAssertEqual(parsed.mapping["port"], .int(7899))
        // Legacy redir-port values are preserved as-is for round trips.
        XCTAssertEqual(parsed.mapping["redir-port"], .string("7895"))
        XCTAssertEqual(parsed.mapping["external-controller"]?.stringValue, "127.0.0.1:9099")
        XCTAssertEqual(parsed.controllerHost, "127.0.0.1")
        XCTAssertEqual(parsed.controllerPort, 9099)
        XCTAssertEqual(parsed.secret.count, 20)

        let numericString = ClashConfig(yaml: try YAMLValue.parse("mixed-port: \"9999\"\n"))
        XCTAssertEqual(numericString.mixedPort, 9999)
        XCTAssertEqual(numericString.mapping["mixed-port"], .int(9999))
        let zeroString = ClashConfig(yaml: try YAMLValue.parse("port: \"0\"\n"))
        XCTAssertEqual(zeroString.mapping["port"], .int(7899))
        let tooBig = ClashConfig(yaml: try YAMLValue.parse("redir-port: 65536\n"))
        XCTAssertEqual(tooBig.mapping["redir-port"], .int(65536))

        let invalidController = ClashConfig(yaml: try YAMLValue.parse("external-controller: not-an-address\n"))
        XCTAssertEqual(invalidController.mapping["external-controller"]?.stringValue, "127.0.0.1:9097")
        XCTAssertEqual(invalidController.controllerHost, "127.0.0.1")
        XCTAssertEqual(invalidController.controllerPort, 9097)
        let badPortController = ClashConfig(yaml: try YAMLValue.parse("external-controller: \"127.0.0.1:70000\"\n"))
        XCTAssertEqual(badPortController.mapping["external-controller"]?.stringValue, "127.0.0.1:9097")
        let ipv6Controller = ClashConfig(yaml: try YAMLValue.parse("external-controller: \"[::1]:9191\"\n"))
        XCTAssertEqual(ipv6Controller.mapping["external-controller"]?.stringValue, "[::1]:9191")
        XCTAssertEqual(ipv6Controller.controllerHost, "::1")
        XCTAssertEqual(ipv6Controller.controllerPort, 9191)
        XCTAssertNil(ClashConfig.parseControllerAddress("localhost:9097"))
        XCTAssertNil(ClashConfig.parseControllerAddress("badhost:9097"))
    }

    func testAtomicWritePermissionsSymlinkRejectionAndTempCleanup() throws {
        let (paths, store) = try makeTemp()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        try store.bootstrap()

        for directory in [paths.home, paths.profilesDirectory, paths.logsDirectory, paths.iconsDirectory, paths.coreDirectory, paths.backupsDirectory] {
            XCTAssertEqual(try permissions(of: directory), 0o700, "directory mode: \(directory.path)")
        }
        for file in [paths.configFile, paths.clashFile, paths.profilesFile] {
            XCTAssertEqual(try permissions(of: file), 0o600, "file mode: \(file.path)")
        }
        XCTAssertEqual(try permissions(of: paths.profileFile(named: "Merge.yaml")), 0o600)
        XCTAssertEqual(try permissions(of: paths.profileFile(named: "Script.js")), 0o600)

        // Replacing an existing file normalises its permissions to 0600.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: paths.configFile.path)
        try store.saveVerge(VergeConfig())
        XCTAssertEqual(try permissions(of: paths.configFile), 0o600)
        XCTAssertEqual(try String(contentsOf: paths.configFile, encoding: .utf8).contains("theme_mode"), true)

        // A symlink destination is refused and its target is untouched.
        let outside = paths.home.appendingPathComponent("outside.yaml")
        try "outside-original\n".write(to: outside, atomically: false, encoding: .utf8)
        try FileManager.default.removeItem(at: paths.profilesFile)
        try FileManager.default.createSymbolicLink(at: paths.profilesFile, withDestinationURL: outside)
        XCTAssertThrowsError(try store.saveProfiles(ProfileIndex()))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: paths.profilesFile.path), outside.path)
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "outside-original\n")
        let homeEntries = try FileManager.default.contentsOfDirectory(atPath: paths.home.path)
        XCTAssertFalse(homeEntries.contains { $0.contains(".tmp-") })

        // Refusing a directory target cleans up the temporary file.
        let directoryTarget = paths.profilesDirectory.appendingPathComponent("directory-target")
        try FileManager.default.createDirectory(at: directoryTarget, withIntermediateDirectories: true)
        XCTAssertThrowsError(try ConfigStore.atomicWrite("should not replace", to: directoryTarget))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directoryTarget.path))
        let profileEntries = try FileManager.default.contentsOfDirectory(atPath: paths.profilesDirectory.path)
        XCTAssertFalse(profileEntries.contains { $0.contains(".tmp-") })
    }

    func testAppPathsDevelopmentDetectionAndCoreLookupSafety() throws {
        XCTAssertFalse(AppPaths.resolveDevelopment(environment: ["CLASH_VERGE_HOME": ""], runningInAppBundle: true, isDebugBuild: false))
        XCTAssertTrue(AppPaths.resolveDevelopment(environment: ["CLASH_VERGE_HOME": "/tmp/custom"], runningInAppBundle: true, isDebugBuild: false))
        XCTAssertTrue(AppPaths.resolveDevelopment(environment: ["CLASH_VERGE_DEV": "1"], runningInAppBundle: true, isDebugBuild: false))
        XCTAssertTrue(AppPaths.resolveDevelopment(environment: [:], runningInAppBundle: true, isDebugBuild: true))
        XCTAssertFalse(AppPaths.resolveDevelopment(environment: [:], runningInAppBundle: true, isDebugBuild: false))
        XCTAssertTrue(AppPaths.resolveDevelopment(environment: [:], runningInAppBundle: false, isDebugBuild: false))

        if ProcessInfo.processInfo.environment["CLASH_VERGE_CORE"] == nil {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("app-paths-extra-\(UUID().uuidString)", isDirectory: true)
            let home = root.appendingPathComponent("home", isDirectory: true)
            let cwd = root.appendingPathComponent("cwd", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let bin = cwd.appendingPathComponent("bin", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let fake = bin.appendingPathComponent("verge-mihomo")
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/echo"), to: fake)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

            let previousDirectory = FileManager.default.currentDirectoryPath
            XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath(cwd.path))
            defer { FileManager.default.changeCurrentDirectoryPath(previousDirectory) }

            let devPaths = AppPaths(home: home, isDevelopment: true)
            XCTAssertEqual(
                devPaths.locateCore(named: "verge-mihomo")?.resolvingSymlinksInPath().path,
                fake.resolvingSymlinksInPath().path
            )
            let releasePaths = AppPaths(home: home, isDevelopment: false)
            let releaseLocation = releasePaths.locateCore(named: "verge-mihomo")
            XCTAssertNotEqual(
                releaseLocation?.resolvingSymlinksInPath().path,
                fake.resolvingSymlinksInPath().path,
                "release lookup must not search the working directory"
            )

            // Release lookup also ignores PATH entries.
            let pathDir = root.appendingPathComponent("pathbin", isDirectory: true)
            try FileManager.default.createDirectory(at: pathDir, withIntermediateDirectories: true)
            let pathFake = pathDir.appendingPathComponent("mihomo")
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/echo"), to: pathFake)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pathFake.path)
            let oldPath = getenv("PATH").map { String(cString: $0) }
            setenv("PATH", pathDir.path, 1)
            defer {
                if let oldPath {
                    setenv("PATH", oldPath, 1)
                } else {
                    unsetenv("PATH")
                }
            }
            let releaseWithPath = releasePaths.locateCore(named: "verge-mihomo")
            XCTAssertNotEqual(
                releaseWithPath?.resolvingSymlinksInPath().path,
                pathFake.resolvingSymlinksInPath().path,
                "release lookup must not search PATH entries"
            )

            // Directories are not executable candidates even if modes look executable.
            let coreDir = releasePaths.coreDirectory
            try FileManager.default.createDirectory(at: coreDir.appendingPathComponent("mihomo"), withIntermediateDirectories: true)
            let regular = coreDir.appendingPathComponent("verge-mihomo")
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/echo"), to: regular)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: regular.path)
            let located = try XCTUnwrap(releasePaths.locateCore(named: "verge-mihomo"))
            XCTAssertEqual(located.resolvingSymlinksInPath().path, regular.resolvingSymlinksInPath().path)
            XCTAssertFalse(SecureFileSystem.isRegularExecutableFile(coreDir.appendingPathComponent("mihomo")))
            XCTAssertTrue(SecureFileSystem.isRegularExecutableFile(regular))
        }
    }

    func testFileLoggerRotationPermissionsLevelAndTailReads() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("file-logger-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("logs", isDirectory: true).appendingPathComponent("latest.log")
        let logger = FileLogger(fileURL: logURL, maxBytes: 220, maxFiles: 3, level: "info")
        let padding = String(repeating: "x", count: 40)
        for index in 0..<60 {
            logger.log(level: "info", category: "Test", message: "message-\(index)-\(padding)")
        }
        logger.log(level: "debug", category: "Test", message: "hidden-debug")

        let recent = logger.recentLines(limit: 3)
        XCTAssertGreaterThan(recent.count, 0)
        XCTAssertLessThanOrEqual(recent.count, 3)
        XCTAssertTrue(recent.last?.contains("message-59-") ?? false, "\(recent)")
        XCTAssertTrue(recent.allSatisfy { !$0.contains("hidden-debug") })

        let directory = logURL.deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("latest") }
        XCTAssertLessThanOrEqual(files.count, 3, "\(files)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path))
        XCTAssertEqual(try permissions(of: logURL), 0o600)
        XCTAssertEqual(try permissions(of: directory), 0o700)
        for backupName in files {
            let content = try String(contentsOf: directory.appendingPathComponent(backupName), encoding: .utf8)
            XCTAssertFalse(content.contains("hidden-debug"))
        }

        // maxSize/maxCount initializer labels also work.
        let alternate = FileLogger(
            fileURL: root.appendingPathComponent("alt/alt.log"),
            maxSize: 256,
            maxCount: 2,
            level: "error"
        )
        alternate.log(level: "info", category: "Test", message: "dropped-info")
        alternate.log(level: "error", category: "Test", message: "kept-error")
        let alternateLines = alternate.recentLines()
        XCTAssertEqual(alternateLines.count, 1)
        XCTAssertTrue(alternateLines.first?.contains("kept-error") ?? false)

        // recentLines returns only the requested tail even from a large log file.
        let tailLogger = FileLogger(fileURL: root.appendingPathComponent("tail.log"), maxBytes: 10_000_000, maxFiles: 2, level: "info")
        for index in 0..<250 {
            tailLogger.log(level: "info", category: "Tail", message: "tail-line-\(index)")
        }
        let tail = tailLogger.recentLines(limit: 4)
        XCTAssertEqual(tail.count, 4)
        XCTAssertTrue(tail[0].hasSuffix("tail-line-246"))
        XCTAssertTrue(tail[3].hasSuffix("tail-line-249"))
    }

    func testFileLoggerBoundedQueueDropsExcessMessages() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("file-logger-queue-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("bounded.log")
        let logger = FileLogger(fileURL: logURL, maxBytes: 64, maxFiles: 2, level: "info", maxPending: 1)
        for index in 0..<5_000 {
            logger.log(level: "info", category: "Flood", message: "entry-\(index)-\(String(repeating: "y", count: 32))")
        }
        XCTAssertGreaterThan(logger.droppedMessageCount(), 0)
        XCTAssertNotNil(logger.recentLines(limit: 5).last)
    }

    func testFileLoggerClearReconfigureAndCleanup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("file-logger-control-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("dynamic.log")
        let logger = FileLogger(fileURL: logURL, maxBytes: 10_000, maxFiles: 3, level: "info")

        logger.log(level: "info", category: "Test", message: "first-line")
        XCTAssertTrue(logger.recentLines(limit: 10).contains { $0.contains("first-line") })
        logger.log(level: "debug", category: "Test", message: "hidden-before")
        XCTAssertFalse(logger.recentLines(limit: 10).contains { $0.contains("hidden-before") })

        logger.clear()
        XCTAssertTrue(logger.recentLines(limit: 10).isEmpty)
        XCTAssertEqual(try permissions(of: logURL), 0o600)

        logger.log(level: "info", category: "Test", message: "after-clear")
        let afterClear = logger.recentLines(limit: 10)
        XCTAssertEqual(afterClear.count, 1)
        XCTAssertTrue(afterClear[0].contains("after-clear"))

        logger.reconfigure(level: "debug", maxBytes: 300, maxFiles: 2)
        XCTAssertEqual(logger.level, "debug")
        logger.log(level: "debug", category: "Test", message: "debug-visible")
        XCTAssertTrue(logger.recentLines(limit: 10).contains { $0.contains("debug-visible") })

        logger.reconfigure(level: "error")
        logger.log(level: "info", category: "Test", message: "info-hidden-after")
        XCTAssertFalse(logger.recentLines(limit: 50).contains { $0.contains("info-hidden-after") })
        logger.log(level: "error", category: "Test", message: "error-visible")
        XCTAssertTrue(logger.recentLines(limit: 10).last?.contains("error-visible") ?? false)

        logger.reconfigure(level: "info", maxBytes: 160, maxFiles: 2)
        let padding = String(repeating: "z", count: 50)
        for index in 0..<20 {
            logger.log(level: "info", category: "Rotate", message: "rot-\(index)-\(padding)")
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("dynamic") }
        XCTAssertLessThanOrEqual(files.count, 2, "\(files)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path))
        XCTAssertTrue(logger.recentLines(limit: 2).last?.contains("rot-19-") ?? false)

        logger.clear()
        XCTAssertTrue(logger.recentLines().isEmpty)

        let oldBackup = root.appendingPathComponent("dynamic.1.log")
        let freshBackup = root.appendingPathComponent("dynamic.2.log")
        try "old\n".write(to: oldBackup, atomically: false, encoding: .utf8)
        try "fresh\n".write(to: freshBackup, atomically: false, encoding: .utf8)
        let oldDate = Date(timeIntervalSinceNow: -10 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldBackup.path)
        XCTAssertEqual(logger.cleanupOldLogs(keepDays: 5, now: Date()), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldBackup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshBackup.path))
        XCTAssertEqual(logger.cleanupOldLogs(keepDays: 0, now: Date()), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshBackup.path))
    }

    func testLegacyWebDAVFieldsDecrypt() throws {
        let (paths, store) = try makeTemp()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        try paths.ensureDirectories()
        let key = Data((0..<32).map { UInt8($0) })
        try key.write(to: paths.home.appendingPathComponent(LegacyWebDAVCrypto.keyFileName))

        func encrypted(_ plaintext: String) throws -> String {
            let json = YAMLValue.string(plaintext).jsonString
            let nonce = try AES.GCM.Nonce(data: Data(repeating: 0xAB, count: 12))
            let sealed = try AES.GCM.seal(Data(json.utf8), using: SymmetricKey(data: key), nonce: nonce)
            return try XCTUnwrap(sealed.combined).base64EncodedString()
        }

        let encryptedURL = try encrypted("https://dav.example.com/backups")
        let encryptedUsername = try encrypted("alice")
        let encryptedPassword = try encrypted("s3cret-password")
        let yaml = """
        webdav_url: \(encryptedURL)
        webdav_username: \(encryptedUsername)
        webdav_password: \(encryptedPassword)
        language: zh
        """
        try yaml.write(to: paths.configFile, atomically: false, encoding: .utf8)
        let migrated = try store.migrateLegacyWebDAVFields()
        XCTAssertEqual(migrated.url, "https://dav.example.com/backups")
        XCTAssertEqual(migrated.username, "alice")
        XCTAssertEqual(migrated.password, "s3cret-password")
        XCTAssertEqual(migrated.decryptedFields, Set(["webdav_url", "webdav_username", "webdav_password"]))
        XCTAssertTrue(migrated.failedFields.isEmpty)

        // Wrong key does not leak ciphertext as a password or URL.
        let wrong = try store.migrateLegacyWebDAVFields(key: Data(repeating: 0, count: 32))
        XCTAssertNil(wrong.password)
        XCTAssertNil(wrong.url)
        XCTAssertTrue(wrong.failedFields.contains("webdav_password"))

        // Plaintext fields are returned untouched.
        let plainYAML = """
        webdav_url: https://dav.example.com
        webdav_username: bob
        webdav_password: plainpass
        """
        try plainYAML.write(to: paths.configFile, atomically: false, encoding: .utf8)
        let plain = try store.migrateLegacyWebDAVFields()
        XCTAssertEqual(plain.url, "https://dav.example.com")
        XCTAssertEqual(plain.username, "bob")
        XCTAssertEqual(plain.password, "plainpass")
        XCTAssertTrue(plain.decryptedFields.isEmpty)
        XCTAssertTrue(plain.failedFields.isEmpty)
    }

    func testSaveClashNormalisesPersistedValues() throws {
        let (paths, store) = try makeTemp()
        defer { try? FileManager.default.removeItem(at: paths.home) }
        try store.bootstrap()
        try store.saveClash(ClashConfig(mapping: [
            "mixed-port": .string("not-a-port"),
            "socks-port": .int(0),
            "external-controller": .string("bad-controller"),
        ]))
        let raw = try YAMLValue.parse(String(contentsOf: paths.clashFile, encoding: .utf8))
        XCTAssertEqual(raw["mixed-port"], .int(7897))
        XCTAssertEqual(raw["socks-port"], .int(7898))
        XCTAssertEqual(raw["external-controller"]?.stringValue, "127.0.0.1:9097")
        XCTAssertEqual(raw["external-controller-unix"]?.stringValue?.isEmpty, false)
        XCTAssertNotNil(raw["external-controller-cors"]?.objectValue?["allow-origins"])
        XCTAssertNil(raw["tun"])
        XCTAssertNil(raw["redir-port"])
        XCTAssertNil(raw["tproxy-port"])
    }

}
