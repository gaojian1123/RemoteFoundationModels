public import Foundation

/// Error raised when parsing malformed RFC 8259 JSON data.
public struct JSONParsingError: Error, LocalizedError, Sendable, Equatable {
  /// Human-readable description of the parse failure.
  public var message: String
  /// Zero-based UTF-8 byte offset where parsing failed, if known.
  public var byteOffset: Int?

  /// Creates a JSON parsing error with an optional byte offset.
  public init(_ message: String, byteOffset: Int? = nil) {
    self.message = message
    self.byteOffset = byteOffset
  }

  /// Localized human-readable description including `byteOffset` when present.
  public var errorDescription: String? {
    if let byteOffset {
      return "Invalid JSON at byte \(byteOffset): \(message)"
    }
    return "Invalid JSON: \(message)"
  }
}

/// An insertion-order-preserving JSON object for deterministic serialization and prefix caching.
public struct JSONObject: Sendable, Hashable, Sequence, ExpressibleByDictionaryLiteral, Codable,
  CustomDebugStringConvertible
{
  private var orderedKeys: [String]
  private var storage: [String: JSONValue]

  /// Creates an empty JSON object.
  public init() {
    self.orderedKeys = []
    self.storage = [:]
  }

  /// Creates a JSON object from ordered key/value pairs, updating existing keys in place.
  public init(_ entries: [(String, JSONValue)]) {
    self.orderedKeys = []
    self.storage = [:]
    self.orderedKeys.reserveCapacity(entries.count)
    self.storage.reserveCapacity(entries.count)
    for (key, value) in entries {
      self[key] = value
    }
  }

  /// Creates a JSON object from a dictionary literal while preserving literal key order.
  public init(dictionaryLiteral elements: (String, JSONValue)...) {
    self.init(elements)
  }

  /// Ordered list of keys currently stored in this object.
  public var keys: [String] { orderedKeys }
  /// Number of key/value pairs in this object.
  public var count: Int { orderedKeys.count }
  /// Whether this object contains no entries.
  public var isEmpty: Bool { orderedKeys.isEmpty }

  /// Key/value pairs in insertion order.
  public var entries: [(key: String, value: JSONValue)] {
    orderedKeys.compactMap { key in
      guard let value = storage[key] else { return nil }
      return (key: key, value: value)
    }
  }

  /// Accesses or updates the value for `key`, appending new keys in insertion order.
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

  /// Removes and returns the value stored for `key`, if present.
  @discardableResult
  public mutating func removeValue(forKey key: String) -> JSONValue? {
    guard let removed = storage.removeValue(forKey: key) else { return nil }
    if let idx = orderedKeys.firstIndex(of: key) {
      orderedKeys.remove(at: idx)
    }
    return removed
  }

  /// Inserts or replaces `key` only when `value` is non-`nil`.
  public mutating func setIfPresent(_ key: String, _ value: JSONValue?) {
    if let value {
      self[key] = value
    }
  }

  /// Returns an iterator over `(key, value)` pairs in insertion order.
  public func makeIterator() -> IndexingIterator<[(key: String, value: JSONValue)]> {
    entries.makeIterator()
  }

  /// Returns whether two JSON objects have identical keys in the same order and equal values.
  public static func == (lhs: JSONObject, rhs: JSONObject) -> Bool {
    lhs.orderedKeys == rhs.orderedKeys && lhs.storage == rhs.storage
  }

  /// Hashes this object's ordered keys and corresponding values.
  public func hash(into hasher: inout Hasher) {
    hasher.combine(orderedKeys)
    for key in orderedKeys {
      hasher.combine(storage[key])
    }
  }

  /// Compact serialized JSON representation for debugging.
  public var debugDescription: String {
    encodedString()
  }

  /// Parses UTF-8 JSON bytes into a top-level `JSONObject`.
  public static func parse(_ data: Data) throws -> JSONObject {
    let value = try JSONValue.parse(data)
    guard case .object(let object) = value else {
      throw JSONParsingError("Expected top-level JSON object")
    }
    return object
  }

  /// Parses a JSON string into a top-level `JSONObject`.
  public static func parse(_ string: String) throws -> JSONObject {
    try parse(Data(string.utf8))
  }

  /// Serializes this object to deterministic UTF-8 JSON bytes.
  public func encodedData(prettyPrinted: Bool = false) -> Data {
    JSONValue.object(self).encodedData(prettyPrinted: prettyPrinted)
  }

  /// Serializes this object to a deterministic JSON string.
  public func encodedString(prettyPrinted: Bool = false) -> String {
    JSONValue.object(self).encodedString(prettyPrinted: prettyPrinted)
  }

  /// Decodes a `JSONObject` from a `Decoder` keyed container.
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

  /// Encodes this object's entries in insertion order into an `Encoder` keyed container.
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: DynamicCodingKey.self)
    for key in orderedKeys {
      guard let value = storage[key] else { continue }
      try container.encode(value, forKey: DynamicCodingKey(stringValue: key))
    }
  }
}

