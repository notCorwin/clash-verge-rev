import XCTest
import NetworkExtension
import SystemExtensions
@testable import ClashVergeCore
@testable import ClashVergeTunnelShared

final class TunnelSharedTests: XCTestCase {
    func testConstantsAndBundleIdentifiers() {
        XCTAssertEqual(TunnelConstants.extensionBundleIdentifier, "io.github.clash-verge-rev.clash-verge-rev.network-extension")
        XCTAssertEqual(TunnelConstants.dnsPort(isDevelopment: false), 10_553)
        XCTAssertEqual(TunnelConstants.dnsPort(isDevelopment: true), 10_554)
        XCTAssertNotEqual(TunnelConstants.dnsPort(isDevelopment: false), ClashDefaults.mixedPort)
        XCTAssertEqual(TunnelConstants.providerClass, "ClashVergeNetworkExtension.ClashVergeTransparentProxyProvider")
    }

    func testTransparentProxyConfigurationProviderDictionaryRoundTrip() throws {
        let config = TransparentProxyConfiguration(
            proxyHost: "127.0.0.1",
            proxyPort: 7897,
            proxyUsername: "user",
            proxyPassword: "secret",
            dnsPort: 10_553,
            mihomoPID: 4242,
            excludedPIDs: [7],
            bypassRules: ["127.0.0.1", "192.168.0.0/16"],
            logLevel: "debug"
        )
        XCTAssertTrue(config.isValid)
        XCTAssertTrue(config.usesAuthentication)
        XCTAssertEqual(config.effectiveExcludedPIDs, [7, 4242])

        let plist = config.providerConfiguration()
        XCTAssertTrue(PropertyListSerialization.propertyList(plist, isValidFor: .binary))
        let decoded = try XCTUnwrap(TransparentProxyConfiguration(providerConfiguration: plist))
        XCTAssertEqual(decoded, config)

        // NSNumber values are what Network Extension actually stores in preferences.
        let nsNumberDict: [String: Any] = [
            "proxyHost": "127.0.0.1",
            "proxyPort": NSNumber(value: 7897),
            "dnsPort": NSNumber(value: 10_554),
            "mihomoPID": NSNumber(value: 99),
            "excludedPIDs": [NSNumber(value: 1), NSNumber(value: 2)],
            "bypassRules": ["localhost"],
        ]
        let decodedNumbers = try XCTUnwrap(TransparentProxyConfiguration(providerConfiguration: nsNumberDict))
        XCTAssertEqual(decodedNumbers.proxyPort, 7897)
        XCTAssertEqual(decodedNumbers.dnsPort, 10_554)
        XCTAssertEqual(decodedNumbers.mihomoPID, 99)
        XCTAssertEqual(decodedNumbers.excludedPIDs, [1, 2])
        XCTAssertFalse(decodedNumbers.usesAuthentication)

        XCTAssertNil(TransparentProxyConfiguration(providerConfiguration: nil))
        XCTAssertNil(TransparentProxyConfiguration(providerConfiguration: ["proxyPort": 7897]))
        XCTAssertNil(TransparentProxyConfiguration(providerConfiguration: ["proxyHost": "127.0.0.1", "proxyPort": 0]))
        XCTAssertNil(TransparentProxyConfiguration(providerConfiguration: [
            "proxyHost": "127.0.0.1", "proxyPort": 7897, "dnsPort": 70_000,
        ]))
        XCTAssertFalse(TransparentProxyConfiguration(proxyPort: 0).isValid)
        XCTAssertFalse(TransparentProxyConfiguration(proxyHost: "  ", proxyPort: 7897).isValid)
    }

    func testCredentialsFromAuthenticationList() {
        let parsed = TransparentProxyConfiguration.credentials(fromAuthentication: ["alice:wonderland", "bob:builder"])
        XCTAssertEqual(parsed?.username, "alice")
        XCTAssertEqual(parsed?.password, "wonderland")
        XCTAssertNil(TransparentProxyConfiguration.credentials(fromAuthentication: ["no-colon"]))
        XCTAssertNil(TransparentProxyConfiguration.credentials(fromAuthentication: [":password"]))
        XCTAssertNil(TransparentProxyConfiguration.credentials(fromAuthentication: ["user:"]))
        XCTAssertNil(TransparentProxyConfiguration.credentials(fromAuthentication: [String]()))
        XCTAssertNil(TransparentProxyConfiguration.credentials(fromAuthentication: 42))

        let colonPassword = TransparentProxyConfiguration.credentials(fromAuthentication: "user:pa:ss")
        XCTAssertEqual(colonPassword?.username, "user")
        XCTAssertEqual(colonPassword?.password, "pa:ss")
    }

