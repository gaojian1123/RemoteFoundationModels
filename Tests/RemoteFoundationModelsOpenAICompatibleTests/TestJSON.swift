import Foundation
import FoundationModels

/// Independent JSON reader for asserting encoded HTTP request bytes without reaching into internals.
struct TestJSON: Equatable, Sendable {
  private let content: GeneratedContent

  static func parse(_ data: Data) throws -> Self {
    try Self(content: GeneratedContent(json: String(decoding: data, as: UTF8.self)))
  }

  subscript(name: String) -> Self? {
    guard case .structure(let properties, _) = content.kind else { return nil }
    return properties[name].map(Self.init)
  }

  subscript(index: Int) -> Self? {
    guard case .array(let values) = content.kind, values.indices.contains(index) else { return nil }
    return Self(content: values[index])
  }

  var objectValue: Self? {
    guard case .structure = content.kind else { return nil }
    return self
  }

  var arrayValue: [Self]? {
    guard case .array(let values) = content.kind else { return nil }
    return values.map(Self.init)
  }

  var stringValue: String? {
    guard case .string(let value) = content.kind else { return nil }
    return value
  }

  var isNull: Bool {
    if case .null = content.kind { return true }
    return false
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    if case .structure(let left, _) = lhs.content.kind, case .structure(let right, _) = rhs.content.kind {
      return left.mapValues(Self.init) == right.mapValues(Self.init)
    }
    return lhs.content.kind == rhs.content.kind
  }

  static func string(_ value: String) -> Self { Self(content: .init(kind: .string(value))) }
  static func integer(_ value: Int) -> Self { .double(Double(value)) }
  static func double(_ value: Double) -> Self { Self(content: .init(kind: .number(value))) }
  static func bool(_ value: Bool) -> Self { Self(content: .init(kind: .bool(value))) }
  static func array(_ values: [Self]) -> Self { Self(content: .init(kind: .array(values.map(\.content)))) }
}