/// Deterministic JSON AST preserving object key insertion order and exact numeric/boolean fidelity.
///
/// Intentionally does NOT conform to `ExpressibleByNilLiteral` to prevent `compactMap` nil-to-null bugs.
public enum JSONValue: Sendable, Hashable, Codable, CustomDebugStringConvertible,
  ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
  ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
  /// JSON `null` literal.
  case null
  /// JSON boolean literal.
  case bool(Bool)
  /// Exact 64-bit signed integer JSON number.
  case integer(Int64)
  /// Floating-point JSON number.
  case double(Double)
  /// JSON string value.
  case string(String)
  /// Ordered JSON array.
  case array([JSONValue])
  /// Insertion-order-preserving JSON object.
  case object(JSONObject)

  /// Creates a `.string` JSON value from a string literal.
  public init(stringLiteral value: String) {
    self = .string(value)
  }

  /// Creates an `.integer` JSON value from an integer literal.
  public init(integerLiteral value: Int64) {
    self = .integer(value)
  }

  /// Creates a `.double` JSON value from a floating-point literal.
  public init(floatLiteral value: Double) {
    self = .double(value)
  }

  /// Creates a `.bool` JSON value from a boolean literal.
  public init(booleanLiteral value: Bool) {
    self = .bool(value)
  }

  /// Creates an `.array` JSON value from an array literal.
  public init(arrayLiteral elements: JSONValue...) {
    self = .array(elements)
  }

  /// Creates an `.object` JSON value from a dictionary literal, preserving key order.
  public init(dictionaryLiteral elements: (String, JSONValue)...) {
    self = .object(JSONObject(elements))
  }

  /// Whether this value is `.null`.
  public var isNull: Bool {
    if case .null = self { return true }
    return false
  }

  /// Underlying `Bool` if this value is `.bool`, otherwise `nil`.
  public var boolValue: Bool? {
    if case .bool(let v) = self { return v }
    return nil
  }

  /// Underlying `String` if this value is `.string`, otherwise `nil`.
  public var stringValue: String? {
    if case .string(let v) = self { return v }
    return nil
  }

  /// Exact `Int64` representation if this value is `.integer` or an integral `.double`.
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

  /// Exact `Int` representation if this value fits in `Int`.
  public var intValue: Int? {
    int64Value.flatMap { Int(exactly: $0) }
  }

  /// `Double` representation if this value is numeric (`.integer` or `.double`).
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

  /// Underlying array if this value is `.array`, otherwise `nil`.
  public var arrayValue: [JSONValue]? {
    if case .array(let v) = self { return v }
    return nil
  }

  /// Underlying object if this value is `.object`, otherwise `nil`.
  public var objectValue: JSONObject? {
    if case .object(let v) = self { return v }
    return nil
  }

  /// Looks up `key` if this value is `.object`, otherwise returns `nil`.
  public subscript(key: String) -> JSONValue? {
    if case .object(let obj) = self {
      return obj[key]
    }
    return nil
  }

  /// Looks up `index` if this value is `.array` and `index` is in bounds, otherwise returns `nil`.
  public subscript(index: Int) -> JSONValue? {
    if case .array(let arr) = self, arr.indices.contains(index) {
      return arr[index]
    }
    return nil
  }

  /// Compact serialized JSON representation for debugging.
  public var debugDescription: String {
    encodedString()
  }

  /// Parses UTF-8 RFC 8259 JSON bytes into a `JSONValue`.
  public static func parse(_ data: Data) throws -> JSONValue {
    try data.withUnsafeBytes { rawBuffer in
      let bytes = rawBuffer.bindMemory(to: UInt8.self)
      var parser = RFC8259Parser(bytes: bytes)
      return try parser.parseRoot()
    }
  }

  /// Parses an RFC 8259 JSON string into a `JSONValue`.
  public static func parse(_ string: String) throws -> JSONValue {
    try parse(Data(string.utf8))
  }

  /// Encodes an `Encodable` value with `encoder` and parses the result into a `JSONValue`.
  public static func fromEncodable<T: Encodable>(_ value: T, encoder: JSONEncoder = JSONEncoder()) throws -> JSONValue {
    let data = try encoder.encode(value)
    return try parse(data)
  }

  /// Serializes this JSON value to deterministic UTF-8 bytes.
  public func encodedData(prettyPrinted: Bool = false) -> Data {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(128)
    let writer = DeterministicJSONWriter(prettyPrinted: prettyPrinted)
    writer.write(self, into: &bytes, depth: 0)
    return Data(bytes)
  }

  /// Serializes this JSON value to a deterministic JSON string.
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

  /// Decodes a `JSONValue` from a single-value `Decoder` container.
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
        debugDescription: "Unsupported JSON value",
      )
    }
  }

  /// Encodes this `JSONValue` into a single-value `Encoder` container.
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
