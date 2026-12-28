import Foundation
import RemoteFoundationModelsCore

/// Merges streaming OpenRouter `reasoning_details` chunks and filters unsigned entries for replay.
struct OpenRouterReasoningDetailsMerger: Sendable {
  private struct Key: Hashable, Sendable {
    var type: String
    var index: Int
    var id: String
  }

  private struct TypeIndex: Hashable, Sendable {
    var type: String
    var index: Int
  }

  private var orderedKeys: [Key] = []
  private var entries: [Key: JSONObject] = [:]
  private var lastKeyByTypeIndex: [TypeIndex: Key] = [:]

  init() {}

  var isEmpty: Bool { orderedKeys.isEmpty }

  mutating func ingest(_ details: [JSONValue]) {
    for (fallbackIdx, raw) in details.enumerated() {
      guard case .object(let obj) = raw else { continue }
      let type = obj["type"]?.stringValue ?? "reasoning.text"
      let index = obj["index"]?.intValue ?? fallbackIdx
      let id = obj["id"]?.stringValue ?? ""
      let typeIndex = TypeIndex(type: type, index: index)

      let key: Key
      let candidate = Key(type: type, index: index, id: id)
      if entries[candidate] != nil {
        key = candidate
      } else if id.isEmpty, let activeKey = lastKeyByTypeIndex[typeIndex], entries[activeKey] != nil {
        key = activeKey
      } else if !id.isEmpty,
        let activeKey = lastKeyByTypeIndex[typeIndex],
        activeKey.id.isEmpty,
        var unnamed = entries.removeValue(forKey: activeKey)
      {
        unnamed["id"] = .string(id)
        entries[candidate] = unnamed
        if let pos = orderedKeys.firstIndex(of: activeKey) {
          orderedKeys[pos] = candidate
        }
        key = candidate
      } else {
        key = candidate
      }

      if var existing = entries[key] {
        Self.appendStringField("text", from: obj, into: &existing)
        Self.appendStringField("summary", from: obj, into: &existing)
        Self.appendStringField("data", from: obj, into: &existing)
        Self.appendStringField("arguments", from: obj, into: &existing)
        Self.appendStringField("result", from: obj, into: &existing)
        Self.replaceStringField("signature", from: obj, into: &existing)
        Self.replaceStringField("format", from: obj, into: &existing)
        Self.replaceStringField("tool_name", from: obj, into: &existing)
        Self.replaceStringField("tool_call_id", from: obj, into: &existing)
        entries[key] = existing
      } else {
        orderedKeys.append(key)
        entries[key] = obj
      }
      lastKeyByTypeIndex[typeIndex] = key
    }
  }

  func mergedArray() -> [JSONValue] {
    orderedKeys.compactMap { key in
      entries[key].map { .object($0) }
    }
  }

  /// Filters merged `reasoning_details` for replay, dropping unsigned `reasoning.text` items
  /// for `anthropic-claude-v1` and `google-gemini-v1` formats.
  static func filteredForReplay(_ rawDetails: [JSONValue]) -> [JSONValue] {
    rawDetails.filter { item in
      guard case .object(let obj) = item else { return false }
      let type = obj["type"]?.stringValue ?? ""
      let format = obj["format"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
      if type == "reasoning.text",
        format == "anthropic-claude-v1" || format == "google-gemini-v1"
      {
        let signature = obj["signature"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !signature.isEmpty
      }
      return true
    }
  }

  private static func appendStringField(_ key: String, from incoming: JSONObject, into existing: inout JSONObject) {
    guard let fragment = incoming[key]?.stringValue, !fragment.isEmpty else { return }
    let previous = existing[key]?.stringValue ?? ""
    existing[key] = .string(previous + fragment)
  }

  private static func replaceStringField(_ key: String, from incoming: JSONObject, into existing: inout JSONObject) {
    guard let value = incoming[key]?.stringValue, !value.isEmpty else { return }
    existing[key] = .string(value)
  }
}
