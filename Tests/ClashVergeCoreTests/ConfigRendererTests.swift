import Foundation
import XCTest
import Darwin
@testable import ClashVergeCore

final class ConfigRendererTests: XCTestCase {
    private func parseYAML(_ text: String) throws -> YAMLValue {
        try YAMLValue.parse(text)
    }

    private func baseProfile() throws -> YAMLValue {
        try parseYAML("""
        mixed-port: 9999
        socks-port: 7891
        port: 7890
        redir-port: 7892
        tproxy-port: 7893
        mode: rule
        log-level: debug
        allow-lan: false
        ipv6: true
        external-controller: 0.0.0.0:9090
        secret: profile-secret
        proxies:
          - name: p1
            type: ss
            server: 1.1.1.1
            port: 443
            cipher: aes-128-gcm
            password: x
          - name: p2
            type: ss
            server: 2.2.2.2
            port: 443
            cipher: aes-128-gcm
            password: x
          - name: p3
            type: ss
            server: 3.3.3.3
            port: 443
            cipher: aes-128-gcm
            password: x
        proxy-groups:
          - name: G1
            type: select
            proxies: [p1, p2, DIRECT]
          - name: G2
            type: url-test
            proxies: [p1, p3]
        rules:
          - MATCH,DIRECT
        dns:
          enable: true
          enhanced-mode: fake-ip
          nameserver: [9.9.9.9]
          nameserver-policy:
            old.example: 8.8.8.8
          fallback-filter:
            geoip: true
            domain: [old.example]
        hosts:
          old.example: 192.0.2.1
        tun:
          mtu: 1400
          stack: gvisor
        """)
    }

    // MARK: Defaults and ports