    func testBypassMatcherMatchesDomainsNetworksAndLocalNames() {
        let matcher = TunnelBypassMatcher(rules: [
            "127.0.0.1,192.168.0.0/16,10.0.0.0/8,172.16.0.0/12",
            "localhost,*.local,*.crashlytics.com,<local>",
            "example.org",
            "fd00::/8,2001:db8::1",
        ])
        // IPv4 CIDR matches addresses but also a numeric hostname.
        XCTAssertTrue(matcher.shouldBypass(hostname: nil, address: "192.168.10.20"))
        XCTAssertTrue(matcher.shouldBypass(hostname: "192.168.10.20"))
        XCTAssertFalse(matcher.shouldBypass(hostname: nil, address: "8.8.8.8"))
        XCTAssertTrue(matcher.shouldBypass(hostname: nil, address: "10.255.0.1"))
        XCTAssertTrue(matcher.shouldBypass(hostname: nil, address: "172.31.255.255"))
        XCTAssertFalse(matcher.shouldBypass(hostname: nil, address: "172.32.0.1"))
        XCTAssertTrue(matcher.shouldBypass(hostname: nil, address: "127.0.0.1"))
        // Domains, suffixes and local names.
        XCTAssertTrue(matcher.shouldBypass(hostname: "localhost."))
        XCTAssertTrue(matcher.shouldBypass(hostname: "printer.local"))
        XCTAssertTrue(matcher.shouldBypass(hostname: "metrics.crashlytics.com"))
        XCTAssertFalse(matcher.shouldBypass(hostname: "crashlytics.com"))
        XCTAssertTrue(matcher.shouldBypass(hostname: "example.org"))
        XCTAssertTrue(matcher.shouldBypass(hostname: "www.example.org"))
        XCTAssertFalse(matcher.shouldBypass(hostname: "notexample.org"))
        XCTAssertTrue(matcher.shouldBypass(hostname: "nas"))
        XCTAssertFalse(matcher.shouldBypass(hostname: "nas.example.net"))
        // IPv6 CIDRs and literals.
        XCTAssertTrue(matcher.shouldBypass(hostname: nil, address: "fd12:3456::1"))
        XCTAssertTrue(matcher.shouldBypass(hostname: nil, address: "2001:db8::1"))
        XCTAssertFalse(matcher.shouldBypass(hostname: nil, address: "2001:db8::2"))
        XCTAssertTrue(matcher.shouldBypass(hostname: "[fd00::1]"))
        // Non-matching destination stays proxied.
        XCTAssertFalse(matcher.shouldBypass(hostname: "www.google.com", address: "142.250.72.14", port: 443))
        // Link-local, multicast and broadcast traffic always stays on the system path.
        XCTAssertTrue(matcher.shouldBypass(hostname: nil, address: "169.254.1.2"))
        XCTAssertTrue(matcher.shouldBypass(hostname: nil, address: "224.0.0.251"))
        XCTAssertTrue(matcher.shouldBypass(hostname: nil, address: "255.255.255.255"))
        XCTAssertTrue(matcher.shouldBypass(hostname: nil, address: "fe80::1"))
        XCTAssertTrue(matcher.shouldBypass(hostname: nil, address: "ff02::fb"))
        XCTAssertFalse(matcher.shouldBypass(hostname: "www.google.com", address: "142.250.72.14"))
        let empty = TunnelBypassMatcher(rules: [])
        XCTAssertTrue(empty.isEmpty)
        XCTAssertFalse(empty.shouldBypass(hostname: "localhost"))
        XCTAssertTrue(empty.shouldBypass(hostname: nil, address: "224.0.0.251"))
    }

    func testBypassMatcherIgnoresMalformedRules() {
        let matcher = TunnelBypassMatcher(rules: ["", ",,", "not-a-cidr/999", "192.168.0.0/33", "  ", "bad host"])
        XCTAssertTrue(matcher.isEmpty)
        XCTAssertFalse(matcher.shouldBypass(hostname: "example.com", address: "1.1.1.1"))
    }

