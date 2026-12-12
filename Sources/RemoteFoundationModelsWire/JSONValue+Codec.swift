import Foundation

// MARK: - RFC 8259 Order-Preserving Parser

struct RFC8259Parser {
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
    index += 1  // consume '{'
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
    index += 1  // consume '['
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
    index += 1  // consume '"'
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
    for i in 0..<count where bytes[index + i] != utf8[i] {
      throw JSONParsingError("Unexpected literal expecting \(literal)", byteOffset: index + i)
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

struct DeterministicJSONWriter {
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
