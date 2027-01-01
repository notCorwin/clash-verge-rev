import Foundation
import XCTest
@testable import ClashVergeCore

final class YAMLTests: XCTestCase {
    func testParsesRealisticClashConfig() throws {
        let text = """
        # Clash configuration
        mixed-port: 7890
        allow-lan: false
        mode: rule
        log-level: info
        external-controller: 127.0.0.1:9090
        proxies:
          - name: "🇭🇰 香港 01"
            type: ss
            server: 1.2.3.4
            port: 443
            cipher: aes-256-gcm
            password: "pass:word # not a comment"
            udp: true
            plugin-opts:
              mode: websocket
          - {name: "vmess", type: vmess, server: v.example.com, port: 443, uuid: abc, alterId: 0, cipher: auto, tls: true, alpn: [h2, "http/1.1"]}
        proxy-groups:
          - name: "🚀 节点选择"
            type: select
            proxies:
              - "🇭🇰 香港 01"
              - DIRECT
            url: https://www.gstatic.com/generate_204
            interval: 300
        rules:
        - DOMAIN-SUFFIX,google.com,🚀 节点选择
        - GEOIP,CN,DIRECT
        - MATCH,DIRECT
        dns:
          enable: true
          listen: 0.0.0.0:1053
          enhanced-mode: fake-ip
          fake-ip-range: 198.18.0.1/16
          nameserver:
            - 223.5.5.5
            - https://doh.pub/dns-query
          fallback:
            - tls://dns.google:853
          fake-ip-filter:
            - '*.lan'
            - "+.local"
        hosts:
          'example.com': 1.2.3.4
          "multi.word": [1.1.1.1, 2.2.2.2]
        script: |
          function main(config, profileName) {
            return config;
          }
        folded: >-
          hello
          world
        plainmulti: this is
          a long line
        """

        let value = try YAMLValue.parse(text)
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(object["mixed-port"]?.intValue, 7890)
        XCTAssertEqual(object["allow-lan"]?.boolValue, false)
        XCTAssertEqual(object["external-controller"]?.stringValue, "127.0.0.1:9090")
        XCTAssertEqual(object["proxies"]?.arrayValue?.count, 2)

        let firstProxy = try XCTUnwrap(object["proxies"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(firstProxy["name"]?.stringValue, "🇭🇰 香港 01")
        XCTAssertEqual(firstProxy["password"]?.stringValue, "pass:word # not a comment")
        XCTAssertEqual(firstProxy["port"]?.intValue, 443)
        XCTAssertEqual(firstProxy["plugin-opts"]?.objectValue?["mode"]?.stringValue, "websocket")

        let secondProxy = try XCTUnwrap(object["proxies"]?.arrayValue?[1].objectValue)
        XCTAssertEqual(secondProxy["tls"]?.boolValue, true)
        XCTAssertEqual(secondProxy["alpn"]?.arrayValue?.compactMap(\.stringValue), ["h2", "http/1.1"])

        let group = try XCTUnwrap(object["proxy-groups"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(group["name"]?.stringValue, "🚀 节点选择")
        XCTAssertEqual(group["proxies"]?.arrayValue?.compactMap(\.stringValue), ["🇭🇰 香港 01", "DIRECT"])
        XCTAssertEqual(group["url"]?.stringValue, "https://www.gstatic.com/generate_204")

        XCTAssertEqual(object["rules"]?.arrayValue?.compactMap(\.stringValue), [
            "DOMAIN-SUFFIX,google.com,🚀 节点选择",
            "GEOIP,CN,DIRECT",
            "MATCH,DIRECT",
        ])
        XCTAssertEqual(object["dns"]?.objectValue?["nameserver"]?.arrayValue?.compactMap(\.stringValue), [
            "223.5.5.5",
            "https://doh.pub/dns-query",
        ])
        XCTAssertEqual(object["hosts"]?.objectValue?["multi.word"]?.arrayValue?.compactMap(\.stringValue), ["1.1.1.1", "2.2.2.2"])
        XCTAssertEqual(object["script"]?.stringValue, "function main(config, profileName) {\n  return config;\n}\n")
        XCTAssertEqual(object["folded"]?.stringValue, "hello world")
        XCTAssertEqual(object["plainmulti"]?.stringValue, "this is a long line")

        let serialized = value.serialize()
        let reparsed = try YAMLValue.parse(serialized)
        XCTAssertEqual(reparsed, value)
    }

    func testBlockScalarsAndChomping() throws {
        let value = try YAMLValue.parse("""
        clip: |
          a
          b
        strip: |-
          a
          b
        keep: |+
          a
          b

        fold: >
          hello
          world
        foldstrip: >-
          one
          two
        indented: |
          root
            child
          end
        explicit: |2
            two
        """)
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(object["clip"]?.stringValue, "a\nb\n")
        XCTAssertEqual(object["strip"]?.stringValue, "a\nb")
        XCTAssertEqual(object["keep"]?.stringValue, "a\nb\n\n")
        XCTAssertEqual(object["fold"]?.stringValue, "hello world\n")
        XCTAssertEqual(object["foldstrip"]?.stringValue, "one two")
        XCTAssertEqual(object["indented"]?.stringValue, "root\n  child\nend\n")
        XCTAssertEqual(object["explicit"]?.stringValue, "  two\n")

        let keepEOF = try YAMLValue.parse("keep: |+\n  a\n\n")
        XCTAssertEqual(keepEOF["keep"]?.stringValue, "a\n\n")

        let foldedBlank = try YAMLValue.parse("folded: >\n  a\n\n  b\n")
        XCTAssertEqual(foldedBlank["folded"]?.stringValue, "a\nb\n")

        let reparsed = try YAMLValue.parse(value.serialize())
        XCTAssertEqual(reparsed, value)
    }

    func testInlineFlowCollectionsAndComments() throws {
        let value = try YAMLValue.parse("""
        a: [1, # first
          2, # second
          3]
        b: {x: 1, # comment
          y: 2}
        c: {url: https://x.test/a#frag, hash: "a # b"}
        nested: {a: [x, y], b: {c: "d"}}
        list: [
          {name: a, port: 1},
          {name: b, port: 2} # trailing comment
        ]
        empty_list: []
        empty_map: {}
        apostrophe: {name: Bob's node, port: 1}
        """)
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(object["a"]?.arrayValue?.compactMap(\.intValue), [1, 2, 3])
        XCTAssertEqual(object["b"]?.objectValue?["y"]?.intValue, 2)
        XCTAssertEqual(object["c"]?.objectValue?["url"]?.stringValue, "https://x.test/a#frag")
        XCTAssertEqual(object["c"]?.objectValue?["hash"]?.stringValue, "a # b")
        XCTAssertEqual(object["apostrophe"]?.objectValue?["name"]?.stringValue, "Bob's node")
        XCTAssertEqual(object["apostrophe"]?.objectValue?["port"]?.intValue, 1)
        XCTAssertEqual(object["nested"]?.objectValue?["a"]?.arrayValue?.compactMap(\.stringValue), ["x", "y"])
        XCTAssertEqual(object["nested"]?.objectValue?["b"]?.objectValue?["c"]?.stringValue, "d")
        XCTAssertEqual(object["list"]?.arrayValue?.count, 2)
        XCTAssertEqual(object["list"]?.arrayValue?[1].objectValue?["port"]?.intValue, 2)
        XCTAssertEqual(object["empty_list"]?.arrayValue?.isEmpty, true)
        XCTAssertEqual(object["empty_map"]?.objectValue?.isEmpty, true)
        XCTAssertEqual(try YAMLValue.parse(value.serialize()), value)
    }

    func testQuotedStringsKeysAndScalarTyping() throws {
        let value = try YAMLValue.parse("""
        ---
        # document start and comment
        "a: b": 'it''s'
        double: "line\\nnext \\u4f60\\u597d \\"q\\" \\\\ end"
        vertical: "one
          two"
        empty: ""
        empty_plain:
        url: https://example.com/a#frag
        num_str: "123"
        bool_str: "true"
        yes_word: yes
        no_word: no
        on_word: on
        off_word: off
        bool_true: true
        bool_false: false
        null_tilde: ~
        null_word: null
        hex: 0x1f
        octal: 0o10
        binary: 0b101
        int: -42
        float: 1.5e2
        short-id: 1234e123
        ...
        """)
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(object["a: b"]?.stringValue, "it's")
        XCTAssertEqual(object["double"]?.stringValue, "line\nnext 你好 \"q\" \\ end")
        XCTAssertEqual(object["vertical"]?.stringValue, "one two")
        XCTAssertEqual(object["empty"]?.stringValue, "")
        XCTAssertEqual(object["empty_plain"]?.isNull, true)
        XCTAssertEqual(object["url"]?.stringValue, "https://example.com/a#frag")
        XCTAssertEqual(object["num_str"]?.stringValue, "123")
        XCTAssertEqual(object["bool_str"]?.stringValue, "true")
        XCTAssertEqual(object["yes_word"]?.stringValue, "yes")
        XCTAssertEqual(object["no_word"]?.stringValue, "no")
        XCTAssertEqual(object["on_word"]?.stringValue, "on")
        XCTAssertEqual(object["off_word"]?.stringValue, "off")
        XCTAssertEqual(object["bool_true"]?.boolValue, true)
        XCTAssertEqual(object["bool_false"]?.boolValue, false)
        XCTAssertTrue(object["null_tilde"]?.isNull ?? false)
        XCTAssertTrue(object["null_word"]?.isNull ?? false)
        XCTAssertEqual(object["hex"]?.intValue, 31)
        XCTAssertEqual(object["octal"]?.intValue, 8)
        XCTAssertEqual(object["binary"]?.intValue, 5)
        XCTAssertEqual(object["int"]?.intValue, -42)
        XCTAssertEqual(object["float"]?.doubleValue, 150)
        XCTAssertEqual(object["short-id"]?.stringValue, "1234e123")
        XCTAssertEqual(try YAMLValue.parse(value.serialize()), value)
    }

    func testAnchorsAliasesTagsAndMergeKeys() throws {
        let value = try YAMLValue.parse("""
        base: &base
          a: 1
          b: 2
        ref: *base
        other: &o {x: y}
        merged:
          <<: [*base, *o]
          c: 3
        override:
          <<: *base
          a: 99
        tagged_str: !!str 123
        tagged_int: !!int "42"
        tagged_float: !!float "1.5"
        tagged_bool: !!bool "true"
        tagged_null: !!null whatever
        custom_tag: !mytag value
        unknown_alias: *does_not_exist
        """)
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(object["ref"]?.objectValue?["a"]?.intValue, 1)
        XCTAssertEqual(object["merged"]?.objectValue?["a"]?.intValue, 1)
        XCTAssertEqual(object["merged"]?.objectValue?["x"]?.stringValue, "y")
        XCTAssertEqual(object["merged"]?.objectValue?["c"]?.intValue, 3)
        XCTAssertEqual(object["override"]?.objectValue?["a"]?.intValue, 99)
        XCTAssertEqual(object["override"]?.objectValue?["b"]?.intValue, 2)
        XCTAssertEqual(object["tagged_str"]?.stringValue, "123")
        XCTAssertEqual(object["tagged_int"]?.intValue, 42)
        XCTAssertEqual(object["tagged_float"]?.doubleValue, 1.5)
        XCTAssertEqual(object["tagged_bool"]?.boolValue, true)
        XCTAssertTrue(object["tagged_null"]?.isNull ?? false)
        XCTAssertEqual(object["custom_tag"]?.stringValue, "value")
        XCTAssertTrue(object["unknown_alias"]?.isNull ?? false)
        XCTAssertEqual(try YAMLValue.parse(value.serialize()), value)
    }

    func testNestedSequencesAndEmptyDocuments() throws {
        let value = try YAMLValue.parse("""
        matrix:
        - - a
          - b
        - - c
        nested:
          -
            name: item
            values:
              - 1
              - 2
        """)
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(object["matrix"]?.arrayValue?[0].arrayValue?.compactMap(\.stringValue), ["a", "b"])
        XCTAssertEqual(object["matrix"]?.arrayValue?[1].arrayValue?.compactMap(\.stringValue), ["c"])
        XCTAssertEqual(object["nested"]?.arrayValue?.first?.objectValue?["name"]?.stringValue, "item")
        XCTAssertEqual(object["nested"]?.arrayValue?.first?.objectValue?["values"]?.arrayValue?.compactMap(\.intValue), [1, 2])

        XCTAssertTrue(try YAMLValue.parse("").isNull)
        XCTAssertTrue(try YAMLValue.parse("# only comments\n\n").isNull)
        let bomValue = try YAMLValue.parse("\u{FEFF}a: 1\n")
        XCTAssertEqual(bomValue["a"]?.intValue, 1)
        let inlineDoc = try YAMLValue.parse("--- [1, 2]\n")
        XCTAssertEqual(inlineDoc.arrayValue?.compactMap(\.intValue), [1, 2])
        let docEnd = try YAMLValue.parse("---\na: 1\n...\nignored: true\n")
        XCTAssertEqual(docEnd.objectValue?["a"]?.intValue, 1)
        XCTAssertNil(docEnd.objectValue?["ignored"])
    }

    func testSerializerRoundTripsTrickyStringsAndKeys() throws {
        let strings: [String] = [
            "", " leading", "trailing ", "true", "false", "null", "~", "yes", "no", "on", "off", "y", "n",
            "123", "-123", "+5", "1.5", "1e3", "0x10", "0o10", "0b10", ".inf", "-.inf", ".NaN",
            "- item", "? q", ": colon", ",comma", "[bracket]", "{brace}", "#hash", "&anchor", "*alias",
            "!tag", "|pipe", ">gt", "'quote", "\"dquote", "%percent", "@at", "`backtick", "a: b", "a #b",
            "line1\nline2", "trailing:", "multi\tcol", "https://example.com/a#b", "a'b.*",
            "DOMAIN-SUFFIX,google.com,Proxy", "1.2.3.4", "[::1]", "<<", "inline {a} [b]", " ", "\n", "a\r\nb",
        ]
        var map: [String: YAMLValue] = [:]
        for (index, string) in strings.enumerated() {
            map["k\(index)"] = .string(string)
        }
        map["a: b"] = .string("colon key")
        map["key #x"] = .string("hash key")
        map["123"] = .string("num key")
        map["true"] = .string("bool key")
        map[""] = .string("empty key")
        map["with\nnewline"] = .string("newline key")
        map["<<"] = .string("merge key")

        let value = YAMLValue.object(map)
        let serialized = value.serialize()
        let reparsed = try YAMLValue.parse(serialized)
        XCTAssertEqual(reparsed, value)
        XCTAssertEqual(value.serialize(), serialized)
        XCTAssertTrue(serialized.contains("\"true\": bool key"))
        XCTAssertTrue(serialized.contains("\"\": empty key"))
        XCTAssertTrue(serialized.contains("\"a: b\": colon key"))

        // Sorted deterministic keys.
        let simple = YAMLValue.object(["z": .int(1), "a": .int(2), "m": .int(3)])
        XCTAssertEqual(simple.serialize(), "a: 2\nm: 3\nz: 1\n")
        XCTAssertEqual(YAMLValue.array([]).serialize(), "[]\n")
        XCTAssertEqual(YAMLValue.object([:]).serialize(), "{}\n")
        XCTAssertEqual(YAMLValue.array([.array([.string("a"), .string("b")])]).serialize(), "- - a\n  - b\n")
    }

    func testSerializerRoundTripsScalarValuesAndNumbers() throws {
        let values: [YAMLValue] = [
            .null, .bool(true), .bool(false), .int(0), .int(-42), .double(1.5), .double(-0.0),
            .double(1e20), .string("x"), .array([]), .object([:]),
        ]
        for value in values {
            let serialized = value.serialize()
            let reparsed = try YAMLValue.parse(serialized)
            XCTAssertEqual(reparsed, value, "round trip failed for \(value) via \(serialized)")
        }
        XCTAssertEqual(try YAMLValue.parse(YAMLValue.double(.infinity).serialize()).doubleValue, .infinity)
        XCTAssertEqual(try YAMLValue.parse(YAMLValue.double(-.infinity).serialize()).doubleValue, -.infinity)
        XCTAssertTrue(try YAMLValue.parse(YAMLValue.double(.nan).serialize()).doubleValue?.isNaN ?? false)
    }

    func testJSONBridge() throws {
        let json = "{\"a\":1,\"b\":true,\"c\":[1,2.5,\"x\"],\"d\":null,\"e\":{\"nested\":\"yes\"}}"
        let value = try YAMLValue.parseJSON(Data(json.utf8))
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(object["a"]?.intValue, 1)
        XCTAssertEqual(object["b"]?.boolValue, true)
        XCTAssertEqual(object["c"]?.arrayValue?.count, 3)
        XCTAssertEqual(object["c"]?.arrayValue?[1].doubleValue, 2.5)
        XCTAssertTrue(object["d"]?.isNull ?? false)
        XCTAssertEqual(object["e"]?.objectValue?["nested"]?.stringValue, "yes")

        let roundTrip = try YAMLValue.parseJSON(value.jsonData(pretty: true))
        XCTAssertEqual(roundTrip, value)
        XCTAssertFalse(value.jsonString.contains("\n"))
        XCTAssertEqual(try YAMLValue.parseJSON(Data(value.jsonString.utf8)), value)

        let fragment = try YAMLValue.parseJSON(Data("42".utf8))
        XCTAssertEqual(fragment.intValue, 42)
        let arrayFragment = try YAMLValue.parseJSON(Data("[true, null]".utf8))
        XCTAssertEqual(arrayFragment.arrayValue?.count, 2)

        let fromAny: YAMLValue = .init(any: [
            "string": "hello",
            "int": NSNumber(value: 7),
            "bool": NSNumber(value: true),
            "double": NSNumber(value: 2.5),
            "null": NSNull(),
            "array": [NSNumber(value: 1), "two"],
        ])
        let fromAnyObject = try XCTUnwrap(fromAny.objectValue)
        XCTAssertEqual(fromAnyObject["string"]?.stringValue, "hello")
        XCTAssertEqual(fromAnyObject["int"]?.intValue, 7)
        XCTAssertEqual(fromAnyObject["bool"]?.boolValue, true)
        XCTAssertEqual(fromAnyObject["double"]?.doubleValue, 2.5)
        XCTAssertTrue(fromAnyObject["null"]?.isNull ?? false)
        XCTAssertEqual(fromAnyObject["array"]?.arrayValue?.first?.intValue, 1)

        let objectAny = try XCTUnwrap(value.anyValue as? [String: Any])
        XCTAssertEqual(objectAny["a"] as? Int, 1)
        XCTAssertFalse(try value.jsonData(pretty: false).isEmpty)
        XCTAssertFalse(try value.jsonData(pretty: true).isEmpty)

        XCTAssertThrowsError(try YAMLValue.parseJSON(Data("{bad json".utf8))) { error in
            XCTAssertTrue(error is YAMLError)
        }
    }

    func testAccessorsAndSubscripts() {
        var value: YAMLValue = .object([
            "a": .int(1),
            "b": .double(2.0),
            "c": .string("3"),
            "d": .string("3.5"),
            "e": .string("true"),
            "f": .bool(true),
            "g": .string("x"),
            "n": .null,
        ])
        XCTAssertEqual(value["a"]?.intValue, 1)
        XCTAssertEqual(value["b"]?.intValue, 2)
        XCTAssertEqual(value["c"]?.intValue, 3)
        XCTAssertEqual(value["d"]?.intValue, nil)
        XCTAssertEqual(value["e"]?.intValue, nil)
        XCTAssertEqual(value["f"]?.boolValue, true)
        XCTAssertEqual(value["f"]?.intValue, nil)
        XCTAssertEqual(value["a"]?.stringValue, nil)
        XCTAssertEqual(value["a"]?.scalarString, "1")
        XCTAssertEqual(value["g"]?.stringValue, "x")
        XCTAssertEqual(value["b"]?.doubleValue, 2.0)
        XCTAssertEqual(value["c"]?.doubleValue, 3.0)
        XCTAssertEqual(value["f"]?.scalarString, "true")
        XCTAssertEqual(value["n"]?.isNull, true)
        XCTAssertEqual(value["n"]?.scalarString, nil)
        XCTAssertNil(value["missing"])
        XCTAssertEqual(value.arrayValue, nil)

        value["a"] = nil
        XCTAssertNil(value["a"])
        value["new"] = .int(5)
        XCTAssertEqual(value["new"]?.intValue, 5)
        value = .string("scalar")
        value["made"] = .bool(true)
        XCTAssertEqual(value.objectValue?["made"]?.boolValue, true)

        var array: YAMLValue = .array([.int(1), .int(2)])
        XCTAssertEqual(array[1]?.intValue, 2)
        XCTAssertNil(array[5])
        array[1] = .int(9)
        array[2] = .int(3)
        array[0] = nil
        XCTAssertEqual(array.arrayValue?.compactMap(\.intValue), [9, 3])
        var scalar: YAMLValue = .int(1)
        scalar[0] = .string("first")
        XCTAssertEqual(scalar.arrayValue?.first?.stringValue, "first")
    }

    func testParseErrorsIncludeLineNumbers() {
        XCTAssertThrowsError(try YAMLValue.parse("a:\n  b: [1, 2\n")) { error in
            guard let yamlError = error as? YAMLError else {
                XCTFail("Expected YAMLError, got \(error)")
                return
            }
            XCTAssertGreaterThan(yamlError.line, 0)
            XCTAssertFalse(yamlError.errorDescription?.isEmpty ?? true)
        }
        XCTAssertThrowsError(try YAMLValue.parse("a: \"unterminated\n")) { error in
            XCTAssertTrue(error is YAMLError)
        }
        let direct = YAMLError(line: 3, message: "bad")
        XCTAssertEqual(direct, YAMLError(line: 3, message: "bad"))
        XCTAssertTrue(direct.errorDescription?.contains("line 3") ?? false)
    }

    func testDeepNestingIsRejectedInsteadOfOverflowingTheStack() {
        let depth = 400
        let flow = "a: " + String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        XCTAssertThrowsError(try YAMLValue.parse(flow)) { error in
            XCTAssertTrue(error is YAMLError)
        }
        var block = ""
        for index in 0..<depth {
            block += String(repeating: "  ", count: index) + "k\(index):\n"
        }
        block += String(repeating: "  ", count: depth) + "value"
        XCTAssertThrowsError(try YAMLValue.parse(block)) { error in
            XCTAssertTrue(error is YAMLError)
        }
    }

    func testIntegerAccessorsRejectOutOfRangeDoublesAndStrings() throws {
        let value = try YAMLValue.parse("""
        boundary: 9223372036854775808.0
        text: "9223372036854775808"
        tagged: !!int 9223372036854775808.0
        valid: 42.0
        valid_text: "42"
        """)
        XCTAssertNil(value["boundary"]?.intValue)
        XCTAssertNil(value["text"]?.intValue)
        XCTAssertEqual(value["tagged"]?.doubleValue, 9223372036854775808.0)
        XCTAssertNil(value["tagged"]?.intValue)
        XCTAssertEqual(value["valid"]?.intValue, 42)
        XCTAssertEqual(value["valid_text"]?.intValue, 42)
    }

    func testCommentsAreStrippedBeforeStructureDetectionAndKeptInScalars() throws {
        let value = try YAMLValue.parse("""
        # a: b
        key: value # note: direct
        "quoted # key": "quoted: # value" # trailing: comment
        script: | # note: header
          # keep: this
          text # also keep
        rules:
          - DOMAIN,foo,DIRECT # note: direct
          - "DOMAIN,bar,DIRECT # note: quoted"
          - 'single: # keep'
          - "DOMAIN,baz,DIRECT" # note: direct
        """)
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertNil(object["# a"])
        XCTAssertEqual(object["key"]?.stringValue, "value")
        XCTAssertEqual(object["quoted # key"]?.stringValue, "quoted: # value")
        XCTAssertEqual(object["script"]?.stringValue, "# keep: this\ntext # also keep\n")
        XCTAssertEqual(object["rules"]?.arrayValue?.compactMap(\.stringValue), [
            "DOMAIN,foo,DIRECT",
            "DOMAIN,bar,DIRECT # note: quoted",
            "single: # keep",
            "DOMAIN,baz,DIRECT",
        ])

        XCTAssertEqual(try YAMLValue.parse("plain # a: b\n").stringValue, "plain")
        XCTAssertTrue(try YAMLValue.parse("# a: b\n\n").isNull)
    }

    func testLargeMultilineQuotedAndFlowInputsParseLinearly() throws {
        let partCount = 1_200
        var yaml = "quoted: \"begin\n"
        for index in 0..<partCount {
            yaml += "  part-\(index)\n"
        }
        yaml += "  end\"\n"
        let quoted = try YAMLValue.parse(yaml)
        let expected = "begin " + (0..<partCount).map { "part-\($0)" }.joined(separator: " ") + " end"
        XCTAssertEqual(quoted["quoted"]?.stringValue, expected)

        let items = (0..<800).map { "\"item-\($0) # frag: \($0)\"" }.joined(separator: ", ")
        let flowYAML = "items: [" + items + "]\n"
        let flow = try YAMLValue.parse(flowYAML)
        let array = try XCTUnwrap(flow["items"]?.arrayValue)
        XCTAssertEqual(array.count, 800)
        XCTAssertEqual(array.first?.stringValue, "item-0 # frag: 0")
        XCTAssertEqual(array.last?.stringValue, "item-799 # frag: 799")
    }

    func testAliasExpansionBudgetRejectsBombsAndDeepExpansion() throws {
        let bomb = """
        a: &a [x, x, x, x]
        b: &b [*a, *a, *a, *a]
        c: &c [*b, *b, *b, *b]
        d: &d [*c, *c, *c, *c]
        e: &e [*d, *d, *d, *d]
        """
        XCTAssertThrowsError(try YAMLValue.parse(bomb, aliasNodeBudget: 200, aliasDepthLimit: 16)) { error in
            XCTAssertTrue(error is YAMLError)
        }
        XCTAssertThrowsError(try YAMLValue.parse("a: &a [x, x, x, x]\nref: *a\n", aliasNodeBudget: 3, aliasDepthLimit: 16)) { error in
            XCTAssertTrue(error is YAMLError)
        }

        let deep = "a: &a [x]\nb: &b [*a]\nc: [*b]\n"
        XCTAssertThrowsError(try YAMLValue.parse(deep, aliasNodeBudget: 1_000, aliasDepthLimit: 2)) { error in
            guard let yamlError = error as? YAMLError else {
                XCTFail("Expected YAMLError, got \(error)")
                return
            }
            XCTAssertTrue(yamlError.message.contains("deep"))
        }

        let valid = "base: &b {a: 1}\nref: *b\n"
        let validValue = try YAMLValue.parse(valid, aliasNodeBudget: 20, aliasDepthLimit: 16)
        XCTAssertEqual(validValue["ref"]?.objectValue?["a"]?.intValue, 1)
    }

    func testAliasExpansionByteBudgetRejectsLargeScalarAliases() throws {
        let large = String(repeating: "x", count: 1024 * 1024)
        let aliases = (0..<10_000).map { "k\($0): *a" }.joined(separator: "\n")
        let yaml = "a: &a \"\(large)\"\n" + aliases + "\n"
        XCTAssertThrowsError(try YAMLValue.parse(yaml)) { error in
            XCTAssertTrue(error is YAMLError)
        }

        let smallAlias = "a: &a \"0123456789\"\nref: *a\n"
        XCTAssertThrowsError(try YAMLValue.parse(
            smallAlias,
            aliasNodeBudget: 100,
            aliasDepthLimit: 16,
            aliasByteBudget: 8
        )) { error in
            XCTAssertTrue(error is YAMLError)
        }

        var normal = "proxies:\n"
        for index in 0..<2_000 {
            normal += "  - name: node-\(index)\n    type: ss\n    port: 443\n"
        }
        let parsedNormal = try YAMLValue.parse(normal)
        XCTAssertEqual(parsedNormal["proxies"]?.arrayValue?.count, 2_000)

        let valid = try YAMLValue.parse("base: &b \"hello\"\nref: *b\n")
        XCTAssertEqual(valid["ref"]?.stringValue, "hello")
    }

    func testMultilineDoubleQuotedFoldingHandlesEscapedBreaksAndBlankLines() throws {
        let escaped = try YAMLValue.parse("k: \"a\\\n  b\"\n")
        XCTAssertEqual(escaped["k"]?.stringValue, "ab")

        let blank = try YAMLValue.parse("k: \"a\n\n  b\"\n")
        XCTAssertEqual(blank["k"]?.stringValue, "a\nb")

        let twoBlank = try YAMLValue.parse("k: \"a\n\n\n  b\"\n")
        XCTAssertEqual(twoBlank["k"]?.stringValue, "a\n\nb")

        let folded = try YAMLValue.parse("k: \"one\n  two\"\n")
        XCTAssertEqual(folded["k"]?.stringValue, "one two")

        let flow = try YAMLValue.parse("k: [\"a\n\n  b\", \"c\\\n  d\"]\n")
        XCTAssertEqual(flow["k"]?.arrayValue?.compactMap(\.stringValue), ["a\nb", "cd"])
    }

    func testDoubleQuotedOutputEscapesC1ControlsAndUnicodeLineSeparators() throws {
        var controls = ""
        for code in UInt32(0x7F)...UInt32(0x9F) {
            controls.unicodeScalars.append(Unicode.Scalar(code)!)
        }
        let value = YAMLValue.object([
            "controls": .string(controls),
            "key\u{7F}\u{85}\u{2028}": .string("\u{2028}:\u{2029}"),
            "separators": .string("a\u{2028}b\u{2029}c"),
        ])
        let serialized = value.serialize()
        XCTAssertFalse(serialized.unicodeScalars.contains { scalar in
            let code = scalar.value
            return (code >= 0x7F && code <= 0x9F) || code == 0x2028 || code == 0x2029
        })
        XCTAssertTrue(serialized.contains("\\u007F"))
        XCTAssertTrue(serialized.contains("\\u0080"))
        XCTAssertTrue(serialized.contains("\\u009F"))
        XCTAssertTrue(serialized.contains("\\u2028"))
        XCTAssertTrue(serialized.contains("\\u2029"))
        XCTAssertEqual(try YAMLValue.parse(serialized), value)
    }

    func testRejectsTrailingContentMultipleDocumentsDuplicateKeysInvalidMergeAndTabIndentation() throws {
        let invalidDocuments = [
            "a: 1\nplain trailing\n",
            "a: 1\n- item\n",
            "foo\nbar\n",
            "[1, 2] trailing\n",
            "a: [1, 2] trailing\n",
            "a: \"value\" trailing\n",
            "a: 1\n---\nb: 2\n",
            "---\n---\na: 1\n",
            "a: 1\n--- # second\nb: 2\n",
            "a: 1\na: 2\n",
            "\"a\": 1\na: 2\n",
            "nested:\n  a: 1\n  a: 2\n",
            "flow: {a: 1, a: 2}\n",
            "<<: 42\n",
            "<<: [a, b]\n",
            "base: &b {a: 1}\nm:\n  <<: [*b, 3]\n",
            "m: {<<: 42}\n",
            "a:\n\tb: 1\n",
            "\ta: 1\n",
            "a:\n  \tb: 1\n",
            "- a\n\t- b\n",
        ]
        for document in invalidDocuments {
            XCTAssertThrowsError(try YAMLValue.parse(document), "Expected error for: \(document.debugDescription)") { error in
                XCTAssertTrue(error is YAMLError, "Expected YAMLError for \(document.debugDescription), got \(error)")
            }
        }

        // Tabs after the mapping colon and inside block scalar content remain legal.
        XCTAssertEqual(try YAMLValue.parse("a:\t1\n")["a"]?.intValue, 1)
        XCTAssertEqual(try YAMLValue.parse("text: |\n  \tfoo\n")["text"]?.stringValue, "\tfoo\n")
    }
}
