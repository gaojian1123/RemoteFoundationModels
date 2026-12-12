public import Foundation

public struct JSONParsingError: Error, LocalizedError, Sendable, Equatable {
    public var message: String
    public var byteOffset: Int?

    public init(_ message: String, byteOffset: Int? = nil) {
        self.message = message
        self.byteOffset = byteOffset
    }

    public var errorDescription: String? {
        if let byteOffset {
            return "Invalid JSON at byte \(byteOffset): \(message)"
        }
        return "Invalid JSON: \(message)"
    }
}

/// An insertion-order-preserving JSON object for deterministic serialization and prefix caching.
public struct JSONObject: Sendable, Hashable, Sequence, ExpressibleByDictionaryLiteral, Codable, CustomDebugStringConvertible {
    private var orderedKeys: [String]
    private var storage: [String: JSONValue]

    public init() {
        self.orderedKeys = []
        self.storage = [:]
    }

    public init(_ entries: [(String, JSONValue)]) {
        self.orderedKeys = []
        self.storage = [:]
        self.orderedKeys.reserveCapacity(entries.count)
        self.storage.reserveCapacity(entries.count)
        for (key, value) in entries {
            self[key] = value
        }
    }

    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self.init(elements)
    }

    public var keys: [String] { orderedKeys }
    public var count: Int { orderedKeys.count }
    public var isEmpty: Bool { orderedKeys.isEmpty }

    public var entries: [(key: String, value: JSONValue)] {
        orderedKeys.compactMap { key in
            guard let value = storage[key] else { return nil }
            return (key: key, value: value)
        }
    }

    public subscript(key: String) -> JSONValue? {
        get { storage[key] }
        set {
            if let newValue {
                if storage[key] == nil {
                    orderedKeys.append(key)
                }
                storage[key] = newValue
            } else {
                _ = removeValue(forKey: key)
            }
        }
    }

    @discardableResult
    public mutating func removeValue(forKey key: String) -> JSONValue? {
        guard let removed = storage.removeValue(forKey: key) else { return nil }
        if let idx = orderedKeys.firstIndex(of: key) {
            orderedKeys.remove(at: idx)
        }
        return removed
    }

    public mutating func setIfPresent(_ key: String, _ value: JSONValue?) {
        if let value {
            self[key] = value
        }
    }

    public func makeIterator() -> IndexingIterator<[(key: String, value: JSONValue)]> {
        entries.makeIterator()
    }

    public static func == (lhs: JSONObject, rhs: JSONObject) -> Bool {
        lhs.orderedKeys == rhs.orderedKeys && lhs.storage == rhs.storage
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(orderedKeys)
        for key in orderedKeys {
            hasher.combine(storage[key])
        }
    }

    public var debugDescription: String {
        encodedString()
    }

    public static func parse(_ data: Data) throws -> JSONObject {
        let value = try JSONValue.parse(data)
        guard case .object(let object) = value else {
            throw JSONParsingError("Expected top-level JSON object")
        }
        return object
    }

    public static func parse(_ string: String) throws -> JSONObject {
        try parse(Data(string.utf8))
    }

    public func encodedData(prettyPrinted: Bool = false) -> Data {
        JSONValue.object(self).encodedData(prettyPrinted: prettyPrinted)
    }

    public func encodedString(prettyPrinted: Bool = false) -> String {
        JSONValue.object(self).encodedString(prettyPrinted: prettyPrinted)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)
        var keys: [String] = []
        var map: [String: JSONValue] = [:]
        keys.reserveCapacity(container.allKeys.count)
        map.reserveCapacity(container.allKeys.count)
        for codingKey in container.allKeys {
            let value = try container.decode(JSONValue.self, forKey: codingKey)
            keys.append(codingKey.stringValue)
            map[codingKey.stringValue] = value
        }
        self.orderedKeys = keys
        self.storage = map
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: DynamicCodingKey.self)
        for key in orderedKeys {
            guard let value = storage[key] else { continue }
            try container.encode(value, forKey: DynamicCodingKey(stringValue: key))
        }
    }
}

