import Foundation
import RemoteFoundationModelsCore

/// Merges streaming OpenRouter `reasoning_details` chunks in linear time and filters unsigned entries for replay.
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

  private struct TypeID: Hashable, Sendable {
    var type: String
    var id: String
  }

  private struct Entry: Sendable {
    var index: Int
    var id: String
    var base: JSONObject
    var appended: [String: String] = [:]
  }

  private static let appendedFields = ["text", "summary", "data", "arguments", "result"]
  private static let replacedFields = ["signature", "format", "tool_name", "tool_call_id"]

  private var entries: [Entry] = []
  private var posByKey: [Key: Int] = [:]
  private var lastPosByTypeIndex: [TypeIndex: Int] = [:]
  private var lastPosByTypeID: [TypeID: Int] = [:]

  init() {}

  var isEmpty: Bool { entries.isEmpty }

  mutating func ingest(_ details: [JSONValue]) {
    for (fallbackIdx, raw) in details.enumerated() {
      guard case .object(let obj) = raw else { continue }
      let type = obj["type"]?.stringValue ?? "reasoning.text"
      let explicitIndex = obj["index"]?.intValue
      let id = obj["id"]?.stringValue ?? ""

      let resolvedPos: Int?
      if explicitIndex == nil, !id.isEmpty, let pos = lastPosByTypeID[TypeID(type: type, id: id)] {
        resolvedPos = pos
      } else {
        let index = explicitIndex ?? fallbackIdx
        let typeIndex = TypeIndex(type: type, index: index)
        let candidate = Key(type: type, index: index, id: id)
        if let pos = posByKey[candidate] {
          resolvedPos = pos
        } else if id.isEmpty, let pos = lastPosByTypeIndex[typeIndex] {
          resolvedPos = pos
        } else if !id.isEmpty, let pos = lastPosByTypeIndex[typeIndex], entries[pos].id.isEmpty {
          posByKey.removeValue(forKey: Key(type: type, index: index, id: ""))
          entries[pos].id = id
          entries[pos].base["id"] = .string(id)
          posByKey[candidate] = pos
          lastPosByTypeID[TypeID(type: type, id: id)] = pos
          resolvedPos = pos
        } else {
          resolvedPos = nil
        }
      }

      if let pos = resolvedPos {
        for field in Self.appendedFields {
          if let fragment = obj[field]?.stringValue, !fragment.isEmpty {
            entries[pos].appended[field, default: ""] += fragment
          }
        }
        for field in Self.replacedFields {
          if let value = obj[field]?.stringValue, !value.isEmpty {
            entries[pos].base[field] = .string(value)
          }
        }
        let typeIndex = TypeIndex(type: type, index: entries[pos].index)
        lastPosByTypeIndex[typeIndex] = pos
        if !entries[pos].id.isEmpty {
          lastPosByTypeID[TypeID(type: type, id: entries[pos].id)] = pos
        }
      } else {
        let index = explicitIndex ?? fallbackIdx
        var appended: [String: String] = [:]
        for field in Self.appendedFields {
          if let initial = obj[field]?.stringValue, !initial.isEmpty {
            appended[field] = initial
          }
        }
        let pos = entries.count
        entries.append(Entry(index: index, id: id, base: obj, appended: appended))
        posByKey[Key(type: type, index: index, id: id)] = pos
        lastPosByTypeIndex[TypeIndex(type: type, index: index)] = pos
        if !id.isEmpty {
          lastPosByTypeID[TypeID(type: type, id: id)] = pos
        }
      }
    }
  }

  func mergedArray() -> [JSONValue] {
    entries.map { entry in
      var object = entry.base
      for field in Self.appendedFields {
        if let value = entry.appended[field] {
          object[field] = .string(value)
        }
      }
      return .object(object)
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
}
