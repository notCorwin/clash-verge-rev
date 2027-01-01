import XCTest
@testable import ClashVergeCore

final class DeepLinkParserTests: XCTestCase {
    func testPlainEncodedDeepLink() throws {
        let url = try XCTUnwrap(URL(string: "clash://install-config?name=Work%20VPN&url=https%3A%2F%2Fexample.invalid%2Fsub"))
        let result = try XCTUnwrap(DeepLinkParser.parse(url))
        XCTAssertEqual(result.subscriptionURL, "https://example.invalid/sub")
        XCTAssertEqual(result.name, "Work VPN")
    }

    func testUnescapedSubscriptionQueryIsPreserved() throws {
        let url = try XCTUnwrap(URL(string: "clash://install-config?name=Work%20VPN&url=https://example.invalid/sub?a=1&b=2"))
        let result = try XCTUnwrap(DeepLinkParser.parse(url))
        XCTAssertEqual(result.subscriptionURL, "https://example.invalid/sub?a=1&b=2")
        XCTAssertEqual(result.name, "Work VPN")
    }

    func testTrailingNameParameterIsSeparated() throws {
        let url = try XCTUnwrap(URL(string: "clash-verge://install-config?url=https%3A%2F%2Fexample.invalid%2Fsub%3Fa%3D1%26b%3D2&name=Second"))
        let result = try XCTUnwrap(DeepLinkParser.parse(url))
        XCTAssertEqual(result.subscriptionURL, "https://example.invalid/sub?a=1&b=2")
        XCTAssertEqual(result.name, "Second")
    }

    func testDoubleEncodedURLIsDecodedButInnerEscapesArePreserved() throws {
        let url = try XCTUnwrap(URL(string: "clash-verge://install-config?url=https%253A%252F%252Fexample.invalid%252Fsub&name=Work%20VPN"))
        let result = try XCTUnwrap(DeepLinkParser.parse(url))
        XCTAssertEqual(result.subscriptionURL, "https://example.invalid/sub")
        XCTAssertEqual(result.name, "Work VPN")

        let nested = try XCTUnwrap(URL(string: "clash-verge://install-config?url=https%3A%2F%2Fexample.com%2Fsub%3Ftoken%3Dabc%252Bdef"))
        let nestedResult = try XCTUnwrap(DeepLinkParser.parse(nested))
        XCTAssertEqual(nestedResult.subscriptionURL, "https://example.com/sub?token=abc%2Bdef")
    }

    func testUrlParameterMustBeAWholeParameterName() throws {
        let prefixedName = try XCTUnwrap(URL(string: "clash://install-config?name=myurl=notes&url=https://example.invalid/sub"))
        let result = try XCTUnwrap(DeepLinkParser.parse(prefixedName))
        XCTAssertEqual(result.subscriptionURL, "https://example.invalid/sub")
        XCTAssertEqual(result.name, "myurl=notes")

        let curl = try XCTUnwrap(URL(string: "clash://install-config?curl=https://example.invalid/sub"))
        XCTAssertNil(DeepLinkParser.parse(curl))
    }

    func testRejectsOtherSchemesAndMissingOrInvalidURLs() throws {
        let http = try XCTUnwrap(URL(string: "https://example.invalid/sub"))
        XCTAssertNil(DeepLinkParser.parse(http))
        let missing = try XCTUnwrap(URL(string: "clash://install-config?name=Work"))
        XCTAssertNil(DeepLinkParser.parse(missing))
        let ftp = try XCTUnwrap(URL(string: "clash://install-config?url=ftp%3A%2F%2Fexample.invalid%2Fsub"))
        XCTAssertNil(DeepLinkParser.parse(ftp))
    }

    func testFragmentIsNotPartOfQueryParameters() throws {
        let url = try XCTUnwrap(URL(string: "clash://install-config?url=https%3A%2F%2Fexample.invalid%2Fsub%3Ftoken%3D1&name=Work%20VPN#section&name=fragment"))
        let result = try XCTUnwrap(DeepLinkParser.parse(url))
        XCTAssertEqual(result.subscriptionURL, "https://example.invalid/sub?token=1")
        XCTAssertEqual(result.name, "Work VPN")
    }

    func testFormDecodesPlusAsSpaceInNameParameters() throws {
        let prefix = try XCTUnwrap(URL(string: "clash://install-config?name=Work+VPN&url=https%3A%2F%2Fexample.invalid%2Fsub"))
        let prefixResult = try XCTUnwrap(DeepLinkParser.parse(prefix))
        XCTAssertEqual(prefixResult.name, "Work VPN")
        XCTAssertEqual(prefixResult.subscriptionURL, "https://example.invalid/sub")

        let trailing = try XCTUnwrap(URL(string: "clash-verge://install-config?url=https%3A%2F%2Fexample.invalid%2Fsub&name=Office+VPN"))
        let trailingResult = try XCTUnwrap(DeepLinkParser.parse(trailing))
        XCTAssertEqual(trailingResult.name, "Office VPN")

        // An encoded plus sign stays a plus sign (it is not a form-space marker).
        let encodedPlus = try XCTUnwrap(URL(string: "clash://install-config?url=https%3A%2F%2Fexample.invalid%2Fsub&name=A%2BB"))
        XCTAssertEqual(try XCTUnwrap(DeepLinkParser.parse(encodedPlus)).name, "A+B")
    }

    func testEncodedTargetURIPreservesPlusCharacters() throws {
        let url = try XCTUnwrap(URL(
            string: "clash://install-config?name=Work+VPN&url=https%3A%2F%2Fexample.invalid%2Fsub%3Ftoken%3Da%2Bb%26x%3D1"
        ))
        let result = try XCTUnwrap(DeepLinkParser.parse(url))
        XCTAssertEqual(result.subscriptionURL, "https://example.invalid/sub?token=a+b&x=1")
        XCTAssertEqual(result.name, "Work VPN")
    }

    func testTrailingNameStopsAtNextOuterParameter() throws {
        let url = try XCTUnwrap(URL(string: "clash-verge://install-config?url=https%3A%2F%2Fexample.invalid%2Fsub%3Fa%3D1&name=Second+Profile&extra=ignored"))
        let result = try XCTUnwrap(DeepLinkParser.parse(url))
        XCTAssertEqual(result.subscriptionURL, "https://example.invalid/sub?a=1")
        XCTAssertEqual(result.name, "Second Profile")
    }
}