/// Deterministic JSON AST preserving object key insertion order and exact numeric/boolean fidelity.
/// Intentionally does NOT conform to `ExpressibleByNilLiteral` to prevent `compactMap` nil-to-null bugs.
public enum JSONValue: Sendable, Hashable, Codable, CustomDebugStringConvertible,
    ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    case null
    case bool(Bool)
    case integer(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object(JSONObject)

    public init(stringLiteral value: String) {
        self = .string(value)
    }

    public init(integerLiteral value: Int64) {
        self = .integer(value)
    }

    public init(floatLiteral value: Double) {
        self = .double(value)
    }

    public init(booleanLiteral value: Bool) {
        self = .bool(value)
    }

    public init(arrayLiteral elements: JSONValue...) {
        self = .array(elements)
    }

    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(JSONObject(elements))
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var int64Value: Int64? {
        switch self {
        case .integer(let v):
            return v
        case .double(let v):
            return Int64(exactly: v)
        default:
            return nil
        }
    }

    public var intValue: Int? {
        int64Value.flatMap { Int(exactly: $0) }
    }

    public var doubleValue: Double? {
        switch self {
        case .integer(let v):
            return Double(v)
        case .double(let v):
            return v
        default:
            return nil
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var objectValue: JSONObject? {
        if case .object(let v) = self { return v }
        return nil
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let obj) = self {
            return obj[key]
        }
        return nil
    }

    public subscript(index: Int) -> JSONValue? {
        if case .array(let arr) = self, arr.indices.contains(index) {
            return arr[index]
        }
        return nil
    }

    public var debugDescription: String {
        encodedString()
    }

    public static func parse(_ data: Data) throws -> JSONValue {
        try data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            var parser = RFC8259Parser(bytes: bytes)
            return try parser.parseRoot()
        }
    }

    public static func parse(_ string: String) throws -> JSONValue {
        try parse(Data(string.utf8))
    }

    public static func fromEncodable<T: Encodable>(_ value: T, encoder: JSONEncoder = JSONEncoder()) throws -> JSONValue {
        let data = try encoder.encode(value)
        return try parse(data)
    }

    public func encodedData(prettyPrinted: Bool = false) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(128)
        let writer = DeterministicJSONWriter(prettyPrinted: prettyPrinted)
        writer.write(self, into: &bytes, depth: 0)
        return Data(bytes)
    }

    public func encodedString(prettyPrinted: Bool = false) -> String {
        String(decoding: encodedData(prettyPrinted: prettyPrinted), as: UTF8.self)
    }

    package func isJSONSchemaEqual(to other: JSONValue) -> Bool {
        switch (self, other) {
        case (.null, .null):
            return true
        case (.bool(let a), .bool(let b)):
            return a == b
        case (.integer(let a), .integer(let b)):
            return a == b
        case (.integer(let a), .double(let b)):
            return Double(a) == b
        case (.double(let a), .integer(let b)):
            return a == Double(b)
        case (.double(let a), .double(let b)):
            return a == b
        case (.string(let a), .string(let b)):
            return a == b
        case (.array(let a), .array(let b)):
            guard a.count == b.count else { return false }
            return zip(a, b).allSatisfy { $0.isJSONSchemaEqual(to: $1) }
        case (.object(let a), .object(let b)):
            guard a.count == b.count else { return false }
            for (key, valueA) in a {
                guard let valueB = b[key], valueA.isJSONSchemaEqual(to: valueB) else {
                    return false
                }
            }
            return true
        default:
            return false
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int64.self) {
            self = .integer(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([JSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode(JSONObject.self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let v):
            try container.encode(v)
        case .integer(let v):
            try container.encode(v)
        case .double(let v):
            try container.encode(v)
        case .string(let v):
            try container.encode(v)
        case .array(let v):
            try container.encode(v)
        case .object(let v):
            try container.encode(v)
        }
    }
}

// MARK: - Dynamic Coding Key

private struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?

    init(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

// MARK: - RFC 8259 Order-Preserving Parser

private struct RFC8259Parser {
    private static let maxNestingDepth = 512

    let bytes: UnsafeBufferPointer<UInt8>
    var index: Int = 0

    mutating func parseRoot() throws -> JSONValue {
        // Skip optional UTF-8 BOM
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            index = 3
        }
        skipWhitespace()
        guard index < bytes.count else {
            throw JSONParsingError("Unexpected end of input", byteOffset: index)
        }
        let value = try parseValue(depth: 0)
        skipWhitespace()
        if index < bytes.count {
            throw JSONParsingError("Unexpected trailing data", byteOffset: index)
        }
        return value
    }

    private mutating func parseValue(depth: Int) throws -> JSONValue {
        guard depth <= Self.maxNestingDepth else {
            throw JSONParsingError("Maximum JSON nesting depth exceeded", byteOffset: index)
        }
        skipWhitespace()
        guard index < bytes.count else {
            throw JSONParsingError("Unexpected end of input", byteOffset: index)
        }
        switch bytes[index] {
        case UInt8(ascii: "{"):
            return .object(try parseObject(depth: depth + 1))
        case UInt8(ascii: "["):
            return .array(try parseArray(depth: depth + 1))
        case UInt8(ascii: "\""):
            return .string(try parseString())
        case UInt8(ascii: "t"):
            try expectLiteral("true")
            return .bool(true)
        case UInt8(ascii: "f"):
            try expectLiteral("false")
            return .bool(false)
        case UInt8(ascii: "n"):
            try expectLiteral("null")
            return .null
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            return try parseNumber()
        default:
            throw JSONParsingError("Unexpected byte 0x\(String(bytes[index], radix: 16))", byteOffset: index)
        }
    }

    private mutating func parseObject(depth: Int) throws -> JSONObject {
        index += 1 // consume '{'
        skipWhitespace()
        var object = JSONObject()
        if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
            index += 1
            return object
        }

        while true {
            skipWhitespace()
            guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else {
                throw JSONParsingError("Expected string key in object", byteOffset: index)
            }
            let key = try parseString()
            skipWhitespace()
            guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else {
                throw JSONParsingError("Expected ':' after object key", byteOffset: index)
            }
            index += 1
            let value = try parseValue(depth: depth)
            object[key] = value
            skipWhitespace()
            guard index < bytes.count else {
                throw JSONParsingError("Unterminated JSON object", byteOffset: index)
            }
            if bytes[index] == UInt8(ascii: ",") {
                index += 1
                continue
            } else if bytes[index] == UInt8(ascii: "}") {
                index += 1
                return object
            } else {
                throw JSONParsingError("Expected ',' or '}' in object", byteOffset: index)
            }
        }
    }

    private mutating func parseArray(depth: Int) throws -> [JSONValue] {
        index += 1 // consume '['
        skipWhitespace()
        var result: [JSONValue] = []
        if index < bytes.count, bytes[index] == UInt8(ascii: "]") {
            index += 1
            return result
        }

        while true {
            let value = try parseValue(depth: depth)
            result.append(value)
            skipWhitespace()
            guard index < bytes.count else {
                throw JSONParsingError("Unterminated JSON array", byteOffset: index)
            }
            if bytes[index] == UInt8(ascii: ",") {
                index += 1
                continue
            } else if bytes[index] == UInt8(ascii: "]") {
                index += 1
                return result
            } else {
                throw JSONParsingError("Expected ',' or ']' in array", byteOffset: index)
            }
        }
    }

    private mutating func parseString() throws -> String {
        index += 1 // consume '"'
        var out: [UInt8] = []
        var chunkStart = index

        while index < bytes.count {
            let b = bytes[index]
            if b == UInt8(ascii: "\"") {
                if chunkStart < index {
                    out.append(contentsOf: bytes[chunkStart..<index])
                }
                index += 1
                guard let decoded = String(bytes: out, encoding: .utf8) else {
                    throw JSONParsingError("Invalid UTF-8 byte sequence in string", byteOffset: index)
                }
                return decoded
            }
            if b == UInt8(ascii: "\\") {
                if chunkStart < index {
                    out.append(contentsOf: bytes[chunkStart..<index])
                }
                index += 1
                guard index < bytes.count else {
                    throw JSONParsingError("Unterminated escape sequence", byteOffset: index)
                }
                let esc = bytes[index]
                index += 1
                switch esc {
                case UInt8(ascii: "\""): out.append(UInt8(ascii: "\""))
                case UInt8(ascii: "\\"): out.append(UInt8(ascii: "\\"))
                case UInt8(ascii: "/"): out.append(UInt8(ascii: "/"))
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "u"):
                    let codeUnit = try parseHex4()
                    if (0xD800...0xDBFF).contains(codeUnit) {
                        // High surrogate must be followed by \uXXXX low surrogate
                        guard index + 1 < bytes.count,
                              bytes[index] == UInt8(ascii: "\\"),
                              bytes[index + 1] == UInt8(ascii: "u")
                        else {
                            throw JSONParsingError("Unpaired high UTF-16 surrogate", byteOffset: index)
                        }
                        index += 2
                        let lowUnit = try parseHex4()
                        guard (0xDC00...0xDFFF).contains(lowUnit) else {
                            throw JSONParsingError("Invalid low UTF-16 surrogate", byteOffset: index)
                        }
                        let scalarValue = 0x10000 + ((UInt32(codeUnit - 0xD800) << 10) | UInt32(lowUnit - 0xDC00))
                        guard let scalar = UnicodeScalar(scalarValue) else {
                            throw JSONParsingError("Invalid Unicode scalar from surrogate pair", byteOffset: index)
                        }
                        out.append(contentsOf: String(scalar).utf8)
                    } else if (0xDC00...0xDFFF).contains(codeUnit) {
                        throw JSONParsingError("Unexpected lone low UTF-16 surrogate", byteOffset: index)
                    } else {
                        guard let scalar = UnicodeScalar(UInt32(codeUnit)) else {
                            throw JSONParsingError("Invalid Unicode scalar", byteOffset: index)
                        }
                        out.append(contentsOf: String(scalar).utf8)
                    }
                default:
                    throw JSONParsingError("Invalid escape character", byteOffset: index - 1)
                }
                chunkStart = index
                continue
            }
            if b < 0x20 {
                throw JSONParsingError("Unescaped control character in string", byteOffset: index)
            }
            index += 1
        }

        throw JSONParsingError("Unterminated string literal", byteOffset: index)
    }

    private mutating func parseHex4() throws -> UInt16 {
        guard index + 4 <= bytes.count else {
            throw JSONParsingError("Incomplete \\uXXXX escape", byteOffset: index)
        }
        var value: UInt16 = 0
        for _ in 0..<4 {
            let b = bytes[index]
            index += 1
            let nibble: UInt16
            switch b {
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                nibble = UInt16(b - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"):
                nibble = UInt16(b - UInt8(ascii: "a") + 10)
            case UInt8(ascii: "A")...UInt8(ascii: "F"):
                nibble = UInt16(b - UInt8(ascii: "A") + 10)
            default:
                throw JSONParsingError("Invalid hex digit in \\uXXXX escape", byteOffset: index - 1)
            }
            value = (value << 4) | nibble
        }
        return value
    }

    private mutating func parseNumber() throws -> JSONValue {
        let start = index
        var isFloat = false

        if index < bytes.count, bytes[index] == UInt8(ascii: "-") {
            index += 1
        }
        guard index < bytes.count else {
            throw JSONParsingError("Incomplete number", byteOffset: index)
        }
        if bytes[index] == UInt8(ascii: "0") {
            index += 1
            if index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
                throw JSONParsingError("Leading zero not allowed in JSON number", byteOffset: index)
            }
        } else if (UInt8(ascii: "1")...UInt8(ascii: "9")).contains(bytes[index]) {
            index += 1
            while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
                index += 1
            }
        } else {
            throw JSONParsingError("Invalid number", byteOffset: index)
        }

        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            isFloat = true
            index += 1
            guard index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) else {
                throw JSONParsingError("Expected digit after decimal point", byteOffset: index)
            }
            while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
                index += 1
            }
        }

        if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
            isFloat = true
            index += 1
            if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") {
                index += 1
            }
            guard index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) else {
                throw JSONParsingError("Expected digit in exponent", byteOffset: index)
            }
            while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
                index += 1
            }
        }

        let numberString = String(decoding: bytes[start..<index], as: UTF8.self)
        if !isFloat, let intValue = Int64(numberString) {
            return .integer(intValue)
        }
        guard let doubleValue = Double(numberString), doubleValue.isFinite else {
            throw JSONParsingError("Number out of representable range: \(numberString)", byteOffset: start)
        }
        return .double(doubleValue)
    }

    private mutating func expectLiteral(_ literal: StaticString) throws {
        let utf8 = literal.utf8Start
        let count = literal.utf8CodeUnitCount
        guard index + count <= bytes.count else {
            throw JSONParsingError("Unexpected end of input expecting \(literal)", byteOffset: index)
        }
        for i in 0..<count {
            if bytes[index + i] != utf8[i] {
                throw JSONParsingError("Unexpected literal expecting \(literal)", byteOffset: index + i)
            }
        }
        index += count
    }

    private mutating func skipWhitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D:
                index += 1
            default:
                return
            }
        }
    }
}

