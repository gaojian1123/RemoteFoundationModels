import Foundation

/// Error raised when parsing malformed RFC 8259 JSON data.
struct JSONParsingError: Error, LocalizedError, Sendable, Hashable {
  /// Human-readable description of the parse failure.
  var message: String
  /// Zero-based UTF-8 byte offset where parsing failed, if known.
  var byteOffset: Int?

  /// Creates a JSON parsing error with an optional byte offset.
  init(_ message: String, byteOffset: Int? = nil) {
    self.message = EndpointURLResolver.redactingURLs(in: message)
    self.byteOffset = byteOffset
  }

  /// Preserves the decoder's location and parser diagnostic without dumping its user info.
  init(_ error: DecodingError) {
    let context: DecodingError.Context
    switch error {
    case .dataCorrupted(let info), .typeMismatch(_, let info), .valueNotFound(_, let info), .keyNotFound(_, let info):
      context = info
    @unknown default:
      self.init(error.localizedDescription)
      return
    }

    var message = context.debugDescription
    if !context.codingPath.isEmpty {
      var path = "$"
      for key in context.codingPath {
        path += key.intValue.map { "[\($0)]" } ?? ".\(key.stringValue)"
      }
      message = "\(path): \(message)"
    }
    let cause = context.underlyingError as NSError?
    if let cause {
      let reason = cause.userInfo[NSDebugDescriptionErrorKey] as? String ?? cause.localizedDescription
      message += " \(reason)"
    }
    self.init(message, byteOffset: cause?.userInfo["NSJSONSerializationErrorIndex"] as? Int)
  }

  /// Localized human-readable description including `byteOffset` when present.
  var errorDescription: String? {
    if let byteOffset {
      return "Invalid JSON at byte \(byteOffset): \(message)"
    }
    return "Invalid JSON: \(message)"
  }
}

