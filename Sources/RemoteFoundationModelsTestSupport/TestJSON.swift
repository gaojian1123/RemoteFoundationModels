public import Foundation
import FoundationModels

/// Independent JSON reader for asserting encoded HTTP request bytes without reaching into internals.
public struct TestJSON: Equatable, Sendable {
  private let content: GeneratedContent

  /// Parses raw UTF-8 JSON bytes into a ``TestJSON`` value.
  public static func parse(_ data: Data) throws -> Self {
    try Self(content: GeneratedContent(json: String(decoding: data, as: UTF8.self)))
  }

  /// Accesses a JSON object property by key, or returns `nil` if absent or not an object.
  public subscript(name: String) -> Self? {
    guard case .structure(let properties, _) = content.kind else { return nil }
    return properties[name].map(Self.init)
  }

  /// Accesses a JSON array element by index, or returns `nil` if out of bounds or not an array.
  public subscript(index: Int) -> Self? {
    guard case .array(let values) = content.kind, values.indices.contains(index) else { return nil }
    return Self(content: values[index])
  }

  /// Returns `self` when this value is a JSON object, or `nil` otherwise.
  public var objectValue: Self? {
    guard case .structure = content.kind else { return nil }
    return self
  }

  /// Returns the elements when this value is a JSON array, or `nil` otherwise.
  public var arrayValue: [Self]? {
    guard case .array(let values) = content.kind else { return nil }
    return values.map(Self.init)
  }

  /// Returns the underlying string when this value is a JSON string, or `nil` otherwise.
  public var stringValue: String? {
    guard case .string(let value) = content.kind else { return nil }
    return value
  }

  /// Whether this value represents JSON `null`.
  public var isNull: Bool {
    if case .null = content.kind { return true }
    return false
  }

  /// Compares two ``TestJSON`` values using key-order-independent object equality.
  public static func == (lhs: Self, rhs: Self) -> Bool {
    // GeneratedContent may reorder nested object keys when parsing JSON.
    if case .structure(let left, _) = lhs.content.kind, case .structure(let right, _) = rhs.content.kind {
      return left.mapValues(Self.init) == right.mapValues(Self.init)
    }
    return lhs.content.kind == rhs.content.kind
  }

  /// Constructs a JSON string literal.
  public static func string(_ value: String) -> Self { Self(content: .init(kind: .string(value))) }

  /// Constructs a JSON numeric literal from an integer.
  public static func integer(_ value: Int) -> Self { .double(Double(value)) }

  /// Constructs a JSON numeric literal from a floating-point value.
  public static func double(_ value: Double) -> Self { Self(content: .init(kind: .number(value))) }

  /// Constructs a JSON boolean literal.
  public static func bool(_ value: Bool) -> Self { Self(content: .init(kind: .bool(value))) }

  /// Constructs a JSON array literal.
  public static func array(_ values: [Self]) -> Self { Self(content: .init(kind: .array(values.map(\.content)))) }

  /// Constructs a JSON object literal from ordered key-value pairs.
  public static func object(_ values: KeyValuePairs<String, Self>) -> Self {
    let fields = Dictionary(uniqueKeysWithValues: values.map { ($0.key, $0.value.content) })
    return Self(content: .init(kind: .structure(properties: fields, orderedKeys: values.map(\.key))))
  }
}