// MARK: - Deterministic JSON Writer

private struct DeterministicJSONWriter {
    let prettyPrinted: Bool

    func write(_ value: JSONValue, into out: inout [UInt8], depth: Int) {
        switch value {
        case .null:
            out.append(contentsOf: "null".utf8)
        case .bool(let v):
            out.append(contentsOf: (v ? "true" : "false").utf8)
        case .integer(let v):
            out.append(contentsOf: String(v).utf8)
        case .double(let v):
            if v.isFinite {
                let normalized = v == 0 ? 0.0 : v
                out.append(contentsOf: String(normalized).utf8)
            } else {
                out.append(contentsOf: "null".utf8)
            }
        case .string(let s):
            writeString(s, into: &out)
        case .array(let elements):
            out.append(UInt8(ascii: "["))
            if !elements.isEmpty {
                for (idx, element) in elements.enumerated() {
                    if idx > 0 {
                        out.append(UInt8(ascii: ","))
                    }
                    if prettyPrinted {
                        out.append(UInt8(ascii: "\n"))
                        appendIndent(depth + 1, into: &out)
                    }
                    write(element, into: &out, depth: depth + 1)
                }
                if prettyPrinted {
                    out.append(UInt8(ascii: "\n"))
                    appendIndent(depth, into: &out)
                }
            }
            out.append(UInt8(ascii: "]"))
        case .object(let object):
            out.append(UInt8(ascii: "{"))
            let entries = object.entries
            if !entries.isEmpty {
                for (idx, entry) in entries.enumerated() {
                    if idx > 0 {
                        out.append(UInt8(ascii: ","))
                    }
                    if prettyPrinted {
                        out.append(UInt8(ascii: "\n"))
                        appendIndent(depth + 1, into: &out)
                    }
                    writeString(entry.key, into: &out)
                    out.append(UInt8(ascii: ":"))
                    if prettyPrinted {
                        out.append(UInt8(ascii: " "))
                    }
                    write(entry.value, into: &out, depth: depth + 1)
                }
                if prettyPrinted {
                    out.append(UInt8(ascii: "\n"))
                    appendIndent(depth, into: &out)
                }
            }
            out.append(UInt8(ascii: "}"))
        }
    }

