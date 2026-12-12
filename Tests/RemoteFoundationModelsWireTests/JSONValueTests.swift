import Foundation
import Testing
import RemoteFoundationModelsWire

@Suite("Ordered JSONValue and JSONObject")
struct JSONValueTests {
    @Test("Preserves exact key insertion order when constructing and encoding")
    func preservesKeyOrderOnConstructionAndEncoding() {
        var object: JSONObject = [
            "zebra": .integer(1),
            "alpha": .string("hello"),
            "middle": .bool(true),
        ]
        object["alpha"] = .string("updated")
        object["tail"] = .null
        object["zebra"] = nil
        object["zebra"] = .integer(2)

        #expect(object.keys == ["alpha", "middle", "tail", "zebra"])
        #expect(
            object.encodedString()
                == #"{"alpha":"updated","middle":true,"tail":null,"zebra":2}"#
        )
    }

    @Test("Preserves exact key order when parsing raw JSON bytes")
    func preservesKeyOrderOnParse() throws {
        let raw = #"{"z":1,"a":{"y":2,"b":3},"m":[true,false,null,0,1.5]}"#
        let parsed = try JSONObject.parse(raw)

        #expect(parsed.keys == ["z", "a", "m"])
        #expect(parsed["a"]?.objectValue?.keys == ["y", "b"])
        #expect(parsed.encodedString() == raw)
    }

    @Test("Distinguishes booleans, integers, doubles, and null without ambiguity")
    func distinguishesPrimitiveTypes() throws {
        let raw = #"{"bTrue":true,"bFalse":false,"iOne":1,"iZero":0,"dOne":1.0,"exp":1.5e2,"neg":-42,"nilVal":null}"#
        let obj = try JSONObject.parse(raw)

        #expect(obj["bTrue"] == .bool(true))
        #expect(obj["bTrue"]?.intValue == nil)
        #expect(obj["bFalse"] == .bool(false))
        #expect(obj["iOne"] == .integer(1))
        #expect(obj["iOne"]?.boolValue == nil)
        #expect(obj["iOne"]?.doubleValue == 1.0)
        #expect(obj["iZero"] == .integer(0))
        #expect(obj["dOne"] == .double(1.0))
        #expect(obj["dOne"]?.intValue == 1)
        #expect(obj["exp"] == .double(150.0))
        #expect(obj["neg"] == .integer(-42))
        #expect(obj["nilVal"] == .null)
        #expect(obj["nilVal"]?.isNull == true)
    }

    @Test("Handles UTF-8, escape sequences, and UTF-16 surrogate pairs accurately")
    func handlesUnicodeAndEscapes() throws {
        let raw = #"{"cn":"\u4F60\u597D","emoji":"\uD83D\uDE00","ctrl":"line1\nline2\t\"quoted\"\\slash\u0007"}"#
        let obj = try JSONObject.parse(raw)

        #expect(obj["cn"]?.stringValue == "你好")
        #expect(obj["emoji"]?.stringValue == "😀")
        #expect(obj["ctrl"]?.stringValue == "line1\nline2\t\"quoted\"\\slash\u{07}")

        let reparsed = try JSONObject.parse(obj.encodedData())
        #expect(reparsed == obj)
    }

    @Test("Rejects malformed JSON inputs with JSONParsingError")
    func rejectsMalformedJSON() {
        let invalidSamples = [
            "",
            "{",
            #"{"a": 1,}"#,
            #"[1, 2,]"#,
            #"{"a": 1} trailing"#,
            #"{"a": "\uD83D"}"#,
            #"{"a": "\uDC00"}"#,
            #"{"a": 01}"#,
            #"{"a": "unterminated"#,
            #"{a: 1}"#,
        ]
        for sample in invalidSamples {
            #expect(throws: JSONParsingError.self) {
                _ = try JSONValue.parse(sample)
            }
        }
    }

    @Test("Supports Codable round-trip and Encodable conversion")
    func supportsCodableRoundTrip() throws {
        struct Payload: Codable, Equatable {
            let name: String
            let value: JSONValue
        }

        let original = Payload(
            name: "sample",
            value: .object([
                "count": .integer(3),
                "ratio": .double(0.25),
                "tags": .array([.string("a"), .string("b")]),
                "empty": .null,
            ])
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(Payload.self, from: data)
        #expect(decoded.name == original.name)
        #expect(decoded.value["count"] == .integer(3))
        #expect(decoded.value["ratio"] == .double(0.25))
        #expect(decoded.value["tags"] == .array([.string("a"), .string("b")]))
        #expect(decoded.value["empty"] == .null)

        let fromEncodable = try JSONValue.fromEncodable(original)
        #expect(fromEncodable["name"]?.stringValue == "sample")
    }

    @Test("compactMap returning nil omits values rather than producing JSON null")
    func compactMapOmitsNil() {
        let items: [Int] = [1, 2, 3, 4]
        let mapped: [JSONValue] = items.compactMap { n in
            n.isMultiple(of: 2) ? .integer(Int64(n)) : nil
        }
        #expect(mapped == [.integer(2), .integer(4)])
    }

    @Test("int64Value returns nil instead of trapping on 2^63 and out-of-range doubles")
    func int64ValueExactDoubleConversion() {
        // Double(Int64.max) rounds up to 2^63 (9.223372036854776e18), which must NOT trap.
        let twoTo63 = Double(Int64.max)
        #expect(JSONValue.double(twoTo63).int64Value == nil)
        #expect(JSONValue.double(9.223372036854776e18).int64Value == nil)
        #expect(JSONValue.double(1e30).int64Value == nil)
        #expect(JSONValue.double(-1e30).int64Value == nil)
        #expect(JSONValue.double(.infinity).int64Value == nil)
        #expect(JSONValue.double(.nan).int64Value == nil)
        #expect(JSONValue.double(42.5).int64Value == nil)
        #expect(JSONValue.double(Double(Int64.min)).int64Value == Int64.min)
        #expect(JSONValue.double(42.0).int64Value == 42)
    }
}