    func testDefaultsPortsClashMergeAndYAMLOutput() throws {
        let clash = ClashConfig.template()
        let input = RuntimeRenderInput(
            profileConfig: try baseProfile(),
            profileName: "Test Profile",
            clashConfig: clash,
            verge: VergeConfig()
        )
        let rendered = try ConfigRenderer.render(input)
        let config = try XCTUnwrap(rendered.config.objectValue)
        XCTAssertEqual(config["mixed-port"]?.intValue, 7897)
        XCTAssertNil(config["socks-port"])
        XCTAssertNil(config["port"])
        XCTAssertNil(config["redir-port"])
        XCTAssertNil(config["tproxy-port"])
        XCTAssertEqual(config["external-controller"]?.stringValue, "")
        XCTAssertEqual(config["secret"]?.stringValue, clash.secret)
        XCTAssertEqual(config["mode"]?.stringValue, "rule")
        XCTAssertEqual(config["log-level"]?.stringValue, "info")
        XCTAssertEqual(config["allow-lan"]?.boolValue, false)
        XCTAssertEqual(config["ipv6"]?.boolValue, true)
        // Legacy TUN keys from profiles and config.yaml are never written to runtime config.
        XCTAssertEqual(config["tun"], .object(["enable": .bool(false)]))
        XCTAssertNil(config["tun"]?.objectValue?["stack"])
        XCTAssertNil(config["tun"]?.objectValue?["mtu"])
        XCTAssertNil(clash.mapping["tun"])
        XCTAssertNil(clash.mapping["redir-port"])
        XCTAssertEqual(config["dns"]?.objectValue?["enable"]?.boolValue, true)
        XCTAssertEqual(config["dns"]?.objectValue?["enhanced-mode"]?.stringValue, "fake-ip")

        let reparsed = try YAMLValue.parse(rendered.yaml)
        XCTAssertEqual(reparsed, rendered.config)
        XCTAssertTrue(rendered.yaml.contains("proxies:"))

        var verge = VergeConfig()
        verge.vergeSocksEnabled = true
        verge.vergeHttpEnabled = true
        verge.enableExternalController = true
        var modifiedClash = clash
        modifiedClash.mapping["socks-port"] = .int(7898)
        modifiedClash.mapping["port"] = .int(7899)
        modifiedClash.mapping["redir-port"] = .int(7895)
        modifiedClash.mapping["tproxy-port"] = .int(7893)
        modifiedClash.mapping["tun"] = .object([
            "enable": .bool(true),
            "stack": .string("gvisor"),
            "mtu": .int(1280),
        ])
        let enabledInput = RuntimeRenderInput(
            profileConfig: try baseProfile(),
            profileName: "Test Profile",
            clashConfig: modifiedClash,
            verge: verge
        )
        let enabledRendered = try ConfigRenderer.render(enabledInput)
        let enabled = try XCTUnwrap(enabledRendered.config.objectValue)
        XCTAssertEqual(enabled["socks-port"]?.intValue, 7898)
        XCTAssertEqual(enabled["port"]?.intValue, 7899)
        XCTAssertNil(enabled["redir-port"])
        XCTAssertNil(enabled["tproxy-port"])
        XCTAssertEqual(enabled["tun"], .object(["enable": .bool(false)]))
        XCTAssertEqual(enabled["external-controller"]?.stringValue, modifiedClash.externalController)

        // Disabled listeners are removed even when the app config does not mention them.
        let sparseClash = ClashConfig(mapping: ["mixed-port": .int(7897), "mode": .string("rule")])
        let sparseRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try baseProfile(),
            profileName: "Sparse",
            clashConfig: sparseClash,
            verge: VergeConfig()
        ))
        let sparse = try XCTUnwrap(sparseRendered.config.objectValue)
        XCTAssertNil(sparse["socks-port"])
        XCTAssertNil(sparse["port"])
        XCTAssertNil(sparse["redir-port"])
        XCTAssertNil(sparse["tproxy-port"])
    }

    // MARK: TUN and DNS defaults

    func testTunEnableUsesNetworkExtensionDNSListenerAndDisablesMihomoTUN() throws {
        var verge = VergeConfig()
        verge.enableTunMode = true
        let profile = try parseYAML("proxies: []\nipv6: true\ndns:\n  enhanced-mode: fake-ip\n")
        let rendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: profile,
            profileName: "Tun",
            clashConfig: ClashConfig.template(),
            verge: verge
        ))
        let config = try XCTUnwrap(rendered.config.objectValue)
        let dns = try XCTUnwrap(config["dns"]?.objectValue)
        XCTAssertEqual(dns["enable"]?.boolValue, true)
        XCTAssertEqual(dns["ipv6"]?.boolValue, true)
        XCTAssertEqual(dns["enhanced-mode"]?.stringValue, "fake-ip")
        XCTAssertEqual(dns["fake-ip-range"]?.stringValue, "198.18.0.1/16")
        XCTAssertEqual(dns["fake-ip-range6"]?.stringValue, "2001:2::0/64")
        XCTAssertEqual(dns["listen"]?.stringValue, "127.0.0.1:10553")
        let tun = try XCTUnwrap(config["tun"]?.objectValue)
        // The Network Extension intercepts traffic; mihomo must never create its own utun.
        XCTAssertEqual(config["tun"], .object(["enable": .bool(false)]))
        XCTAssertEqual(tun["enable"]?.boolValue, false)
        XCTAssertNil(tun["mtu"])
        XCTAssertNil(tun["dns-mode"])

        // A custom DNS listener port is honored for development builds.
        let customPort = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: profile,
            profileName: "Tun",
            clashConfig: ClashConfig.template(),
            verge: verge,
            networkExtensionDNSPort: 10554
        ))
        XCTAssertEqual(customPort.config.objectValue?["dns"]?.objectValue?["listen"]?.stringValue, "127.0.0.1:10554")

        // IPv6 disabled: no fake-ip-range6.
        let noIPv6 = try parseYAML("proxies: []\n")
        var ipv4Clash = ClashConfig.template()
        ipv4Clash.mapping["ipv6"] = .bool(false)
        let noIPv6Rendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: noIPv6,
            profileName: "Tun",
            clashConfig: ipv4Clash,
            verge: verge
        ))
        let noIPv6Config = try XCTUnwrap(noIPv6Rendered.config.objectValue)
        XCTAssertEqual(noIPv6Config["dns"]?.objectValue?["enable"]?.boolValue, true)
        XCTAssertEqual(noIPv6Config["dns"]?.objectValue?["ipv6"]?.boolValue, false)
        XCTAssertEqual(noIPv6Config["dns"]?.objectValue?["enhanced-mode"]?.stringValue, "fake-ip")
        XCTAssertEqual(noIPv6Config["dns"]?.objectValue?["fake-ip-range"]?.stringValue, "198.18.0.1/16")
        XCTAssertNil(noIPv6Config["dns"]?.objectValue?["fake-ip-range6"])
        XCTAssertEqual(noIPv6Config["dns"]?.objectValue?["listen"]?.stringValue, "127.0.0.1:10553")

        // Deliberate redir-host setup keeps its DNS settings but still gets the local listener.
        let redirHost = try parseYAML("dns:\n  enable: false\n  enhanced-mode: redir-host\n")
        let redirRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: redirHost,
            profileName: "Tun",
            clashConfig: ClashConfig.template(),
            verge: verge
        ))
        let redirConfig = try XCTUnwrap(redirRendered.config.objectValue)
        let redirDNS = try XCTUnwrap(redirConfig["dns"]?.objectValue)
        XCTAssertEqual(redirDNS["enable"]?.boolValue, false)
        XCTAssertEqual(redirDNS["enhanced-mode"]?.stringValue, "redir-host")
        XCTAssertNil(redirDNS["fake-ip-range"])
        XCTAssertNil(redirDNS["fake-ip-range6"])
        XCTAssertNil(redirDNS["listen"])
        XCTAssertEqual(redirConfig["tun"], .object(["enable": .bool(false)]))

        // TUN off leaves DNS untouched and still never enables mihomo's TUN.
        let dnsDisabled = try parseYAML("dns:\n  enable: false\n")
        let offRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: dnsDisabled,
            profileName: "NoTun",
            clashConfig: ClashConfig.template(),
            verge: VergeConfig()
        ))
        let offConfig = try XCTUnwrap(offRendered.config.objectValue)
        XCTAssertEqual(offConfig["dns"]?.objectValue?["enable"]?.boolValue, false)
        XCTAssertNil(offConfig["dns"]?.objectValue?["listen"])
        XCTAssertEqual(offConfig["tun"], .object(["enable": .bool(false)]))

        // Legacy tun keys are stripped even when present in the profile and clash config.
        let existingTun = try parseYAML("tun:\n  enable: true\n  stack: gvisor\n  auto-route: false\n  mtu: 1400\n")
        let minimalClash = ClashConfig(mapping: ["tun": .object(["enable": .bool(true)])])
        let existingRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: existingTun,
            profileName: "Tun Keys",
            clashConfig: minimalClash,
            verge: verge
        ))
        let existingConfig = try XCTUnwrap(existingRendered.config.objectValue)
        XCTAssertEqual(existingConfig["tun"], .object(["enable": .bool(false)]))
        XCTAssertNil(existingConfig["tun"]?.objectValue?["stack"])
        XCTAssertNil(existingConfig["tun"]?.objectValue?["auto-route"])
        XCTAssertNil(existingConfig["tun"]?.objectValue?["mtu"])
        XCTAssertEqual(existingConfig["dns"]?.objectValue?["listen"]?.stringValue, "127.0.0.1:10553")
    }

    func testTunModeDNSListenerIsAuthoritativeAgainstMergeAndScript() throws {
        var verge = VergeConfig()
        verge.enableTunMode = true
        let rendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("dns: {enable: true, enhanced-mode: fake-ip, listen: 0.0.0.0:53}\n"),
            profileName: "TunDNS",
            profileMerge: try parseYAML("tun: {enable: true}\ndns: {listen: \"0.0.0.0:5353\"}\n"),
            profileScript: "function main(config) { config.tun.enable = true; config.dns.listen = '1.1.1.1:53'; return config; }",
            clashConfig: ClashConfig.template(),
            verge: verge
        ))
        let config = try XCTUnwrap(rendered.config.objectValue)
        XCTAssertEqual(config["dns"]?.objectValue?["listen"]?.stringValue, "127.0.0.1:10553")
        XCTAssertEqual(config["tun"], .object(["enable": .bool(false)]))
        XCTAssertTrue(rendered.discardedKeys.contains("dns.listen"))
        XCTAssertTrue(rendered.discardedKeys.contains("tun.enable"))
    }

    // MARK: Builtin enhance

    func testBuiltinEnhancedHysteriaAlpnAndLowercaseKeys() throws {
        let profile = try parseYAML("""
        MiXeD-Key: 1
        proxies:
          - name: hy
            type: hysteria
            server: h.example.com
            port: 443
            alpn: h3
          - name: other
            type: vless
            server: v.example.com
            port: 443
            uuid: u
            alpn: h2
        """)
        var verge = VergeConfig()
        verge.enableBuiltinEnhanced = true
        let enabled = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: profile,
            profileName: "HY",
            clashConfig: ClashConfig.template(),
            verge: verge
        ))
        let enabledConfig = try XCTUnwrap(enabled.config.objectValue)
        XCTAssertEqual(enabledConfig["mixed-key"]?.intValue, 1)
        XCTAssertNil(enabledConfig["MiXeD-Key"])
        let proxies = try XCTUnwrap(enabledConfig["proxies"]?.arrayValue)
        XCTAssertEqual(proxies[0].objectValue?["alpn"]?.arrayValue?.compactMap(\.stringValue), ["h3"])
        XCTAssertEqual(proxies[1].objectValue?["alpn"]?.stringValue, "h2")

        verge.enableBuiltinEnhanced = false
        let disabled = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: profile,
            profileName: "HY",
            clashConfig: ClashConfig.template(),
            verge: verge
        ))
        let disabledConfig = try XCTUnwrap(disabled.config.objectValue)
        XCTAssertEqual(disabledConfig["mixed-key"]?.intValue, 1)
        XCTAssertEqual(disabledConfig["proxies"]?.arrayValue?[0].objectValue?["alpn"]?.stringValue, "h3")
    }

    // MARK: Sequence overrides

    func testSequenceOverrides() throws {
        let rulesOverride = try parseYAML("""
        prepend:
          - DOMAIN,pre.example,DIRECT
        append:
          - MATCH,DIRECT
        delete:
          - MATCH,DIRECT
        """)
        let proxiesOverride = try parseYAML("""
        prepend:
          - name: newpre
            type: ss
            server: 4.4.4.4
            port: 443
            cipher: aes-128-gcm
            password: x
        append:
          - name: p4
            type: ss
            server: 5.5.5.5
            port: 443
            cipher: aes-128-gcm
            password: x
        delete: [p1]
        """)
        let groupsOverride = try parseYAML("""
        prepend:
          - name: G0
            type: select
            proxies: [p1, DIRECT]
        delete: [G2]
        """)
        let rendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try baseProfile(),
            profileName: "Seq",
            rulesOverride: rulesOverride,
            proxiesOverride: proxiesOverride,
            groupsOverride: groupsOverride,
            clashConfig: ClashConfig.template(),
            verge: VergeConfig()
        ))
        let config = try XCTUnwrap(rendered.config.objectValue)
        let proxyNames = config["proxies"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue }
        XCTAssertEqual(proxyNames, ["newpre", "p2", "p3", "p4"])
        let groups = try XCTUnwrap(config["proxy-groups"]?.arrayValue)
        XCTAssertEqual(groups.compactMap { $0.objectValue?["name"]?.stringValue }, ["G0", "G1"])
        let g1 = try XCTUnwrap(groups[1].objectValue)
        XCTAssertEqual(g1["proxies"]?.arrayValue?.compactMap(\.stringValue), ["newpre", "p4", "p2", "DIRECT"])
        let g0 = try XCTUnwrap(groups[0].objectValue)
        XCTAssertEqual(g0["proxies"]?.arrayValue?.compactMap(\.stringValue), ["DIRECT"])
        let rules = config["rules"]?.arrayValue?.compactMap(\.stringValue)
        XCTAssertEqual(rules, ["DOMAIN,pre.example,DIRECT", "MATCH,DIRECT"])

        // Added proxies go into the first select/selector group, not a url-test group.
        let orderedProfile = try parseYAML("""
        proxies:
          - {name: p1, type: ss, server: 1.1.1.1, port: 443, cipher: aes-128-gcm, password: x}
        proxy-groups:
          - name: auto
            type: url-test
            proxies: [p1]
          - name: selector
            type: selector
            proxies: [p1, DIRECT]
          - name: second
            type: select
            proxies: [p1]
        """)
        let added = try parseYAML("append:\n  - {name: p2, type: ss, server: 2.2.2.2, port: 443, cipher: aes-128-gcm, password: x}\n")
        let orderedRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: orderedProfile,
            profileName: "Order",
            proxiesOverride: added,
            clashConfig: ClashConfig(mapping: [:]),
            verge: VergeConfig()
        ))
        let orderedGroups = try XCTUnwrap(orderedRendered.config.objectValue?["proxy-groups"]?.arrayValue)
        XCTAssertEqual(orderedGroups[0].objectValue?["proxies"]?.arrayValue?.compactMap(\.stringValue), ["p1"])
        XCTAssertEqual(orderedGroups[1].objectValue?["proxies"]?.arrayValue?.compactMap(\.stringValue), ["p2", "p1", "DIRECT"])
        XCTAssertEqual(orderedGroups[2].objectValue?["proxies"]?.arrayValue?.compactMap(\.stringValue), ["p1"])

        // Non-sequence proxy-groups value is preserved when only proxies are overridden.
        let invalidGroupsProfile = try parseYAML("""
        proxies:
          - {name: proxy1, type: ss, server: 1.1.1.1, port: 443, cipher: aes-128-gcm, password: x}
        proxy-groups: invalid
        """)
        let deleteOverride = try parseYAML("delete: [proxy1]\n")
        let invalidRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: invalidGroupsProfile,
            profileName: "Invalid",
            proxiesOverride: deleteOverride,
            clashConfig: ClashConfig(mapping: [:]),
            verge: VergeConfig()
        ))
        XCTAssertEqual(invalidRendered.config["proxy-groups"]?.stringValue, "invalid")
        XCTAssertEqual(invalidRendered.config["proxies"]?.arrayValue?.count, 0)
    }

    func testParseSequenceOverride() throws {
        XCTAssertNil(ConfigRenderer.parseSequenceOverride(nil))
        XCTAssertNil(ConfigRenderer.parseSequenceOverride(.null))
        XCTAssertNil(ConfigRenderer.parseSequenceOverride(.string("not a mapping")))
        let empty = ConfigRenderer.parseSequenceOverride(.object([:]))
        XCTAssertEqual(empty, SequenceOverride())
        let override = ConfigRenderer.parseSequenceOverride(try parseYAML("""
        prepend: [a, b]
        append: [c]
        delete: [d, 5]
        """))
        let unwrapped = try XCTUnwrap(override)
        XCTAssertEqual(unwrapped.prepend, [.string("a"), .string("b")])
        XCTAssertEqual(unwrapped.append, [.string("c")])
        XCTAssertEqual(unwrapped.delete, ["d", "5"])
    }

    // MARK: Merge and ordering

    func testMergeDeepAndShallowRulesAndOrdering() throws {
        let profile = try parseYAML("""
        mode: rule
        dns:
          enable: true
          nameserver: [9.9.9.9]
          nameserver-policy:
            old.example: 8.8.8.8
          fallback-filter:
            geoip: true
            domain: [old.example]
        hosts:
          old.example: 192.0.2.1
        tun:
          mtu: 1400
        extra:
          nested:
            b: 2
        """)
        let merge = try parseYAML("""
        MODE: global
        dns:
          nameserver-policy:
            new.example: 1.1.1.1
          fallback-filter:
            geoip: false
        hosts:
          new.example: 192.0.2.2
        tun:
          enable: true
          stack: system
        extra:
          nested:
            a: 1
        new-top: added
        """)
        let rendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: profile,
            profileName: "Merge",
            profileMerge: merge,
            clashConfig: ClashConfig.template(),
            verge: VergeConfig()
        ))
        let config = try XCTUnwrap(rendered.config.objectValue)
        XCTAssertEqual(config["mode"]?.stringValue, "rule")
        XCTAssertTrue(rendered.discardedKeys.contains("mode"))
        XCTAssertTrue(rendered.discardedKeys.contains("tun.enable"))
        let dns = try XCTUnwrap(config["dns"]?.objectValue)
        XCTAssertEqual(dns["nameserver"]?.arrayValue?.compactMap(\.stringValue), ["9.9.9.9"])
        XCTAssertEqual(dns["nameserver-policy"]?.objectValue?["new.example"]?.stringValue, "1.1.1.1")
        XCTAssertNil(dns["nameserver-policy"]?.objectValue?["old.example"])
        XCTAssertEqual(dns["fallback-filter"]?.objectValue?["geoip"]?.boolValue, false)
        XCTAssertNil(dns["fallback-filter"]?.objectValue?["domain"])
        XCTAssertEqual(config["hosts"]?.objectValue?["new.example"]?.stringValue, "192.0.2.2")
        XCTAssertNil(config["hosts"]?.objectValue?["old.example"])
        XCTAssertEqual(config["tun"], .object(["enable": .bool(false)]))
        XCTAssertNil(config["tun"]?.objectValue?["mtu"])
        XCTAssertNil(config["tun"]?.objectValue?["stack"])
        XCTAssertEqual(config["extra"]?.objectValue?["nested"]?.objectValue?["a"]?.intValue, 1)
        XCTAssertEqual(config["extra"]?.objectValue?["nested"]?.objectValue?["b"]?.intValue, 2)
        XCTAssertEqual(config["new-top"]?.stringValue, "added")

        // Merge then script order, global before profile.
        let globalMerge = try parseYAML("order: mergeGlobal\nnested:\n  g: 1\n")
        let profileMerge = try parseYAML("order: mergeProfile\nnested:\n  p: 2\n")
        let globalScript = "console.log('g'); function main(config){ config.order = 'global'; config.nested = {winner: 'global'}; return config; }"
        let profileScript = "console.log('p'); function main(config){ config.order = 'profile'; config.nested.winner = 'profile'; return config; }"
        let orderedRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("order: base\nnested:\n  b: 0\n"),
            profileName: "Order",
            globalMerge: globalMerge,
            globalScript: globalScript,
            profileMerge: profileMerge,
            profileScript: profileScript,
            clashConfig: ClashConfig.template(),
            verge: VergeConfig()
        ))
        let ordered = try XCTUnwrap(orderedRendered.config.objectValue)
        XCTAssertEqual(ordered["order"]?.stringValue, "profile")
        XCTAssertEqual(ordered["nested"]?.objectValue?["winner"]?.stringValue, "profile")
        XCTAssertEqual(ordered["nested"]?.objectValue?["p"]?.intValue, 2)
        XCTAssertEqual(orderedRendered.scriptLogs["global"]?.first?.message, "g")
        XCTAssertEqual(orderedRendered.scriptLogs["profile"]?.first?.message, "p")

        // Non-mapping merges are ignored.
        let nullMerge = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("a: 1\n"),
            profileName: "Null",
            globalMerge: .null,
            profileMerge: .array([.string("ignored")]),
            clashConfig: ClashConfig(mapping: [:]),
            verge: VergeConfig()
        ))
        XCTAssertEqual(nullMerge.config.objectValue?["a"]?.intValue, 1)
    }

    // MARK: DNS override

    func testDNSOverrideMergesOnlySetFieldsAndEnforcesThem() throws {
        let dnsConfig = try parseYAML("""
        dns:
          ipv6: true
          nameserver: [8.8.8.8]
          nameserver-policy:
            settings.example: 8.8.8.8
          proxy-server-nameserver: []
          fallback: null
          listen: '  '
        hosts:
          settings.example: 192.0.2.2
        """)
        let script = """
        function main(config, profileName) {
          config.dns.ipv6 = false;
          config.dns.nameserver = ["4.4.4.4"];
          config.dns["nameserver-policy"] = { "script.example": "4.4.4.4" };
          config.dns["proxy-server-nameserver"] = ["4.4.4.4"];
          config.dns["fallback"] = ["4.4.4.4"];
          config.hosts = { "script.example": "192.0.2.4" };
          return config;
        }
        """
        let base = try parseYAML("""
        dns:
          nameserver: [9.9.9.9]
          nameserver-policy:
            profile.example: 9.9.9.9
        hosts:
          profile.example: 192.0.2.1
        """)
        let rendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: base,
            profileName: "DNS",
            profileScript: script,
            clashConfig: ClashConfig.template(),
            verge: VergeConfig(),
            dnsConfig: dnsConfig,
            dnsOverrideEnabled: true
        ))
        let config = try XCTUnwrap(rendered.config.objectValue)
        let dns = try XCTUnwrap(config["dns"]?.objectValue)
        XCTAssertEqual(dns["ipv6"]?.boolValue, true)
        XCTAssertEqual(dns["nameserver"]?.arrayValue?.compactMap(\.stringValue), ["8.8.8.8"])
        XCTAssertEqual(dns["nameserver-policy"]?.objectValue?["settings.example"]?.stringValue, "8.8.8.8")
        XCTAssertNil(dns["nameserver-policy"]?.objectValue?["profile.example"])
        XCTAssertEqual(dns["proxy-server-nameserver"]?.arrayValue?.compactMap(\.stringValue), ["4.4.4.4"])
        XCTAssertEqual(dns["fallback"]?.arrayValue?.compactMap(\.stringValue), ["4.4.4.4"])
        XCTAssertEqual(config["hosts"]?.objectValue?["settings.example"]?.stringValue, "192.0.2.2")
        XCTAssertNil(config["hosts"]?.objectValue?["script.example"])
        XCTAssertTrue(rendered.discardedKeys.contains("dns.ipv6"))
        XCTAssertTrue(rendered.discardedKeys.contains("dns.nameserver"))
        XCTAssertTrue(rendered.discardedKeys.contains("dns.nameserver-policy"))
        XCTAssertTrue(rendered.discardedKeys.contains("hosts"))
        XCTAssertFalse(rendered.discardedKeys.contains("dns.proxy-server-nameserver"))
        XCTAssertFalse(rendered.discardedKeys.contains("dns.fallback"))

        // Disabled override ignores the DNS config entirely.
        let disabled = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: base,
            profileName: "DNS",
            clashConfig: ClashConfig.template(),
            verge: VergeConfig(),
            dnsConfig: dnsConfig,
            dnsOverrideEnabled: false
        ))
        XCTAssertEqual(disabled.config["dns"]?.objectValue?["nameserver"]?.arrayValue?.compactMap(\.stringValue), ["9.9.9.9"])
        XCTAssertEqual(disabled.config["hosts"]?.objectValue?["profile.example"]?.stringValue, "192.0.2.1")

        // Legacy layout without a `dns` root, plus fake-ip-range6 completion.
        let legacyDNSConfig = try parseYAML("""
        ipv6: true
        enhanced-mode: fake-ip
        nameserver: [8.8.8.8]
        """)
        let legacyRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("dns: {enable: true, enhanced-mode: fake-ip}\n"),
            profileName: "Legacy DNS",
            clashConfig: ClashConfig.template(),
            verge: VergeConfig(),
            dnsConfig: legacyDNSConfig,
            dnsOverrideEnabled: true
        ))
        let legacyDNS = legacyRendered.config["dns"]?.objectValue
        XCTAssertEqual(legacyDNS?["ipv6"]?.boolValue, true)
        XCTAssertEqual(legacyDNS?["nameserver"]?.arrayValue?.compactMap(\.stringValue), ["8.8.8.8"])
        XCTAssertEqual(legacyDNS?["fake-ip-range6"]?.stringValue, "2001:2::0/64")

        // Empty hosts map does not override profile hosts.
        let emptyHostsConfig = try parseYAML("hosts: {}\ndns:\n  nameserver: [1.1.1.1]\n")
        let hostsRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("hosts:\n  keep.example: 192.0.2.9\n"),
            profileName: "Hosts",
            clashConfig: ClashConfig.template(),
            verge: VergeConfig(),
            dnsConfig: emptyHostsConfig,
            dnsOverrideEnabled: true
        ))
        XCTAssertEqual(hostsRendered.config["hosts"]?.objectValue?["keep.example"]?.stringValue, "192.0.2.9")
    }

    // MARK: Scripts

    func testScriptTransformConsoleLogsAndTemplateSkip() throws {
        let script = """
        console.log("hello", {a: 1});
        console.info("info");
        console.warn("warn");
        console.error("error");
        console.debug("debug");
        console.table([1]);
        console.log(42);
        function main(config, profileName) {
          config["Profile-Name"] = profileName;
          config.MiXeD = "value";
          config.extra = {nested: {x: 2}};
          if ('base-key' in config) config.seen = true;
          return config;
        }
        """
        let rendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("Base-Key: yes\nextra:\n  nested:\n    x: 1\n    y: 3\n"),
            profileName: "My Profile",
            profileScript: script,
            clashConfig: ClashConfig.template(),
            verge: VergeConfig()
        ))
        let config = try XCTUnwrap(rendered.config.objectValue)
        XCTAssertEqual(config["profile-name"]?.stringValue, "My Profile")
        XCTAssertEqual(config["mixed"]?.stringValue, "value")
        XCTAssertEqual(config["seen"]?.boolValue, true)
        XCTAssertEqual(config["extra"]?.objectValue?["nested"]?.objectValue?["x"]?.intValue, 2)
        let logs = try XCTUnwrap(rendered.scriptLogs["profile"])
        XCTAssertEqual(logs.map(\.level), ["log", "info", "warn", "error", "debug", "table", "log"])
        XCTAssertEqual(logs[0].message, "hello {\n  \"a\": 1\n}")
        XCTAssertEqual(logs[1].message, "info")
        XCTAssertEqual(logs[2].message, "warn")
        XCTAssertEqual(logs[3].message, "error")
        XCTAssertEqual(logs[4].message, "debug")
        XCTAssertEqual(logs[5].message, "[\n  1\n]")
        XCTAssertEqual(logs[6].message, "42")

        // Identity template script is skipped but still lowercases top-level keys.
        let templateRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("MiXeD: true\na: 1\n"),
            profileName: "Template",
            profileScript: ClashDefaults.itemScriptTemplate + "\n",
            clashConfig: ClashConfig(mapping: [:]),
            verge: VergeConfig()
        ))
        XCTAssertEqual(templateRendered.config.objectValue?["mixed"]?.boolValue, true)
        XCTAssertNil(templateRendered.config.objectValue?["MiXeD"])
        XCTAssertTrue(templateRendered.scriptLogs.isEmpty)
    }

    func testInvalidScriptFallbackKeepsInputAndLogs() throws {
        let badScripts = [
            "function main( {",
            "function main(config){ throw new Error('boom'); }",
            "function main(config){ return 42; }",
            "function main(config){ return [1, 2]; }",
            "function main(config){ return null; }",
            "var x = 1;",
        ]
        for script in badScripts {
            let rendered = try ConfigRenderer.render(RuntimeRenderInput(
                profileConfig: try parseYAML("mode: rule\nfoo: bar\n"),
                profileName: "Bad",
                profileScript: script,
                clashConfig: ClashConfig.template(),
                verge: VergeConfig()
            ))
            XCTAssertEqual(rendered.config.objectValue?["foo"]?.stringValue, "bar", "script: \(script)")
            XCTAssertEqual(rendered.config.objectValue?["mode"]?.stringValue, "rule", "script: \(script)")
            let logs = rendered.scriptLogs["profile"] ?? []
            XCTAssertTrue(logs.contains(where: { $0.level == "exception" }), "script: \(script) logs: \(logs)")
        }

        let consoleBeforeThrow = """
        function main(config) {
          console.log("before");
          console.warn("second");
          throw new Error("boom");
        }
        """
        let rendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("foo: bar\n"),
            profileName: "Throw",
            profileScript: consoleBeforeThrow,
            clashConfig: ClashConfig(mapping: [:]),
            verge: VergeConfig()
        ))
        let logs = rendered.scriptLogs["profile"] ?? []
        XCTAssertEqual(logs.filter { $0.level == "log" }.first?.message, "before")
        XCTAssertEqual(logs.filter { $0.level == "warn" }.first?.message, "second")
        let exception = try XCTUnwrap(logs.first(where: { $0.level == "exception" }))
        XCTAssertTrue(exception.message.contains("boom"))
        XCTAssertEqual(rendered.config.objectValue?["foo"]?.stringValue, "bar")
    }

    // MARK: Authoritative fields

    func testAuthoritativeKeysEnforcementAndDiscardedKeys() throws {
        var clash = ClashConfig.template()
        clash.mapping["tun"] = .object([
            "enable": .bool(false),
            "stack": .string("system"),
            "mtu": .int(1400),
        ])
        clash.mapping["allow-lan"] = .bool(true)
        var verge = VergeConfig()
        verge.enableTunMode = true
        let profile = try parseYAML("""
        mode: rule
        allow-lan: true
        bind-address: 127.0.0.1
        dns:
          enable: true
          enhanced-mode: fake-ip
        tun:
          enable: true
        """)
        let merge = try parseYAML("""
        mixed-port: 1080
        secret: hacked
        tun:
          mtu: 900
          enable: true
        """)
        let script = """
        function main(config) {
          config["MIXED-PORT"] = 2080;
          config.secret = "hacked-again";
          config.tun.mtu = 800;
          config.tun.enable = true;
          config.dns.listen = "0.0.0.0:53";
          config["allow-lan"] = false;
          config.dns.enable = false;
          config["socks-port"] = 1080;
          config["extra-key"] = "kept";
          return config;
        }
        """
        let dnsConfig = try parseYAML("dns:\n  enable: true\n")
        let rendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: profile,
            profileName: "Auth",
            profileMerge: merge,
            profileScript: script,
            clashConfig: clash,
            verge: verge,
            dnsConfig: dnsConfig,
            dnsOverrideEnabled: true
        ))
        let config = try XCTUnwrap(rendered.config.objectValue)
        XCTAssertEqual(config["mixed-port"]?.intValue, 7897)
        XCTAssertEqual(config["secret"]?.stringValue, clash.secret)
        XCTAssertEqual(config["allow-lan"]?.boolValue, true)
        XCTAssertEqual(config["bind-address"]?.stringValue, "*")
        XCTAssertEqual(config["tun"], .object(["enable": .bool(false)]))
        XCTAssertNil(config["tun"]?.objectValue?["mtu"])
        XCTAssertEqual(config["dns"]?.objectValue?["enable"]?.boolValue, true)
        XCTAssertEqual(config["dns"]?.objectValue?["listen"]?.stringValue, "127.0.0.1:10553")
        XCTAssertNil(config["socks-port"])
        XCTAssertEqual(config["extra-key"]?.stringValue, "kept")
        for key in ["mixed-port", "secret", "tun.enable", "allow-lan", "dns.enable", "dns.listen", "socks-port"] {
            XCTAssertTrue(rendered.discardedKeys.contains(key), "missing discarded key \(key) in \(rendered.discardedKeys)")
            XCTAssertEqual(rendered.discardedKeys.filter { $0 == key }.count, 1, "duplicate discarded key \(key)")
        }
        let profileLogs = rendered.scriptLogs["profile"] ?? []
        XCTAssertTrue(profileLogs.contains(where: { entry in
            entry.level == "warn" && entry.message.contains("`mixed-port` is managed by Settings")
        }))
        XCTAssertTrue(profileLogs.contains(where: { entry in
            entry.level == "warn" && entry.message.contains("`tun.enable` is managed by Settings")
        }))

        // Legacy TUN keys cannot be reintroduced by profile scripts or clashConfig.
        let profileTunRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("tun:\n  enable: false\n  mtu: 1400\n  device: utun9\n"),
            profileName: "TunAuth",
            profileScript: "function main(config) { config.tun.mtu = 900; config.tun.device = 'utun7'; return config; }",
            clashConfig: ClashConfig.template(),
            verge: VergeConfig()
        ))
        XCTAssertEqual(profileTunRendered.config.objectValue?["tun"], .object(["enable": .bool(false)]))
        XCTAssertNil(profileTunRendered.config.objectValue?["tun"]?.objectValue?["mtu"])
        XCTAssertNil(profileTunRendered.config.objectValue?["tun"]?.objectValue?["device"])
        XCTAssertTrue(profileTunRendered.discardedKeys.contains("tun.enable"))

        // Old clashConfig.tun fields are ignored by runtime rendering.
        var managedClash = ClashConfig.template()
        managedClash.mapping["tun"] = .object(["enable": .bool(false), "mtu": .int(1400), "stack": .string("system")])
        let managedTunRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("tun:\n  enable: false\n  mtu: 1300\n  device: utun9\n"),
            profileName: "TunManaged",
            profileScript: "function main(config) { config.tun.mtu = 900; config.tun.device = 'utun7'; config.tun.enable = true; return config; }",
            clashConfig: managedClash,
            verge: VergeConfig()
        ))
        let managedTun = try XCTUnwrap(managedTunRendered.config.objectValue?["tun"]?.objectValue)
        XCTAssertEqual(managedTun.count, 1)
        XCTAssertEqual(managedTun["enable"]?.boolValue, false)
        XCTAssertNil(managedTun["mtu"])
        XCTAssertNil(managedTun["device"])
        XCTAssertTrue(managedTunRendered.discardedKeys.contains("tun.enable"))
    }

    // MARK: validateScript

    func testValidateScript() throws {
        XCTAssertTrue(try ConfigRenderer.validateScript(ClashDefaults.itemScriptTemplate))
        XCTAssertTrue(try ConfigRenderer.validateScript("const main = config => config;"))
        XCTAssertTrue(try ConfigRenderer.validateScript("console.warn('setup'); console.table([1]); function main(config) { return config; }"))
        XCTAssertTrue(try ConfigRenderer.validateScript("function main() { throw new Error('not called'); }"))
        XCTAssertFalse(try ConfigRenderer.validateScript("// function main goes here"))
        XCTAssertFalse(try ConfigRenderer.validateScript("const main = 42;"))
        XCTAssertThrowsError(try ConfigRenderer.validateScript("function main( {")) { error in
            XCTAssertTrue(error is ScriptError)
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
        XCTAssertThrowsError(try ConfigRenderer.validateScript("throw new Error('setup failed'); function main(config) { return config; }")) { error in
            XCTAssertTrue(error is ScriptError)
        }
    }

    // MARK: Post processing

    func testPostProcessingBindAddressProxyGroupsTunnelsAndMTU() throws {
        let loopbacks = ["localhost", "127.0.0.1", "127.0.0.2", "127.1", "::1", "[::1]", "0:0:0:0:0:0:0:1"]
        for address in loopbacks {
            let profile = try parseYAML("allow-lan: true\nbind-address: \"\(address)\"\n")
            let rendered = try ConfigRenderer.render(RuntimeRenderInput(
                profileConfig: profile,
                profileName: "LAN",
                clashConfig: ClashConfig(mapping: ["allow-lan": .bool(true)]),
                verge: VergeConfig()
            ))
            XCTAssertEqual(rendered.config["bind-address"]?.stringValue, "*", "loopback bind with allow-lan must become *: \(address)")
        }
        let custom = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("allow-lan: true\nbind-address: 192.168.1.2\n"),
            profileName: "LAN",
            clashConfig: ClashConfig(mapping: ["allow-lan": .bool(true)]),
            verge: VergeConfig()
        ))
        XCTAssertEqual(custom.config["bind-address"]?.stringValue, "192.168.1.2")
        let lanDisabled = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("allow-lan: false\nbind-address: 127.0.0.1\n"),
            profileName: "LAN",
            clashConfig: ClashConfig(mapping: ["allow-lan": .bool(false)]),
            verge: VergeConfig()
        ))
        XCTAssertEqual(lanDisabled.config["bind-address"]?.stringValue, "127.0.0.1")

        let cleanProfile = try parseYAML("""
        proxies:
          - name: alive
            type: ss
            server: 1.1.1.1
            port: 443
            cipher: aes-128-gcm
            password: x
        proxy-providers:
          provA:
            type: http
            url: https://example.com/p.yaml
        proxy-groups:
          - name: manual
            type: select
            proxies: [alive, missing, DIRECT]
          - name: providerGroup
            type: select
            use: [provA, ghostProv]
            proxies: [dynamic, DIRECT]
          - name: ghostProviderGroup
            type: select
            use: [ghostProv]
            proxies: [ghost, REJECT]
        tunnels:
          - proxy: alive
            port: 123
          - proxy: missing
            port: 124
          - proxy: DIRECT
          - proxy: REJECT
          - proxy: PASS
        """)
        let cleaned = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: cleanProfile,
            profileName: "Clean",
            clashConfig: ClashConfig(mapping: [:]),
            verge: VergeConfig()
        ))
        let groups = try XCTUnwrap(cleaned.config.objectValue?["proxy-groups"]?.arrayValue)
        func group(_ name: String) -> [String: YAMLValue]? {
            groups.compactMap(\.objectValue).first { $0["name"]?.stringValue == name }
        }
        XCTAssertEqual(group("manual")?["proxies"]?.arrayValue?.compactMap(\.stringValue), ["alive", "DIRECT"])
        XCTAssertEqual(group("providerGroup")?["use"]?.arrayValue?.compactMap(\.stringValue), ["provA"])
        XCTAssertEqual(group("providerGroup")?["proxies"]?.arrayValue?.compactMap(\.stringValue), ["dynamic", "DIRECT"])
        XCTAssertEqual(group("ghostProviderGroup")?["use"]?.arrayValue?.count, 0)
        XCTAssertEqual(group("ghostProviderGroup")?["proxies"]?.arrayValue?.compactMap(\.stringValue), ["REJECT"])
        let tunnels = try XCTUnwrap(cleaned.config.objectValue?["tunnels"]?.arrayValue)
        XCTAssertEqual(tunnels.map { $0.objectValue?["proxy"]?.stringValue }, ["alive", nil, "DIRECT", "REJECT", nil])
        XCTAssertEqual(tunnels[0].objectValue?["port"]?.intValue, 123)
        XCTAssertEqual(tunnels[1].objectValue?["port"]?.intValue, 124)

        // Legacy TUN blocks with null mtu are stripped to the disabled runtime mapping.
        let nullMTU = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("tun:\n  enable: false\n  mtu:\n"),
            profileName: "MTU",
            clashConfig: ClashConfig(mapping: [:]),
            verge: VergeConfig()
        ))
        XCTAssertEqual(nullMTU.config["tun"], .object(["enable": .bool(false)]))
        XCTAssertNil(nullMTU.config["tun"]?.objectValue?["mtu"])
    }

    // MARK: - Hardening / compatibility regressions

    private func withEnvironment(_ key: String, value: String?, body: () throws -> Void) rethrows {
        let old = getenv(key).map { String(cString: $0) }
        if let value {
            setenv(key, value, 1)
        } else {
            unsetenv(key)
        }
        defer {
            if let old {
                setenv(key, old, 1)
            } else {
                unsetenv(key)
            }
        }
        try body()
    }

    func testDNSPolicyDigestMatchesLegacyFixtureAndConfirmationProtectsOverride() throws {
        let original = try parseYAML("dns: {nameserver-policy: {a.example: 1.1.1.1, b.example: [8.8.8.8]}}\n")
        let source = try XCTUnwrap(VergeConfig.dnsOverrideSource(profileUID: "one", profileConfig: original))
        XCTAssertEqual(source, "8ef58598d6cf78da069e4eabed6fbf435ba5427718d3b54551db1ae8d0c9182c")

        // Formatting/reordering does not change the digest.
        let reordered = try parseYAML("dns:\n  nameserver-policy:\n    b.example: [8.8.8.8]\n    a.example: 1.1.1.1\nport: 7890\n")
        XCTAssertEqual(VergeConfig.dnsOverrideSource(profileUID: "one", profileConfig: reordered), source)
        XCTAssertNil(VergeConfig.dnsOverrideSource(profileUID: "one", profileConfig: try parseYAML("dns: {nameserver: [1.1.1.1]}\n")))
        XCTAssertNil(VergeConfig.dnsOverrideSource(profileUID: "one", profileConfig: try parseYAML("dns: {proxy-server-nameserver: '   '}\n")))

        let dnsConfig = try parseYAML("dns:\n  nameserver: [8.8.8.8]\n")
        var verge = VergeConfig()
        verge.profileDnsSettings["p1"] = true
        verge.profileDnsConfirmations["p1"] = "stale"
        let blocked = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: original,
            profileName: "DNS",
            clashConfig: ClashConfig.template(),
            verge: verge,
            profileUID: "p1",
            dnsConfig: dnsConfig,
            dnsOverrideEnabled: true
        ))
        XCTAssertEqual(blocked.config["dns"]?.objectValue?["nameserver"]?.arrayValue?.compactMap(\.stringValue), nil)
        XCTAssertFalse(blocked.config["dns"]?.objectValue?["nameserver-policy"]?.objectValue?.isEmpty ?? true)

        verge.confirmDNSOverride(profileUID: "p1", profileConfig: original)
        XCTAssertEqual(
            verge.dnsConfirmation(for: "p1"),
            VergeConfig.dnsOverrideSource(profileUID: "p1", profileConfig: original)
        )
        let allowed = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: original,
            profileName: "DNS",
            clashConfig: ClashConfig.template(),
            verge: verge,
            profileUID: "p1",
            dnsConfig: dnsConfig,
            dnsOverrideEnabled: true
        ))
        XCTAssertEqual(allowed.config["dns"]?.objectValue?["nameserver"]?.arrayValue?.compactMap(\.stringValue), ["8.8.8.8"])

        // Changing a provider DNS field auto-disables the override.
        let changed = try parseYAML("dns: {nameserver-policy: {a.example: 9.9.9.9, b.example: [8.8.8.8]}}\n")
        let blockedAfterChange = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: changed,
            profileName: "DNS",
            clashConfig: ClashConfig.template(),
            verge: verge,
            profileUID: "p1",
            dnsConfig: dnsConfig,
            dnsOverrideEnabled: true
        ))
        XCTAssertEqual(blockedAfterChange.config["dns"]?.objectValue?["nameserver-policy"]?.objectValue?["a.example"]?.stringValue, "9.9.9.9")

        var reconciled = verge
        XCTAssertFalse(reconciled.reconcileDNSOverride(profileUID: "p1", profileConfig: changed))
        XCTAssertFalse(reconciled.dnsOverrideEnabled(for: "p1"))
        XCTAssertNil(reconciled.dnsConfirmation(for: "p1"))
    }

    func testTunDNSListenerAppliesAfterDNSOverride() throws {
        var verge = VergeConfig()
        verge.enableTunMode = true
        let profile = try parseYAML("ipv6: true\ndns:\n  enable: false\n  enhanced-mode: redir-host\n")
        let dnsConfig = try parseYAML("""
        dns:
          enable: true
          enhanced-mode: fake-ip
          listen: 0.0.0.0:1053
          nameserver: [8.8.8.8]
        """)
        let rendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: profile,
            profileName: "TunDNSOverride",
            clashConfig: ClashConfig.template(),
            verge: verge,
            dnsConfig: dnsConfig,
            dnsOverrideEnabled: true
        ))
        let dns = try XCTUnwrap(rendered.config.objectValue?["dns"]?.objectValue)
        XCTAssertEqual(dns["enable"]?.boolValue, true)
        XCTAssertEqual(dns["enhanced-mode"]?.stringValue, "fake-ip")
        XCTAssertEqual(dns["listen"]?.stringValue, "127.0.0.1:10553")
        XCTAssertEqual(dns["nameserver"]?.arrayValue?.compactMap(\.stringValue), ["8.8.8.8"])
        XCTAssertEqual(rendered.config.objectValue?["tun"], .object(["enable": .bool(false)]))
    }

    func testDefaultDNSTemplateUsesLoopbackListener() {
        XCTAssertTrue(ClashDefaults.defaultDNSConfigTemplate.contains("listen: 127.0.0.1:1053"))
        XCTAssertFalse(ClashDefaults.defaultDNSConfigTemplate.contains("listen: 0.0.0.0:1053"))
    }

    func testScriptRunnerUnavailableFailsClosedAndPreservesConfig() throws {
        let originalOverride = ConfigRenderer.scriptRunnerURLOverride
        defer { ConfigRenderer.scriptRunnerURLOverride = originalOverride }
        ConfigRenderer.scriptRunnerURLOverride = { nil }
        try withEnvironment("CLASH_VERGE_ALLOW_INPROCESS_SCRIPT", value: nil) {
            XCTAssertThrowsError(try ConfigRenderer.validateScript("function main(config) { return config; }")) { error in
                XCTAssertTrue(error is ScriptError)
                XCTAssertTrue(error.localizedDescription.lowercased().contains("unavailable"), error.localizedDescription)
            }
            let rendered = try ConfigRenderer.render(RuntimeRenderInput(
                profileConfig: try parseYAML("mode: rule\nfoo: bar\n"),
                profileName: "MissingRunner",
                profileScript: "function main(config) { config.foo = 'changed'; return config; }",
                clashConfig: ClashConfig.template(),
                verge: VergeConfig()
            ))
            XCTAssertEqual(rendered.config["foo"]?.stringValue, "bar")
            let logs = rendered.scriptLogs["profile"] ?? []
            XCTAssertTrue(logs.contains { $0.level == "exception" && $0.message.lowercased().contains("unavailable") }, "\(logs)")
        }
    }

    func testInProcessScriptFallbackIsExplicitAndLimitsLogsAndOutput() throws {
        let originalOverride = ConfigRenderer.scriptRunnerURLOverride
        defer { ConfigRenderer.scriptRunnerURLOverride = originalOverride }
        ConfigRenderer.scriptRunnerURLOverride = { nil }
        try withEnvironment("CLASH_VERGE_ALLOW_INPROCESS_SCRIPT", value: "1") {
            XCTAssertTrue(try ConfigRenderer.validateScript(ClashDefaults.itemScriptTemplate))

            let logScript = """
            function main(config) {
              for (var i = 0; i < 1100; i++) console.log("line " + i);
              return config;
            }
            """
            let logged = try ConfigRenderer.render(RuntimeRenderInput(
                profileConfig: try parseYAML("foo: bar\n"),
                profileName: "LogLimit",
                profileScript: logScript,
                clashConfig: ClashConfig.template(),
                verge: VergeConfig()
            ))
            let logs = logged.scriptLogs["profile"] ?? []
            XCTAssertLessThanOrEqual(logs.count, 1000)
            XCTAssertGreaterThan(logs.count, 0)
            XCTAssertEqual(logged.config["foo"]?.stringValue, "bar")

            let oversizedResultScript = "function main(config) { config.blob = 'x'.repeat(11 * 1024 * 1024); return config; }"
            let rejected = try ConfigRenderer.render(RuntimeRenderInput(
                profileConfig: try parseYAML("foo: bar\n"),
                profileName: "OutLimit",
                profileScript: oversizedResultScript,
                clashConfig: ClashConfig.template(),
                verge: VergeConfig()
            ))
            XCTAssertEqual(rejected.config["foo"]?.stringValue, "bar")
            let rejectedLogs = rejected.scriptLogs["profile"] ?? []
            XCTAssertTrue(rejectedLogs.contains { $0.level == "exception" && $0.message.contains("maximum allowed size") }, "\(rejectedLogs)")
        }

        // Oversized script sources are rejected before execution in either path.
        let hugeScript = "//" + String(repeating: "x", count: 10 * 1024 * 1024 + 16)
        XCTAssertThrowsError(try ConfigRenderer.validateScript(hugeScript)) { error in
            XCTAssertTrue(error.localizedDescription.contains("maximum allowed size"), error.localizedDescription)
        }
    }

    func testOversizedScriptConfigurationIsRejected() throws {
        let originalOverride = ConfigRenderer.scriptRunnerURLOverride
        defer { ConfigRenderer.scriptRunnerURLOverride = originalOverride }
        ConfigRenderer.scriptRunnerURLOverride = { nil }
        try withEnvironment("CLASH_VERGE_ALLOW_INPROCESS_SCRIPT", value: "1") {
            let huge = String(repeating: "x", count: 10 * 1024 * 1024 + 64)
            let rendered = try ConfigRenderer.render(RuntimeRenderInput(
                profileConfig: .object(["foo": .string("bar"), "blob": .string(huge)]),
                profileName: "InputLimit",
                profileScript: "function main(config) { config.foo = 'changed'; return config; }",
                clashConfig: ClashConfig.template(),
                verge: VergeConfig()
            ))
            XCTAssertEqual(rendered.config["foo"]?.stringValue, "bar")
            let logs = rendered.scriptLogs["profile"] ?? []
            XCTAssertTrue(logs.contains { $0.level == "exception" && $0.message.contains("Configuration size exceeds maximum allowed size") }, "\(logs)")
        }
    }

    func testRenderedYAMLUsesLegacyTopLevelOrder() throws {
        let rendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try baseProfile(),
            profileName: "Ordering",
            clashConfig: ClashConfig.template(),
            verge: VergeConfig()
        ))
        let topKeys: [String] = rendered.yaml.split(separator: "\n").compactMap { line in
            guard !line.hasPrefix(" "), !line.hasPrefix("-"), let colon = line.firstIndex(of: ":") else { return nil }
            return String(line[..<colon])
        }
        XCTAssertEqual(topKeys.first, "mode")
        let modeIndex = try XCTUnwrap(topKeys.firstIndex(of: "mode"))
        let mixedIndex = try XCTUnwrap(topKeys.firstIndex(of: "mixed-port"))
        let proxiesIndex = try XCTUnwrap(topKeys.firstIndex(of: "proxies"))
        let groupsIndex = try XCTUnwrap(topKeys.firstIndex(of: "proxy-groups"))
        let rulesIndex = try XCTUnwrap(topKeys.firstIndex(of: "rules"))
        XCTAssertLessThan(modeIndex, mixedIndex)
        XCTAssertLessThan(mixedIndex, proxiesIndex)
        XCTAssertLessThan(proxiesIndex, groupsIndex)
        XCTAssertLessThan(groupsIndex, rulesIndex)
        XCTAssertEqual(topKeys.last, "rules")
    }

    func testCaseInsensitiveKeyConflictKeepsVariantForAuthoritativeDetection() throws {
        let originalOverride = ConfigRenderer.scriptRunnerURLOverride
        defer { ConfigRenderer.scriptRunnerURLOverride = originalOverride }
        ConfigRenderer.scriptRunnerURLOverride = { nil }
        try withEnvironment("CLASH_VERGE_ALLOW_INPROCESS_SCRIPT", value: "1") {
            var clash = ClashConfig.template()
            clash.mapping["mixed-port"] = .int(7897)
            let rendered = try ConfigRenderer.render(RuntimeRenderInput(
                profileConfig: try parseYAML("mixed-port: 7897\n"),
                profileName: "Case",
                profileScript: "function main(config) { config['MiXeD-PoRt'] = 2080; config.mode = 'global'; return config; }",
                clashConfig: clash,
                verge: VergeConfig()
            ))
            XCTAssertEqual(rendered.config["mixed-port"]?.intValue, 7897)
            XCTAssertEqual(rendered.config["mode"]?.stringValue, "rule")
            XCTAssertTrue(rendered.discardedKeys.contains("mixed-port"))
            XCTAssertTrue(rendered.discardedKeys.contains("mode"))
        }
    }

    func testTunDNSPolicyForDisabledProfileFakeIPDefaultAndRedirHost() throws {
        var verge = VergeConfig()
        verge.enableTunMode = true

        let fakeIP = try parseYAML("proxies: []\ndns:\n  enable: false\n  enhanced-mode: fake-ip\n")
        let fakeRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: fakeIP,
            profileName: "TunFake",
            clashConfig: ClashConfig.template(),
            verge: verge
        ))
        let fakeDNS = try XCTUnwrap(fakeRendered.config.objectValue?["dns"]?.objectValue)
        XCTAssertEqual(fakeDNS["enable"]?.boolValue, true)
        XCTAssertEqual(fakeDNS["enhanced-mode"]?.stringValue, "fake-ip")
        XCTAssertEqual(fakeDNS["listen"]?.stringValue, "127.0.0.1:10553")
        XCTAssertEqual(fakeRendered.managedTUNDNSPort(), 10553)
        XCTAssertEqual(fakeRendered.managedTUNDNSPort(expectedPort: 10553), 10553)
        XCTAssertNil(fakeRendered.managedTUNDNSPort(expectedPort: 10554))

        // dns.enable:false without enhanced-mode uses the TUN default fake-ip mode.
        let defaultMode = try parseYAML("proxies: []\ndns:\n  enable: false\n")
        let defaultRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: defaultMode,
            profileName: "TunDefault",
            clashConfig: ClashConfig.template(),
            verge: verge
        ))
        let defaultDNS = try XCTUnwrap(defaultRendered.config.objectValue?["dns"]?.objectValue)
        XCTAssertEqual(defaultDNS["enable"]?.boolValue, true)
        XCTAssertEqual(defaultDNS["enhanced-mode"]?.stringValue, "fake-ip")
        XCTAssertEqual(defaultDNS["listen"]?.stringValue, "127.0.0.1:10553")
        XCTAssertEqual(defaultRendered.managedTUNDNSPort(), 10553)

        // Explicit non-fake-ip mode with enable:false disables DNS hijack.
        let redirHost = try parseYAML("proxies: []\ndns:\n  enable: false\n  enhanced-mode: redir-host\n")
        let redirRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: redirHost,
            profileName: "TunRedir",
            clashConfig: ClashConfig.template(),
            verge: verge
        ))
        let redirDNS = try XCTUnwrap(redirRendered.config.objectValue?["dns"]?.objectValue)
        XCTAssertEqual(redirDNS["enable"]?.boolValue, false)
        XCTAssertEqual(redirDNS["enhanced-mode"]?.stringValue, "redir-host")
        XCTAssertNil(redirDNS["listen"])
        XCTAssertNil(redirRendered.managedTUNDNSPort())

        // Missing dns block under TUN defaults to fake-ip with a managed listener.
        let noDNS = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("proxies: []\n"),
            profileName: "TunNoDNS",
            clashConfig: ClashConfig.template(),
            verge: verge
        ))
        XCTAssertEqual(noDNS.config.objectValue?["dns"]?.objectValue?["enable"]?.boolValue, true)
        XCTAssertEqual(noDNS.config.objectValue?["dns"]?.objectValue?["listen"]?.stringValue, "127.0.0.1:10553")
        XCTAssertEqual(noDNS.managedTUNDNSPort(), 10553)
    }

    func testTunDNSMergeScriptEnableAndAuthoritativeProtection() throws {
        var verge = VergeConfig()
        verge.enableTunMode = true
        let disabledProfile = try parseYAML("proxies: []\ndns:\n  enable: false\n  enhanced-mode: redir-host\n")

        // Merge enables DNS -> TUN adds the loopback listener.
        let mergeRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: disabledProfile,
            profileName: "MergeDNS",
            profileMerge: try parseYAML("dns:\n  enable: true\n  enhanced-mode: fake-ip\n"),
            clashConfig: ClashConfig.template(),
            verge: verge
        ))
        let mergeDNS = try XCTUnwrap(mergeRendered.config.objectValue?["dns"]?.objectValue)
        XCTAssertEqual(mergeDNS["enable"]?.boolValue, true)
        XCTAssertEqual(mergeDNS["enhanced-mode"]?.stringValue, "fake-ip")
        XCTAssertEqual(mergeDNS["listen"]?.stringValue, "127.0.0.1:10553")
        XCTAssertEqual(mergeRendered.managedTUNDNSPort(), 10553)

        // Script enables DNS -> same managed listener.
        let scriptRendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: disabledProfile,
            profileName: "ScriptDNS",
            profileScript: "function main(config) { config.dns.enable = true; return config; }",
            clashConfig: ClashConfig.template(),
            verge: verge
        ))
        let scriptDNS = try XCTUnwrap(scriptRendered.config.objectValue?["dns"]?.objectValue)
        XCTAssertEqual(scriptDNS["enable"]?.boolValue, true)
        XCTAssertEqual(scriptDNS["listen"]?.stringValue, "127.0.0.1:10553")
        XCTAssertEqual(scriptRendered.managedTUNDNSPort(), 10553)

        // A later script cannot disable DNS or redirect the listener once enabled by merge.
        let protectedAfterMerge = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: disabledProfile,
            profileName: "ProtectAfterMerge",
            profileMerge: try parseYAML("dns:\n  enable: true\n"),
            profileScript: "function main(config) { config.dns.enable = false; config.dns.listen = '1.1.1.1:53'; return config; }",
            clashConfig: ClashConfig.template(),
            verge: verge
        ))
        let protectedDNS = try XCTUnwrap(protectedAfterMerge.config.objectValue?["dns"]?.objectValue)
        XCTAssertEqual(protectedDNS["enable"]?.boolValue, true)
        XCTAssertEqual(protectedDNS["listen"]?.stringValue, "127.0.0.1:10553")
        XCTAssertEqual(protectedAfterMerge.managedTUNDNSPort(), 10553)
        XCTAssertTrue(protectedAfterMerge.discardedKeys.contains("dns.enable"))
        XCTAssertTrue(protectedAfterMerge.discardedKeys.contains("dns.listen"))

        // Enabled TUN DNS is authoritative against script tampering.
        let protectedFakeIP = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("proxies: []\ndns:\n  enable: true\n  enhanced-mode: fake-ip\n"),
            profileName: "ProtectFake",
            profileScript: "function main(config) { config.dns.enable = false; config.dns.listen = '0.0.0.0:53'; return config; }",
            clashConfig: ClashConfig.template(),
            verge: verge
        ))
        XCTAssertEqual(protectedFakeIP.config.objectValue?["dns"]?.objectValue?["enable"]?.boolValue, true)
        XCTAssertEqual(protectedFakeIP.config.objectValue?["dns"]?.objectValue?["listen"]?.stringValue, "127.0.0.1:10553")
        XCTAssertTrue(protectedFakeIP.discardedKeys.contains("dns.enable"))
        XCTAssertTrue(protectedFakeIP.discardedKeys.contains("dns.listen"))
        XCTAssertEqual(protectedFakeIP.managedTUNDNSPort(), 10553)

        // A disabled profile cannot be given a listener without enabling DNS.
        let listenOnly = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: disabledProfile,
            profileName: "ListenOnly",
            profileScript: "function main(config) { config.dns.listen = '0.0.0.0:53'; return config; }",
            clashConfig: ClashConfig.template(),
            verge: verge
        ))
        XCTAssertEqual(listenOnly.config.objectValue?["dns"]?.objectValue?["enable"]?.boolValue, false)
        XCTAssertNil(listenOnly.config.objectValue?["dns"]?.objectValue?["listen"])
        XCTAssertNil(listenOnly.managedTUNDNSPort())
        XCTAssertTrue(listenOnly.discardedKeys.contains("dns.listen"))
    }

    func testAuthoritativeFieldsRestoredAfterEachStage() throws {
        var verge = VergeConfig()
        verge.enableTunMode = true
        let globalScript = """
        function main(config) {
          delete config.tun;
          config['mixed-port'] = 2080;
          config.dns.listen = '1.1.1.1:53';
          return config;
        }
        """
        let profileScript = """
        function main(config) {
          config.seen_mixed_port = config['mixed-port'];
          config.seen_tun_enable = config.tun && config.tun.enable;
          config.seen_dns_listen = config.dns && config.dns.listen;
          return config;
        }
        """
        let rendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: try parseYAML("proxies: []\ndns:\n  enable: true\n  enhanced-mode: fake-ip\n"),
            profileName: "Stages",
            globalScript: globalScript,
            profileScript: profileScript,
            clashConfig: ClashConfig.template(),
            verge: verge
        ))
        let config = try XCTUnwrap(rendered.config.objectValue)
        XCTAssertEqual(config["mixed-port"]?.intValue, 7897)
        XCTAssertEqual(config["tun"], .object(["enable": .bool(false)]))
        XCTAssertEqual(config["dns"]?.objectValue?["listen"]?.stringValue, "127.0.0.1:10553")
        // The profile script must observe the restored authoritative values.
        XCTAssertEqual(config["seen_mixed_port"]?.intValue, 7897)
        XCTAssertEqual(config["seen_tun_enable"]?.boolValue, false)
        XCTAssertEqual(config["seen_dns_listen"]?.stringValue, "127.0.0.1:10553")
        XCTAssertTrue(rendered.discardedKeys.contains("mixed-port"))
        XCTAssertTrue(rendered.discardedKeys.contains("tun.enable"))
        XCTAssertTrue(rendered.discardedKeys.contains("dns.listen"))
        XCTAssertEqual(rendered.discardedKeys.filter { $0 == "mixed-port" }.count, 1)
        let globalLogs = rendered.scriptLogs["global"] ?? []
        XCTAssertTrue(globalLogs.contains { $0.level == "warn" && $0.message.contains("`mixed-port` is managed by Settings") })
        XCTAssertTrue(globalLogs.contains { $0.level == "warn" && $0.message.contains("`tun.enable` is managed by Settings") })
    }

    func testDNSOverrideStaysEnabledAndClearsConfirmationWhenProviderFieldsDisappear() throws {
        let original = try parseYAML("dns:\n  nameserver-policy:\n    a.example: 1.1.1.1\n")
        let emptied = try parseYAML("dns:\n  nameserver: [9.9.9.9]\n")
        let source = try XCTUnwrap(VergeConfig.dnsOverrideSource(profileUID: "p1", profileConfig: original))
        var verge = VergeConfig()
        verge.setDNSOverride(enabled: true, profileUID: "p1", confirmation: source)
        XCTAssertTrue(verge.authorizesDNSOverride(profileUID: "p1", profileConfig: emptied))
        XCTAssertTrue(verge.effectiveDNSOverrideEnabled(for: "p1", profileConfig: emptied))
        XCTAssertTrue(verge.reconcileDNSOverride(profileUID: "p1", profileConfig: emptied))
        XCTAssertTrue(verge.dnsOverrideEnabled(for: "p1"))
        XCTAssertNil(verge.dnsConfirmation(for: "p1"))

        let dnsConfig = try parseYAML("dns:\n  nameserver: [8.8.8.8]\n")
        let rendered = try ConfigRenderer.render(RuntimeRenderInput(
            profileConfig: emptied,
            profileName: "DNSNoProvider",
            clashConfig: ClashConfig.template(),
            verge: verge,
            profileUID: "p1",
            dnsConfig: dnsConfig,
            dnsOverrideEnabled: true
        ))
        XCTAssertEqual(rendered.config["dns"]?.objectValue?["nameserver"]?.arrayValue?.compactMap(\.stringValue), ["8.8.8.8"])

        // Restoring provider fields requires a fresh confirmation.
        XCTAssertFalse(verge.authorizesDNSOverride(profileUID: "p1", profileConfig: original))
        XCTAssertFalse(verge.effectiveDNSOverrideEnabled(for: "p1", profileConfig: original))
        XCTAssertFalse(verge.reconcileDNSOverride(profileUID: "p1", profileConfig: original))
        XCTAssertFalse(verge.dnsOverrideEnabled(for: "p1"))
        XCTAssertNil(verge.dnsConfirmation(for: "p1"))

        // Confirming with no provider fields enables DNS override and clears stale confirmation.
        var noSource = VergeConfig()
        noSource.profileDnsSettings["p2"] = false
        noSource.profileDnsConfirmations["p2"] = "stale"
        XCTAssertNil(noSource.confirmDNSOverride(profileUID: "p2", profileConfig: emptied))
        XCTAssertTrue(noSource.dnsOverrideEnabled(for: "p2"))
        XCTAssertNil(noSource.dnsConfirmation(for: "p2"))

        // Reconcile with stale confirmation + no provider fields keeps enabled and clears confirmation.
        var stale = VergeConfig()
        stale.profileDnsSettings["p3"] = true
        stale.profileDnsConfirmations["p3"] = "stale"
        XCTAssertTrue(stale.reconcileDNSOverride(profileUID: "p3", profileConfig: emptied))
        XCTAssertTrue(stale.dnsOverrideEnabled(for: "p3"))
        XCTAssertNil(stale.dnsConfirmation(for: "p3"))

        // All-empty provider fields count as no provider DNS fields.
        let emptyFields = try parseYAML("dns:\n  nameserver-policy: {}\n  proxy-server-nameserver: []\n  proxy-server-nameserver-policy: '  '\n")
        XCTAssertNil(VergeConfig.dnsOverrideSource(profileUID: "p1", profileConfig: emptyFields))
        XCTAssertTrue(stale.authorizesDNSOverride(profileUID: "p3", profileConfig: emptyFields))
        XCTAssertTrue(stale.reconcileDNSOverride(profileUID: "p3", profileConfig: emptyFields))
        XCTAssertTrue(stale.dnsOverrideEnabled(for: "p3"))
        XCTAssertNil(stale.dnsConfirmation(for: "p3"))

        verge.confirmDNSOverride(profileUID: "p1", profileConfig: original)
        XCTAssertTrue(verge.dnsOverrideEnabled(for: "p1"))
        XCTAssertEqual(verge.dnsConfirmation(for: "p1"), source)
        XCTAssertTrue(verge.authorizesDNSOverride(profileUID: "p1", profileConfig: original))
    }

}