    func testSOCKS5GreetingAndAuthenticationCodec() {
        XCTAssertEqual(SOCKS5.greeting(offersUsernamePassword: false), Data([5, 1, 0]))
        XCTAssertEqual(SOCKS5.greeting(offersUsernamePassword: true), Data([5, 2, 0, 2]))
        XCTAssertEqual(SOCKS5.parseMethodSelection(Data([5])), .incomplete)
        XCTAssertEqual(SOCKS5.parseMethodSelection(Data([5, 0])), .value(0))
        XCTAssertEqual(SOCKS5.parseMethodSelection(Data([5, 2])), .value(2))
        XCTAssertEqual(SOCKS5.parseMethodSelection(Data([4, 0])), .invalid)
        XCTAssertEqual(SOCKS5.parseMethodSelection(Data([5, 1])), .invalid)

        let auth = SOCKS5.usernamePasswordRequest(username: "ab", password: "xyz")
        XCTAssertEqual(auth, Data([1, 2, 0x61, 0x62, 3, 0x78, 0x79, 0x7A]))
        XCTAssertNil(SOCKS5.usernamePasswordRequest(username: "", password: "x"))
        XCTAssertNil(SOCKS5.usernamePasswordRequest(username: String(repeating: "a", count: 256), password: "x"))
        XCTAssertEqual(SOCKS5.parseUsernamePasswordReply(Data([1])), .incomplete)
        XCTAssertEqual(SOCKS5.parseUsernamePasswordReply(Data([1, 0])), .value(true))
        XCTAssertEqual(SOCKS5.parseUsernamePasswordReply(Data([1, 1])), .value(false))
        XCTAssertEqual(SOCKS5.parseUsernamePasswordReply(Data([2, 0])), .invalid)
    }

    func testSOCKS5ConnectAndUDPAssociateRequests() {
        let ipv4 = SOCKS5.Address(host: "192.0.2.10")
        XCTAssertEqual(ipv4, .ipv4([192, 0, 2, 10]))
        XCTAssertEqual(
            SOCKS5.connectRequest(to: .ipv4([192, 0, 2, 10]), port: 80),
            Data([5, 1, 0, 1, 192, 0, 2, 10, 0, 80])
        )
        let domain = SOCKS5.Address(host: "Example.COM")
        XCTAssertEqual(domain, .domain("Example.COM"))
        XCTAssertEqual(
            SOCKS5.connectRequest(to: .domain("a.test"), port: 443),
            Data([5, 1, 0, 3, 6, 0x61, 0x2E, 0x74, 0x65, 0x73, 0x74, 0x01, 0xBB])
        )
        let ipv6 = SOCKS5.Address(host: "2001:db8::1")
        var expected = Data([5, 1, 0, 4])
        expected.append(contentsOf: [0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x01])
        expected.append(contentsOf: [0x00, 0x50])
        XCTAssertEqual(SOCKS5.connectRequest(to: try! XCTUnwrap(ipv6), port: 80), expected)
        XCTAssertEqual(SOCKS5.udpAssociateRequest(), Data([5, 3, 0, 1, 0, 0, 0, 0, 0, 0]))
        XCTAssertNil(SOCKS5.Address(host: ""))
        XCTAssertNil(SOCKS5.Address(host: String(repeating: "a", count: 256)))
        XCTAssertNil(SOCKS5.Address(host: "bad\nname"))
        XCTAssertNil(SOCKS5.connectRequest(to: .ipv4([1, 2, 3]), port: 80))
    }

    func testSOCKS5ReplyParsingAndConsumedLength() {
        // IPv4 reply with a trailing byte (possible when the remote banner is coalesced).
        let ipv4Reply = Data([5, 0, 0, 1, 127, 0, 0, 1, 0x1F, 0x90, 0xAA])
        guard case .value(let parsed) = SOCKS5.parseReply(ipv4Reply) else {
            return XCTFail("expected a parsed reply")
        }
        XCTAssertTrue(parsed.succeeded)
        XCTAssertEqual(parsed.address, .ipv4([127, 0, 0, 1]))
        XCTAssertEqual(parsed.port, 8080)
        XCTAssertEqual(parsed.consumedLength, 10)

        let domainReply = Data([5, 4, 0, 3, 3, 0x61, 0x2E, 0x62, 0x00, 0x35])
        guard case .value(let domainParsed) = SOCKS5.parseReply(domainReply) else {
            return XCTFail("expected a parsed domain reply")
        }
        XCTAssertFalse(domainParsed.succeeded)
        XCTAssertEqual(domainParsed.address, .domain("a.b"))
        XCTAssertEqual(domainParsed.port, 53)
        XCTAssertEqual(domainParsed.consumedLength, domainReply.count)
        XCTAssertTrue(domainParsed.failureDescription.contains("unreachable"))

        XCTAssertEqual(SOCKS5.parseReply(Data([5, 0, 0])), .incomplete)
        XCTAssertEqual(SOCKS5.parseReply(Data([5, 0, 0, 1, 1, 2])), .incomplete)
        XCTAssertEqual(SOCKS5.parseReply(Data([4, 0, 0, 1])), .invalid)
        XCTAssertEqual(SOCKS5.parseReply(Data([5, 0, 1, 1])), .invalid)
        XCTAssertEqual(SOCKS5.parseReply(Data([5, 0, 0, 9])), .invalid)
    }