/// An insertion-order-preserving JSON object for deterministic serialization and prefix caching.
struct JSONObject: Sendable, Hashable, Sequence, ExpressibleByDictionaryLiteral, Codable,
  CustomDebugStringConvertible
{
  private var orderedKeys: [String]
  private var storage: [String: JSONValue]

  /// Creates an empty JSON object.
  init() {
    self.orderedKeys = []
    self.storage = [:]
  }

  /// Creates a JSON object from ordered key/value pairs, updating existing keys in place.
  init(_ entries: [(String, JSONValue)]) {
    self.orderedKeys = []
    self.storage = [:]
    self.orderedKeys.reserveCapacity(entries.count)
    self.storage.reserveCapacity(entries.count)
    for (key, value) in entries {
      self[key] = value
    }
  }

  /// Creates a JSON object from a dictionary literal while preserving literal key order.
  init(dictionaryLiteral elements: (String, JSONValue)...) {
    self.init(elements)
  }

  /// Ordered list of keys currently stored in this object.
  var keys: [String] { orderedKeys }
  /// Number of key/value pairs in this object.
  var count: Int { orderedKeys.count }
  /// Whether this object contains no entries.
  var isEmpty: Bool { orderedKeys.isEmpty }

  /// Key/value pairs in insertion order.
  var entries: [(key: String, value: JSONValue)] {
    orderedKeys.compactMap { key in
      guard let value = storage[key] else { return nil }
      return (key: key, value: value)
    }
  }

  /// Accesses or updates the value for `key`, appending new keys in insertion order.
  subscript(key: String) -> JSONValue? {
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

  /// Removes and returns the value stored for `key`, if present.
  @discardableResult
  mutating func removeValue(forKey key: String) -> JSONValue? {
    guard let removed = storage.removeValue(forKey: key) else { return nil }
    if let idx = orderedKeys.firstIndex(of: key) {
      orderedKeys.remove(at: idx)
    }
    return removed
  }

  /// Inserts or replaces `key` only when `value` is non-`nil`.
  mutating func setIfPresent(_ key: String, _ value: JSONValue?) {
    if let value {
      self[key] = value
    }
  }

  /// Returns an iterator over `(key, value)` pairs in insertion order.
  func makeIterator() -> IndexingIterator<[(key: String, value: JSONValue)]> {
    entries.makeIterator()
  }

  /// Returns whether two JSON objects have identical keys in the same order and equal values.
  static func == (lhs: JSONObject, rhs: JSONObject) -> Bool {
    lhs.orderedKeys == rhs.orderedKeys && lhs.storage == rhs.storage
  }

  /// Hashes this object's ordered keys and corresponding values.
  func hash(into hasher: inout Hasher) {
    hasher.combine(orderedKeys)
    for key in orderedKeys {
      hasher.combine(storage[key])
    }
  }

  /// Compact serialized JSON representation for debugging.
  var debugDescription: String {
    encodedString()
  }

  /// Parses UTF-8 JSON bytes into a top-level `JSONObject`.
  static func parse(_ data: Data) throws -> JSONObject {
    let value = try JSONValue.parse(data)
    guard case .object(let object) = value else {
      throw JSONParsingError("Expected top-level JSON object")
    }
    return object
  }

  /// Parses a JSON string into a top-level `JSONObject`.
  static func parse(_ string: String) throws -> JSONObject {
    try parse(Data(string.utf8))
  }

  /// Reports whether `raw` (after trimming surrounding whitespace) parses as a top-level JSON object.
  static func isValidJSONObjectString(_ raw: String) -> Bool {
    (try? parse(raw.trimmingCharacters(in: .whitespacesAndNewlines))) != nil
  }

  /// Serializes this object to deterministic UTF-8 JSON bytes.
  func encodedData(prettyPrinted: Bool = false) -> Data {
    JSONValue.object(self).encodedData(prettyPrinted: prettyPrinted)
  }

  /// Serializes this object to a deterministic JSON string.
  func encodedString(prettyPrinted: Bool = false) -> String {
    JSONValue.object(self).encodedString(prettyPrinted: prettyPrinted)
  }

  /// Gives decoded keys a stable order for replay before schema normalization applies any `x-order`.
  init(from decoder: any Decoder) throws {
    storage = try [String: JSONValue](from: decoder)
    orderedKeys = storage.keys.sorted()
  }

  /// Encodes a JSON object; use `encodedData()` for insertion-ordered wire output.
  func encode(to encoder: any Encoder) throws {
    try storage.encode(to: encoder)
  }
}

/// Deterministic JSON AST preserving object key insertion order and exact numeric/boolean fidelity.
///
/// Intentionally does NOT conform to `ExpressibleByNilLiteral` to prevent `compactMap` nil-to-null bugs.
enum JSONValue: Sendable, Hashable, Codable, CustomDebugStringConvertible,
  ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
  ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
  /// JSON `null` literal.
  case null
  /// JSON boolean literal.
  case bool(Bool)
  /// Exact 64-bit signed integer JSON number.
  case integer(Int64)
  /// Retains the original token when rounding would produce a spurious `Int64`.
  case double(Double, originalLiteral: String? = nil)
  /// JSON string value.
  case string(String)
  /// Ordered JSON array.
  case array([JSONValue])
  /// Insertion-order-preserving JSON object.
  case object(JSONObject)

  /// Creates a `.string` JSON value from a string literal.
  init(stringLiteral value: String) {
    self = .string(value)
  }

  /// Creates an `.integer` JSON value from an integer literal.
  init(integerLiteral value: Int64) {
    self = .integer(value)
  }

  /// Creates a `.double` JSON value from a floating-point literal.
  init(floatLiteral value: Double) {
    self = .double(value)
  }

  /// Creates a `.bool` JSON value from a boolean literal.
  init(booleanLiteral value: Bool) {
    self = .bool(value)
  }

  /// Creates an `.array` JSON value from an array literal.
  init(arrayLiteral elements: JSONValue...) {
    self = .array(elements)
  }

  /// Creates an `.object` JSON value from a dictionary literal, preserving key order.
  init(dictionaryLiteral elements: (String, JSONValue)...) {
    self = .object(JSONObject(elements))
  }

  /// Whether this value is `.null`.
  var isNull: Bool {
    if case .null = self { return true }
    return false
  }

  /// Underlying `Bool` if this value is `.bool`, otherwise `nil`.
  var boolValue: Bool? {
    if case .bool(let v) = self { return v }
    return nil
  }

  /// Underlying `String` if this value is `.string`, otherwise `nil`.
  var stringValue: String? {
    if case .string(let v) = self { return v }
    return nil
  }

  /// Exact `Int64` representation, excluding numbers rounded to an integer.
  var int64Value: Int64? {
    switch self {
    case .integer(let v):
      return v
    case .double(let v, nil):
      return Int64(exactly: v)
    default:
      return nil
    }
  }

  /// Exact `Int` representation if this value fits in `Int`.
  var intValue: Int? {
    int64Value.flatMap { Int(exactly: $0) }
  }

  /// `Double` representation if this value is numeric (`.integer` or `.double`).
  var doubleValue: Double? {
    switch self {
    case .integer(let v):
      return Double(v)
    case .double(let v, _):
      return v
    default:
      return nil
    }
  }

  /// Underlying array if this value is `.array`, otherwise `nil`.
  var arrayValue: [JSONValue]? {
    if case .array(let v) = self { return v }
    return nil
  }

  /// Underlying object if this value is `.object`, otherwise `nil`.
  var objectValue: JSONObject? {
    if case .object(let v) = self { return v }
    return nil
  }

  /// Looks up `key` if this value is `.object`, otherwise returns `nil`.
  subscript(key: String) -> JSONValue? {
    if case .object(let obj) = self {
      return obj[key]
    }
    return nil
  }

  /// Looks up `index` if this value is `.array` and `index` is in bounds, otherwise returns `nil`.
  subscript(index: Int) -> JSONValue? {
    if case .array(let arr) = self, arr.indices.contains(index) {
      return arr[index]
    }
    return nil
  }

  /// Compact serialized JSON representation for debugging.
  var debugDescription: String {
    encodedString()
  }

  /// Parses UTF-8 RFC 8259 JSON bytes into a `JSONValue`.
  static func parse(_ data: Data) throws -> JSONValue {
    let quoted = try validateWireSyntax(data)
    do {
      let decoder = JSONDecoder()
      let value = try decoder.decode(Self.self, from: data)
      guard let quoted else { return value }
      return value.restoringNumbers(from: try decoder.decode(Self.self, from: quoted))
    } catch let error as DecodingError {
      var failure = JSONParsingError(error)
      // Foundation counts bytes after stripping the optional UTF-8 BOM.
      if data.starts(with: [0xEF, 0xBB, 0xBF]) {
        failure.byteOffset? += 3
      }
      throw failure
    }
  }

  // JSONDecoder accepts trailing commas and UTF-16/32, and doesn't expose number tokens.
  // Only build a second input if a number's Int64 value would change through Double.
  private static func validateWireSyntax(_ data: Data) throws -> Data? {
    var inString = false
    var escaped = false
    var commaOffset: Int?
    var numberStart: Int?
    var quoted = Data()
    var copiedTo = data.startIndex

    func finishNumber(at end: Int) {
      guard let start = numberStart else { return }
      numberStart = nil
      let token = data[start..<end]
      // Up to 15 decimal digits without an exponent cannot round across an integer boundary.
      guard token.count >= 16 || token.contains(UInt8(ascii: "e")) || token.contains(UInt8(ascii: "E")) else { return }
      let literal = String(decoding: token, as: UTF8.self)
      guard Int64(literal) == nil, let value = Double(literal), value.magnitude <= 0x1p63, value.rounded() == value
      else { return }
      let integer = exactInteger(literal)
      if let integer, Double(exactly: integer) == value { return }
      quoted.append(data[copiedTo..<start])
      quoted.append(UInt8(ascii: "\""))
      quoted.append(contentsOf: (integer.map(String.init) ?? literal).utf8)
      quoted.append(UInt8(ascii: "\""))
      copiedTo = end
    }

    for (offset, byte) in data.enumerated() {
      guard byte != 0 else { throw JSONParsingError("Unexpected NUL in UTF-8 JSON", byteOffset: offset) }
      if inString {
        if escaped {
          escaped = false
        } else if byte == UInt8(ascii: "\\") {
          escaped = true
        } else if byte == UInt8(ascii: "\"") {
          inString = false
        }
        continue
      }
      let index = data.startIndex + offset
      if numberStart != nil {
        switch byte {
        case 0x30...0x39, UInt8(ascii: "."), UInt8(ascii: "e"), UInt8(ascii: "E"), UInt8(ascii: "+"), UInt8(ascii: "-"):
          continue
        default:
          finishNumber(at: index)
        }
      }
      switch byte {
      case 0x20, 0x09, 0x0A, 0x0D: continue
      case UInt8(ascii: "\""): inString = true
      case 0x30...0x39, UInt8(ascii: "-"): numberStart = index
      case UInt8(ascii: "}"), UInt8(ascii: "]"):
        if let commaOffset {
          throw JSONParsingError("Trailing comma", byteOffset: commaOffset)
        }
      default: break
      }
      commaOffset = byte == UInt8(ascii: ",") ? offset : nil
    }
    finishNumber(at: data.endIndex)
    guard !quoted.isEmpty else { return nil }
    quoted.append(data[copiedTo...])
    return quoted
  }

  // Represent the value as signed significant digits times a power of ten, without rounding.
  private static func normalizedDecimal(_ token: String) -> (sign: String, digits: Substring, exponent: Int)? {
    let parts = token.split(maxSplits: 1, omittingEmptySubsequences: false) { $0 == "e" || $0 == "E" }
    let mantissa = parts[0]
    let digits = mantissa.filter(\.isNumber).drop(while: { $0 == "0" })
    if digits.isEmpty { return ("", "0", 0) }
    guard let exponent = parts.count == 2 ? Int(parts[1]) : 0 else { return nil }
    let places = mantissa.firstIndex(of: ".").map { mantissa.distance(from: $0, to: mantissa.endIndex) - 1 } ?? 0
    let zeros = digits.reversed().prefix { $0 == "0" }.count
    let (power, overflow) = exponent.addingReportingOverflow(zeros - places)
    guard !overflow else { return nil }
    return (token.hasPrefix("-") ? "-" : "", digits.dropLast(zeros), power)
  }

  private static func exactInteger(_ token: String) -> Int64? {
    guard let number = normalizedDecimal(token),
      number.exponent >= 0, number.exponent <= 19 - number.digits.count
    else { return nil }
    let padding = String(repeating: "0", count: number.exponent)
    return Int64(number.sign + number.digits + padding)
  }

  // Decode the original first so Foundation still checks syntax, selects duplicate keys,
  // and distinguishes genuine strings from the numbers quoted in the second input.
  private func restoringNumbers(from quoted: Self) -> Self {
    if case .string(let token) = quoted, let value = doubleValue {
      if let integer = Int64(token) { return .integer(integer) }
      return .double(value, originalLiteral: token)
    }
    switch (self, quoted) {
    case (.object(var object), .object(let copy)):
      for (key, value) in object {
        if let original = copy[key] {
          object[key] = value.restoringNumbers(from: original)
        }
      }
      return .object(object)
    case (.array(let values), .array(let copy)):
      return .array(zip(values, copy).map { $0.restoringNumbers(from: $1) })
    default:
      return self
    }
  }

  /// Parses an RFC 8259 JSON string into a `JSONValue`.
  static func parse(_ string: String) throws -> JSONValue {
    try parse(Data(string.utf8))
  }

  /// Serializes this JSON value to deterministic UTF-8 bytes.
  func encodedData(prettyPrinted: Bool = false) -> Data {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(128)
    let writer = DeterministicJSONWriter(prettyPrinted: prettyPrinted)
    writer.write(self, into: &bytes, depth: 0)
    return Data(bytes)
  }

  /// Serializes this JSON value to a deterministic JSON string.
  func encodedString(prettyPrinted: Bool = false) -> String {
    String(decoding: encodedData(prettyPrinted: prettyPrinted), as: UTF8.self)
  }

  func isJSONSchemaEqual(to other: JSONValue) -> Bool {
    switch (self, other) {
    case (.null, .null):
      return true
    case (.bool(let a), .bool(let b)):
      return a == b
    case (.integer(let a), .integer(let b)):
      return a == b
    case (.integer(let a), .double(let b, nil)):
      return a == Int64(exactly: b)
    case (.double(let a, nil), .integer(let b)):
      return Int64(exactly: a) == b
    case (.double(let a, let left), .double(let b, let right)):
      guard a == b else { return false }
      if left == right { return true }
      guard let lhs = left.flatMap(Self.normalizedDecimal), let rhs = right.flatMap(Self.normalizedDecimal) else {
        return false
      }
      return lhs == rhs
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

  /// Decodes a `JSONValue` from a single-value `Decoder` container.
  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()

    // Only a mismatch at this level means we should try the next JSON type.
    func matching<T: Decodable>(_ type: T.Type) throws -> T? {
      do {
        return try container.decode(type)
      } catch DecodingError.typeMismatch(_, let context) where context.codingPath.count == container.codingPath.count {
        return nil
      }
    }

    if container.decodeNil() {
      self = .null
    } else if let boolValue = try matching(Bool.self) {
      self = .bool(boolValue)
    } else if let stringValue = try matching(String.self) {
      self = .string(stringValue)
    } else if let doubleValue = try matching(Double.self) {
      // Decimal can carry every plain Int64 literal, but only parse(_:) can check
      // the original digits of a fraction. Don't ask Foundation to coerce it to Int64.
      if (0x1p53...0x1p63).contains(doubleValue.magnitude), let decimal = try? container.decode(Decimal.self),
        let integer = Int64(decimal.description), Double(integer) == doubleValue
      {
        self = .integer(integer)
      } else {
        self = Int64(exactly: doubleValue).map(Self.integer) ?? .double(doubleValue)
      }
    } else if let arrayValue = try matching([JSONValue].self) {
      self = .array(arrayValue)
    } else {
      self = .object(try container.decode(JSONObject.self))
    }
  }

  /// Encodes this `JSONValue` into a single-value `Encoder` container.
  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null:
      try container.encodeNil()
    case .bool(let v):
      try container.encode(v)
    case .integer(let v):
      try container.encode(v)
    case .double(let v, _):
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
    case .double(_, .some(let literal)):
      out.append(contentsOf: literal.utf8)
    case .double(let v, nil):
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