    private func writeString(_ string: String, into out: inout [UInt8]) {
        out.append(UInt8(ascii: "\""))
        for byte in string.utf8 {
            switch byte {
            case UInt8(ascii: "\""):
                out.append(contentsOf: "\\\"".utf8)
            case UInt8(ascii: "\\"):
                out.append(contentsOf: "\\\\".utf8)
            case 0x08:
                out.append(contentsOf: "\\b".utf8)
            case 0x0C:
                out.append(contentsOf: "\\f".utf8)
            case 0x0A:
                out.append(contentsOf: "\\n".utf8)
            case 0x0D:
                out.append(contentsOf: "\\r".utf8)
            case 0x09:
                out.append(contentsOf: "\\t".utf8)
            case 0x00..<0x20:
                let hex = String(byte, radix: 16, uppercase: false)
                out.append(contentsOf: "\\u00".utf8)
                if hex.count == 1 {
                    out.append(UInt8(ascii: "0"))
                }
                out.append(contentsOf: hex.utf8)
            default:
                out.append(byte)
            }
        }
        out.append(UInt8(ascii: "\""))
    }

    private func appendIndent(_ level: Int, into out: inout [UInt8]) {
        for _ in 0..<(level * 2) {
            out.append(UInt8(ascii: " "))
        }
    }
}
