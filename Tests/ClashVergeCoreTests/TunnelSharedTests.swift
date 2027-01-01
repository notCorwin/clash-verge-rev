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

    func testSOCKS5ParsingAfterSliceOrRemoveFirstAndIncrementalBuffers() {
        let ipv4Reply = Data([5, 0, 0, 1, 127, 0, 0, 1, 0x1F, 0x90, 0xAA])

        // Reproduce the relay buffer state after Data.removeFirst: non-zero startIndex.
        var removed = Data([0x00])
        removed.append(ipv4Reply)
        removed.removeFirst()
        XCTAssertNotEqual(removed.startIndex, 0)
        guard case .value(let replyAfterRemove) = SOCKS5.parseReply(removed) else {
            return XCTFail("expected a parsed reply after removeFirst")
        }
        XCTAssertTrue(replyAfterRemove.succeeded)
        XCTAssertEqual(replyAfterRemove.address, .ipv4([127, 0, 0, 1]))
        XCTAssertEqual(replyAfterRemove.port, 8080)
        XCTAssertEqual(replyAfterRemove.consumedLength, 10)

        // Arbitrary Data slice with non-zero startIndex.
        var padded = Data([0xEE, 0xEE])
        padded.append(ipv4Reply)
        let slice = padded.dropFirst(2)
        XCTAssertNotEqual(slice.startIndex, 0)
        guard case .value(let replyFromSlice) = SOCKS5.parseReply(slice) else {
            return XCTFail("expected a parsed reply from a Data slice")
        }
        XCTAssertEqual(replyFromSlice.port, 8080)
        XCTAssertEqual(replyFromSlice.consumedLength, 10)
        XCTAssertEqual(replyFromSlice.address, .ipv4([127, 0, 0, 1]))

        // Domain reply and UDP datagram from slices.
        let domainReply = Data([5, 4, 0, 3, 3, 0x61, 0x2E, 0x62, 0x00, 0x35])
        var domainPadded = Data([0x01, 0x02, 0x03])
        domainPadded.append(domainReply)
        let domainSlice = domainPadded.dropFirst(3)
        guard case .value(let domainParsed) = SOCKS5.parseReply(domainSlice) else {
            return XCTFail("expected a parsed domain reply from a Data slice")
        }
        XCTAssertEqual(domainParsed.address, .domain("a.b"))
        XCTAssertEqual(domainParsed.port, 53)
        XCTAssertEqual(domainParsed.consumedLength, domainReply.count)

        let encodedUDP = SOCKS5.encodeUDPDatagram(
            address: .domain("dns.test"),
            port: 5353,
            payload: Data([0xAB, 0xCD])
        )
        let datagram = try! XCTUnwrap(encodedUDP)
        var udpPadded = Data([0xFF, 0x00, 0x11])
        udpPadded.append(datagram)
        let udpSlice = udpPadded.dropFirst(3)
        XCTAssertNotEqual(udpSlice.startIndex, 0)
        guard case .value(let parsedUDP) = SOCKS5.parseUDPDatagram(udpSlice) else {
            return XCTFail("expected a parsed UDP datagram from a Data slice")
        }
        XCTAssertEqual(parsedUDP.address, .domain("dns.test"))
        XCTAssertEqual(parsedUDP.port, 5353)
        XCTAssertEqual(parsedUDP.payload, Data([0xAB, 0xCD]))

        // IPv6 reply from a slice.
        var ipv6Reply = Data([5, 0, 0, 4])
        ipv6Reply.append(contentsOf: [0x20, 0x01, 0x0D, 0xB8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x01])
        ipv6Reply.append(contentsOf: [0x01, 0xBB, 0x7F])
        var ipv6Padded = Data([0x55])
        ipv6Padded.append(ipv6Reply)
        guard case .value(let parsedIPv6) = SOCKS5.parseReply(ipv6Padded.dropFirst()) else {
            return XCTFail("expected a parsed IPv6 reply from a Data slice")
        }
        XCTAssertEqual(parsedIPv6.port, 443)
        XCTAssertEqual(parsedIPv6.consumedLength, 22)
        XCTAssertEqual(parsedIPv6.address, .ipv6([0x20, 0x01, 0x0D, 0xB8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x01]))

        // Method selection and auth reply from slices.
        var methodPadded = Data([0xAA, 0xBB])
        methodPadded.append(contentsOf: [5, 2])
        XCTAssertEqual(SOCKS5.parseMethodSelection(methodPadded.dropFirst(2)), .value(2))

        var authPadded = Data([0xCC])
        authPadded.append(contentsOf: [1, 0])
        XCTAssertEqual(SOCKS5.parseUsernamePasswordReply(authPadded.dropFirst()), .value(true))

        // Multi-segment coalesced replies consumed with Data(dropFirst:) keep parsing.
        let firstReply = Data([5, 0, 0, 1, 127, 0, 0, 1, 0x1F, 0x90])
        let secondReply = Data([5, 0, 0, 1, 10, 0, 0, 2, 0x00, 0x50])
        var stream = Data()
        stream.append(firstReply.prefix(3))
        XCTAssertEqual(SOCKS5.parseReply(stream), .incomplete)
        stream.append(contentsOf: firstReply.dropFirst(3))
        stream.append(secondReply)
        guard case .value(let firstParsed) = SOCKS5.parseReply(stream) else {
            return XCTFail("expected first coalesced reply")
        }
        XCTAssertEqual(firstParsed.consumedLength, 10)
        stream = Data(stream.dropFirst(firstParsed.consumedLength))
        XCTAssertEqual(stream.startIndex, 0)
        XCTAssertEqual(stream.count, secondReply.count)
        guard case .value(let secondParsed) = SOCKS5.parseReply(stream) else {
            return XCTFail("expected second coalesced reply")
        }
        XCTAssertEqual(secondParsed.address, .ipv4([10, 0, 0, 2]))
        XCTAssertEqual(secondParsed.port, 80)
        XCTAssertEqual(secondParsed.consumedLength, 10)
        stream = Data(stream.dropFirst(secondParsed.consumedLength))
        XCTAssertTrue(stream.isEmpty)
    }

    func testSOCKS5MalformedAddressesReturnInvalidNotIncomplete() {
        // Domain length zero is malformed, not merely incomplete.
        XCTAssertEqual(SOCKS5.parseReply(Data([5, 0, 0, 3, 0, 0, 53])), .invalid)
        XCTAssertEqual(SOCKS5.parseUDPDatagram(Data([0, 0, 0, 3, 0, 0, 53, 1, 2])), .invalid)

        // Invalid UTF-8 domain name is malformed.
        XCTAssertEqual(SOCKS5.parseReply(Data([5, 0, 0, 3, 2, 0xFF, 0xFE, 0, 53])), .invalid)
        XCTAssertEqual(SOCKS5.parseUDPDatagram(Data([0, 0, 0, 3, 2, 0xFF, 0xFE, 0, 53, 1])), .invalid)

        // Control/NUL bytes in a domain name are malformed.
        XCTAssertEqual(SOCKS5.parseReply(Data([5, 0, 0, 3, 3, 0x61, 0x00, 0x62, 0, 53])), .invalid)

        // Unknown address type.
        XCTAssertEqual(SOCKS5.parseReply(Data([5, 0, 0, 9, 0, 0])), .invalid)
        XCTAssertEqual(SOCKS5.parseUDPDatagram(Data([0, 0, 0, 9, 0, 0])), .invalid)

        // Truncated fixed/variable-length addresses remain incomplete.
        XCTAssertEqual(SOCKS5.parseReply(Data([5, 0, 0, 1, 1, 2, 3])), .incomplete)
        XCTAssertEqual(SOCKS5.parseUDPDatagram(Data([0, 0, 0, 4, 1, 2, 3, 4])), .incomplete)
        XCTAssertEqual(SOCKS5.parseReply(Data([5, 0, 0, 3, 4, 0x61])), .incomplete)
        XCTAssertEqual(SOCKS5.parseUDPDatagram(Data([0, 0, 0, 3, 2, 0x61])), .incomplete)

        // Complete address but missing port bytes is incomplete.
        XCTAssertEqual(SOCKS5.parseReply(Data([5, 0, 0, 3, 1, 0x61, 0x01])), .incomplete)
        XCTAssertEqual(SOCKS5.parseUDPDatagram(Data([0, 0, 0, 3, 1, 0x61, 0x01])), .incomplete)
    }

    func testAuthenticationRequiresNonEmptyUsernameAndPassword() {
        let valid = TransparentProxyConfiguration(
            proxyPort: 7897,
            proxyUsername: "user",
            proxyPassword: "secret"
        )
        XCTAssertTrue(valid.usesAuthentication)
        XCTAssertEqual(valid.authenticationCredentials?.username, "user")
        XCTAssertEqual(valid.authenticationCredentials?.password, "secret")

        let emptyPassword = TransparentProxyConfiguration(
            proxyPort: 7897,
            proxyUsername: "user",
            proxyPassword: ""
        )
        XCTAssertFalse(emptyPassword.usesAuthentication)
        XCTAssertNil(emptyPassword.authenticationCredentials)

        let emptyUsername = TransparentProxyConfiguration(
            proxyPort: 7897,
            proxyUsername: "",
            proxyPassword: "secret"
        )
        XCTAssertFalse(emptyUsername.usesAuthentication)

        let missingPassword = TransparentProxyConfiguration(
            proxyPort: 7897,
            proxyUsername: "user",
            proxyPassword: nil
        )
        XCTAssertFalse(missingPassword.usesAuthentication)

        let missingUsername = TransparentProxyConfiguration(
            proxyPort: 7897,
            proxyUsername: nil,
            proxyPassword: "secret"
        )
        XCTAssertFalse(missingUsername.usesAuthentication)

        // Provider dictionary round-trip keeps the same authentication decision.
        let decodedEmptyPassword = TransparentProxyConfiguration(
            providerConfiguration: emptyPassword.providerConfiguration()
        )
        XCTAssertFalse(decodedEmptyPassword?.usesAuthentication ?? true)
        let decodedValid = TransparentProxyConfiguration(
            providerConfiguration: valid.providerConfiguration()
        )
        XCTAssertTrue(decodedValid?.usesAuthentication ?? false)

        // SOCKS5 request encoding has the same non-empty requirement.
        XCTAssertNil(SOCKS5.usernamePasswordRequest(username: "user", password: ""))
        XCTAssertNil(SOCKS5.usernamePasswordRequest(username: "", password: "secret"))
    }

    func testBoundedQueueDropsOldestWhenFull() {
        var queue = BoundedQueue<Int>(capacity: 3)
        queue.append(contentsOf: [1, 2, 3])
        XCTAssertEqual(queue.elements, [1, 2, 3])
        XCTAssertEqual(queue.count, 3)
        queue.append(4)
        XCTAssertEqual(queue.elements, [2, 3, 4])
        queue.append(contentsOf: [5, 6, 7, 8])
        XCTAssertEqual(queue.elements, [6, 7, 8])
        XCTAssertEqual(queue.popFirst(), 6)
        XCTAssertEqual(queue.takeAll(), [7, 8])
        XCTAssertTrue(queue.isEmpty)
        XCTAssertEqual(queue.takeAll(), [])
        queue.append(contentsOf: [])
        XCTAssertTrue(queue.isEmpty)

        var tiny = BoundedQueue<String>(capacity: 0)
        XCTAssertEqual(tiny.capacity, 1)
        tiny.append("a")
        tiny.append("b")
        XCTAssertEqual(tiny.elements, ["b"])

        var preset = BoundedQueue<Int>(capacity: 2, elements: [10, 20, 30])
        XCTAssertEqual(preset.elements, [20, 30])
        preset.removeFirst(1)
        XCTAssertEqual(preset.elements, [30])
        preset.removeAll()
        XCTAssertTrue(preset.isEmpty)
    }

    func testDNSQueryTrackerIsolatesSameTransactionIDAcrossEndpointsAndExpires() {
        var tracker = DNSQueryTracker<String>(capacity: 2, lifetime: 10)
        let queryA = Data([0x12, 0x34, 0x01, 0x00, 0x00, 0x01])
        let queryB = Data([0x12, 0x34, 0x01, 0x00, 0x00, 0x01])
        let rewrittenA = try! XCTUnwrap(tracker.track(query: queryA, endpoint: "a", now: 0))
        let rewrittenB = try! XCTUnwrap(tracker.track(query: queryB, endpoint: "b", now: 1))
        let idA = transactionID(rewrittenA)
        let idB = transactionID(rewrittenB)
        XCTAssertNotEqual(idA, idB)
        XCTAssertNotEqual(idA, 0x1234)
        XCTAssertEqual(tracker.count, 2)
        XCTAssertEqual(tracker.pendingEntries[idA]?.endpoint, "a")
        XCTAssertEqual(tracker.pendingEntries[idA]?.originalTransactionID, 0x1234)
        XCTAssertEqual(tracker.pendingEntries[idB]?.endpoint, "b")

        // Responses only carry the upstream ID; the tracker restores the original ID and
        // routes the response to the endpoint that issued that query.
        let answerBytes = Data([0x81, 0x80, 0x00, 0x01])
        var responseForB = Data()
        responseForB.append(UInt8(truncatingIfNeeded: idB >> 8))
        responseForB.append(UInt8(truncatingIfNeeded: idB & 0xFF))
        responseForB.append(contentsOf: answerBytes)
        let resolvedB = tracker.resolve(response: responseForB, now: 2)
        var expectedB = Data([0x12, 0x34])
        expectedB.append(contentsOf: answerBytes)
        XCTAssertEqual(resolvedB?.endpoint, "b")
        XCTAssertEqual(resolvedB?.payload, expectedB)

        var responseForA = Data()
        responseForA.append(UInt8(truncatingIfNeeded: idA >> 8))
        responseForA.append(UInt8(truncatingIfNeeded: idA & 0xFF))
        responseForA.append(contentsOf: answerBytes)
        let resolvedA = tracker.resolve(response: responseForA, now: 2)
        XCTAssertEqual(resolvedA?.endpoint, "a")
        XCTAssertEqual(resolvedA?.payload, expectedB)
        XCTAssertTrue(tracker.isEmpty)

        // Unknown, duplicate and malformed responses are ignored.
        XCTAssertNil(tracker.resolve(response: responseForA, now: 2))
        XCTAssertNil(tracker.resolve(response: Data(), now: 2))
        XCTAssertNil(tracker.resolve(response: Data([0x12]), now: 2))
        XCTAssertNil(tracker.track(query: Data([0x12]), endpoint: "x", now: 2))
        XCTAssertNil(tracker.track(query: Data(), endpoint: "x", now: 2))

        // Expired entries are pruned and their late responses dropped.
        let expiring = try! XCTUnwrap(tracker.track(
            query: Data([0xAB, 0xCD, 0x00]),
            endpoint: "exp",
            now: 100
        ))
        let expiringID = transactionID(expiring)
        var expiringResponse = Data()
        expiringResponse.append(UInt8(truncatingIfNeeded: expiringID >> 8))
        expiringResponse.append(UInt8(truncatingIfNeeded: expiringID & 0xFF))
        expiringResponse.append(0x00)
        XCTAssertNil(tracker.resolve(response: expiringResponse, now: 110.01))
        XCTAssertTrue(tracker.isEmpty)

        // Capacity evicts the oldest pending query.
        let capQuery1 = Data([0x00, 0x01, 0xAA])
        let capQuery2 = Data([0x00, 0x02, 0xAA])
        let capQuery3 = Data([0x00, 0x03, 0xAA])
        tracker.removeAll()
        let rewritten1 = try! XCTUnwrap(tracker.track(query: capQuery1, endpoint: "first", now: 0))
        _ = try! XCTUnwrap(tracker.track(query: capQuery2, endpoint: "second", now: 1))
        let rewritten3 = try! XCTUnwrap(tracker.track(query: capQuery3, endpoint: "third", now: 2))
        XCTAssertEqual(tracker.count, 2)
        let id1 = transactionID(rewritten1)
        let id3 = transactionID(rewritten3)
        var evictedResponse = Data()
        evictedResponse.append(UInt8(truncatingIfNeeded: id1 >> 8))
        evictedResponse.append(UInt8(truncatingIfNeeded: id1 & 0xFF))
        evictedResponse.append(0x00)
        XCTAssertNil(tracker.resolve(response: evictedResponse, now: 2.5))
        var thirdResponse = Data()
        thirdResponse.append(UInt8(truncatingIfNeeded: id3 >> 8))
        thirdResponse.append(UInt8(truncatingIfNeeded: id3 & 0xFF))
        thirdResponse.append(0x00)
        XCTAssertEqual(tracker.resolve(response: thirdResponse, now: 2.5)?.endpoint, "third")

        // Slices with non-zero startIndex work for both queries and responses.
        tracker.removeAll()
        var paddedQuery = Data([0xAA, 0xBB])
        paddedQuery.append(contentsOf: [0x12, 0x34, 0x99])
        let querySlice = paddedQuery.dropFirst(2)
        XCTAssertNotEqual(querySlice.startIndex, 0)
        let sliceRewritten = try! XCTUnwrap(tracker.track(query: querySlice, endpoint: "slice", now: 3))
        let sliceID = transactionID(sliceRewritten)
        XCTAssertEqual(tracker.pendingEntries[sliceID]?.originalTransactionID, 0x1234)
        var paddedResponse = Data([0xEE])
        paddedResponse.append(contentsOf: [
            UInt8(truncatingIfNeeded: sliceID >> 8),
            UInt8(truncatingIfNeeded: sliceID & 0xFF),
            0x55,
        ])
        let responseSlice = paddedResponse.dropFirst(1)
        XCTAssertNotEqual(responseSlice.startIndex, 0)
        let resolvedSlice = tracker.resolve(response: responseSlice, now: 3.5)
        XCTAssertEqual(resolvedSlice?.endpoint, "slice")
        XCTAssertEqual(resolvedSlice?.payload, Data([0x12, 0x34, 0x55]))
    }

    func testBoundedDirectTableFloodStaysBoundedAndEvictsOldest() {
        var table = BoundedDirectTable<Int, Int>(
            configuration: .init(
                maxEndpoints: 64,
                maxPendingPerEndpoint: 4,
                maxPendingTotal: 256,
                maxPendingBytes: 64 * 1024,
                idleTimeout: 45
            )
        )
        var evictionCount = 0
        for key in 0..<5000 {
            let evicted = table.insert(key, forKey: key, now: TimeInterval(key))
            evictionCount += evicted.count
            XCTAssertTrue(
                table.appendPending(Data([UInt8(key & 0xFF)]), forKey: key, now: TimeInterval(key)),
                "append failed for key \(key)"
            )
        }
        XCTAssertEqual(table.count, 64)
        XCTAssertEqual(evictionCount, 5000 - 64)
        XCTAssertEqual(table.totalPendingCount, 64)
        XCTAssertEqual(table.totalPendingBytes, 64)
        XCTAssertNil(table.value(forKey: 0))
        XCTAssertEqual(table.value(forKey: 4936), 4936)
        XCTAssertEqual(table.value(forKey: 4999), 4999)
        XCTAssertEqual(table.pendingCount(forKey: 4936), 1)
    }

    func testBoundedDirectTableEnforcesPendingLimits() {
        var perEndpoint = BoundedDirectTable<Int, String>(
            configuration: .init(
                maxEndpoints: 4,
                maxPendingPerEndpoint: 2,
                maxPendingTotal: 3,
                maxPendingBytes: 10,
                idleTimeout: 30
            )
        )
        XCTAssertTrue(perEndpoint.insert("a", forKey: 1, now: 0).isEmpty)
        XCTAssertTrue(perEndpoint.appendPending(Data("aaa".utf8), forKey: 1, now: 0))
        XCTAssertTrue(perEndpoint.appendPending(Data("bbb".utf8), forKey: 1, now: 0))
        XCTAssertTrue(perEndpoint.appendPending(Data("ccc".utf8), forKey: 1, now: 0))
        XCTAssertEqual(perEndpoint.pendingCount(forKey: 1), 2)
        XCTAssertEqual(perEndpoint.totalPendingCount, 2)
        XCTAssertEqual(perEndpoint.totalPendingBytes, 6)

        // Ready takes the queued datagrams once and clears pending accounting.
        XCTAssertEqual(
            perEndpoint.markReady(forKey: 1, now: 1),
            [Data("bbb".utf8), Data("ccc".utf8)]
        )
        XCTAssertTrue(perEndpoint.isReady(forKey: 1))
        XCTAssertEqual(perEndpoint.totalPendingCount, 0)
        XCTAssertEqual(perEndpoint.totalPendingBytes, 0)
        XCTAssertFalse(perEndpoint.appendPending(Data("x".utf8), forKey: 1, now: 2))
        XCTAssertNil(perEndpoint.markReady(forKey: 999, now: 2))

        var global = BoundedDirectTable<Int, String>(
            configuration: .init(
                maxEndpoints: 4,
                maxPendingPerEndpoint: 2,
                maxPendingTotal: 3,
                maxPendingBytes: 10,
                idleTimeout: 30
            )
        )
        XCTAssertTrue(global.insert("a", forKey: 1, now: 0).isEmpty)
        XCTAssertTrue(global.insert("b", forKey: 2, now: 0).isEmpty)
        XCTAssertTrue(global.insert("c", forKey: 3, now: 0).isEmpty)
        XCTAssertTrue(global.appendPending(Data("aaa".utf8), forKey: 1, now: 0))
        XCTAssertTrue(global.appendPending(Data("bbb".utf8), forKey: 1, now: 0))
        XCTAssertTrue(global.appendPending(Data("cc".utf8), forKey: 2, now: 0))
        XCTAssertEqual(global.totalPendingCount, 3)
        XCTAssertEqual(global.totalPendingBytes, 8)
        // Global limit reached: drops this endpoint's oldest pending datagram first.
        XCTAssertTrue(global.appendPending(Data("dd".utf8), forKey: 2, now: 0))
        XCTAssertEqual(global.pendingCount(forKey: 2), 1)
        XCTAssertEqual(global.totalPendingCount, 3)
        XCTAssertEqual(global.totalPendingBytes, 8)
        // Cannot fit even after clearing this endpoint: reject the new datagram.
        XCTAssertFalse(global.appendPending(Data("zzzz".utf8), forKey: 3, now: 0))
        XCTAssertEqual(global.pendingCount(forKey: 3), 0)
        XCTAssertEqual(global.totalPendingCount, 3)
        XCTAssertEqual(global.totalPendingBytes, 8)
        XCTAssertEqual(global.pendingBytes(forKey: 2), 2)
    }

    func testBoundedDirectTableLRUAndIdleExpiry() {
        var lru = BoundedDirectTable<Int, String>(
            configuration: .init(maxEndpoints: 3, idleTimeout: 30)
        )
        XCTAssertTrue(lru.insert("a", forKey: 1, now: 0).isEmpty)
        XCTAssertTrue(lru.insert("b", forKey: 2, now: 1).isEmpty)
        XCTAssertTrue(lru.insert("c", forKey: 3, now: 2).isEmpty)
        lru.touch(1, now: 5)
        let evicted = lru.insert("d", forKey: 4, now: 6)
        XCTAssertEqual(evicted.map(\.key), [2])
        XCTAssertEqual(evicted.first?.value, "b")
        XCTAssertNil(lru.value(forKey: 2))
        XCTAssertEqual(lru.value(forKey: 1), "a")
        XCTAssertEqual(lru.count, 3)

        var idle = BoundedDirectTable<Int, String>(
            configuration: .init(maxEndpoints: 4, idleTimeout: 30)
        )
        XCTAssertTrue(idle.insert("a", forKey: 1, now: 0).isEmpty)
        XCTAssertTrue(idle.insert("b", forKey: 2, now: 10).isEmpty)
        XCTAssertTrue(idle.appendPending(Data("pending".utf8), forKey: 2, now: 10))
        idle.touch(1, now: 25)
        XCTAssertTrue(idle.pruneExpired(now: 39).isEmpty)
        let expired = idle.pruneExpired(now: 40)
        XCTAssertEqual(expired.map(\.key), [2])
        XCTAssertNil(idle.value(forKey: 2))
        XCTAssertEqual(idle.totalPendingCount, 0)
        XCTAssertEqual(idle.totalPendingBytes, 0)
        XCTAssertEqual(idle.value(forKey: 1), "a")
        let remaining = idle.pruneExpired(now: 55)
        XCTAssertEqual(remaining.map(\.key), [1])
        XCTAssertTrue(idle.isEmpty)

        let allEvicted = lru.removeAll()
        XCTAssertEqual(Set(allEvicted.map(\.key)), Set([1, 3, 4]))
        XCTAssertTrue(lru.isEmpty)
    }

    private func transactionID(_ data: Data) -> UInt16 {
        let base = data.startIndex
        return UInt16(data[base]) << 8 | UInt16(data[base + 1])
    }
}