    func testSOCKS5UDPDatagramCodec() {
        let packet = SOCKS5.encodeUDPDatagram(
            address: .ipv4([1, 2, 3, 4]),
            port: 53,
            payload: Data([0xDE, 0xAD])
        )
        XCTAssertEqual(packet, Data([0, 0, 0, 1, 1, 2, 3, 4, 0, 53, 0xDE, 0xAD]))
        guard case .value(let parsed) = SOCKS5.parseUDPDatagram(try! XCTUnwrap(packet)) else {
            return XCTFail("expected a parsed UDP datagram")
        }
        XCTAssertEqual(parsed.address, .ipv4([1, 2, 3, 4]))
        XCTAssertEqual(parsed.port, 53)
        XCTAssertEqual(parsed.payload, Data([0xDE, 0xAD]))

        let namePacket = SOCKS5.encodeUDPDatagram(address: .domain("dns.test"), port: 5353, payload: Data())
        XCTAssertNotNil(namePacket)
        guard case .value(let named) = SOCKS5.parseUDPDatagram(try! XCTUnwrap(namePacket)) else {
            return XCTFail("expected a parsed named datagram")
        }
        XCTAssertEqual(named.address, .domain("dns.test"))
        XCTAssertEqual(named.port, 5353)
        XCTAssertEqual(named.payload, Data())

        XCTAssertEqual(SOCKS5.parseUDPDatagram(Data([0, 0, 0])), .incomplete)
        XCTAssertEqual(SOCKS5.parseUDPDatagram(Data([0, 1, 0, 1, 1, 2, 3, 4, 0, 53])), .invalid)
        XCTAssertEqual(SOCKS5.parseUDPDatagram(Data([0, 0, 1, 1, 1, 2, 3, 4, 0, 53])), .invalid)
        XCTAssertEqual(SOCKS5.parseUDPDatagram(Data([0, 0, 0, 9])), .invalid)
        XCTAssertNil(SOCKS5.encodeUDPDatagram(address: .ipv6([1, 2, 3]), port: 53, payload: Data()))
    }

    func testNetworkExtensionControllerStatusMapping() {
        XCTAssertEqual(NetworkExtensionController.mapStatus(.connected, isEnabled: true), .active)
        XCTAssertEqual(NetworkExtensionController.mapStatus(.reasserting, isEnabled: true), .active)
        XCTAssertEqual(NetworkExtensionController.mapStatus(.connecting, isEnabled: true), .activating)
        XCTAssertEqual(NetworkExtensionController.mapStatus(.disconnecting, isEnabled: true), .activating)
        XCTAssertEqual(NetworkExtensionController.mapStatus(.disconnected, isEnabled: true), .inactive)
        XCTAssertEqual(NetworkExtensionController.mapStatus(.invalid, isEnabled: true), .inactive)
        XCTAssertEqual(NetworkExtensionController.mapStatus(.connected, isEnabled: false), .inactive)

        XCTAssertEqual(NetworkExtensionController.mapActivationError(NSError(domain: OSSystemExtensionErrorDomain, code: 2)), .missingEntitlement)
        XCTAssertEqual(NetworkExtensionController.mapActivationError(NSError(domain: OSSystemExtensionErrorDomain, code: 3)), .unsupportedBundleLocation)
        XCTAssertEqual(NetworkExtensionController.mapActivationError(NSError(domain: OSSystemExtensionErrorDomain, code: 4)), .extensionNotFound)
        XCTAssertEqual(NetworkExtensionController.mapActivationError(NSError(domain: OSSystemExtensionErrorDomain, code: 8)), .invalidSignature)
        XCTAssertEqual(NetworkExtensionController.mapActivationError(NSError(domain: OSSystemExtensionErrorDomain, code: 10)), .forbiddenByPolicy)
        XCTAssertEqual(NetworkExtensionController.mapActivationError(NSError(domain: OSSystemExtensionErrorDomain, code: 13)), .needsApproval)
        let unknownError: NetworkExtensionError = NetworkExtensionController.mapActivationError(NSError(domain: "OtherDomain", code: 1))
        if case .activationFailed = unknownError {
            // expected
        } else {
            XCTFail("unknown errors should map to a failure state")
        }
        XCTAssertEqual(NetworkExtensionController.state(for: .needsApproval), .needsApproval)
        guard case .failed(let message) = NetworkExtensionController.state(for: .missingEntitlement) else {
            return XCTFail("missing entitlement should report a failure")
        }
        XCTAssertTrue(message.contains("Network Extension"))
        XCTAssertTrue(NetworkExtensionController(extensionBundleIdentifier: "test.extension").extensionBundleIdentifier == "test.extension")
    }
}
