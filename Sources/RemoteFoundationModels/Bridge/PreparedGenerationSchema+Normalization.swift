import Foundation

extension PreparedGenerationSchema {
  /// The 13 universal structural keywords retained by `portableSchema`.
  static let portableKeywords: Set<String> = [
    "$defs",
    "$ref",
    "additionalProperties",
    "allOf",
    "anyOf",
    "const",
    "description",
    "enum",
    "items",
    "properties",
    "required",
    "title",
    "type",
  ]

  /// Sanitizes a schema name to ASCII `[A-Za-z0-9_-]`, trims leading/trailing `_`,
  /// falls back to `"structured_output"` if empty, and truncates to 64 characters.
  static func sanitizeSchemaName(_ raw: String) -> String {
    let mapped = raw.map { ch -> Character in
      if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-") {
        return ch
      }
      return "_"
    }
    let trimmed = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    guard !trimmed.isEmpty else {
      return "structured_output"
    }
    return String(trimmed.prefix(64))
  }

  // MARK: - Strict Normalization

  /// Normalizes a JSON Schema node for strict remote structured-output compatibility.
  ///
  /// - Reorders `properties` and `required` according to `x-order`
  /// - Strips `$schema`, `x-order`, and any sibling keywords next to `$ref`
  /// - Rewrites `oneOf` to `anyOf` and `definitions` to `$defs`
  /// - Enforces `additionalProperties: false` and full `required` on all object nodes
  /// - Marks originally optional properties nullable
  static func normalizeNode(_ node: JSONObject) -> JSONObject {
    // `$ref` must have zero sibling keywords under strict remote JSON Schema.
    if let ref = node["$ref"]?.stringValue {
      return JSONObject([("$ref", .string(ref))])
    }

    var result = JSONObject()
    let xOrder = node["x-order"]?.arrayValue?.compactMap(\.stringValue) ?? []
    let originalRequired = Set(node["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])

    var combinedAnyOf: [JSONValue] = []
    if let anyOf = node["anyOf"]?.arrayValue {
      combinedAnyOf.append(contentsOf: anyOf.map(normalizeValue))
    }
    if let oneOf = node["oneOf"]?.arrayValue {
      combinedAnyOf.append(contentsOf: oneOf.map(normalizeValue))
    }

    var hasObjectProperties = false
    var orderedPropertyNames: [String] = []

    for (key, value) in node {
      switch key {
      case "$schema", "x-order", "oneOf", "anyOf", "required", "additionalProperties":
        continue

      case "allOf":
        if let branches = value.arrayValue {
          result["allOf"] = .array(branches.map(normalizeValue))
        }

      case "properties":
        guard let rawProps = value.objectValue else { continue }
        hasObjectProperties = true
        orderedPropertyNames = orderedKeys(for: rawProps, preferredOrder: xOrder)

        var normalizedProps = JSONObject()
        for propName in orderedPropertyNames {
          guard let propValue = rawProps[propName] else { continue }
          let normalizedProp: JSONValue
          if case .object(let propObj) = propValue {
            let base = normalizeNode(propObj)
            if originalRequired.contains(propName) {
              normalizedProp = .object(base)
            } else {
              normalizedProp = .object(makeNullable(base))
            }
          } else {
            normalizedProp = propValue
          }
          normalizedProps[propName] = normalizedProp
        }
        result["properties"] = .object(normalizedProps)

      case "items":
        result["items"] = normalizeValue(value)

      case "$defs", "definitions":
        if let defs = value.objectValue {
          var normalizedDefs = result["$defs"]?.objectValue ?? JSONObject()
          for (defName, defVal) in defs {
            normalizedDefs[defName] = normalizeValue(defVal)
          }
          result["$defs"] = .object(normalizedDefs)
        }

      default:
        result[key] = value
      }
    }

    if !combinedAnyOf.isEmpty {
      result["anyOf"] = .array(combinedAnyOf)
    }

    let isObjectNode = hasObjectProperties || isObjectType(node["type"])
    if isObjectNode {
      if hasObjectProperties {
        result["required"] = .array(orderedPropertyNames.map { .string($0) })
      } else if let req = node["required"] {
        result["required"] = req
      } else {
        result["required"] = .array([])
      }
      result["additionalProperties"] = .bool(false)
    }

    return result
  }

  private static func normalizeValue(_ value: JSONValue) -> JSONValue {
    if case .object(let obj) = value {
      return .object(normalizeNode(obj))
    }
    return value
  }

  private static func orderedKeys(for props: JSONObject, preferredOrder: [String]) -> [String] {
    var result: [String] = []
    var seen: Set<String> = []
    for key in preferredOrder where props[key] != nil {
      if seen.insert(key).inserted {
        result.append(key)
      }
    }
    for key in props.keys where !seen.contains(key) {
      seen.insert(key)
      result.append(key)
    }
    return result
  }

  private static func isObjectType(_ typeValue: JSONValue?) -> Bool {
    guard let typeValue else { return false }
    switch typeValue {
    case .string(let s):
      return s == "object"
    case .array(let arr):
      return arr.contains(.string("object"))
    default:
      return false
    }
  }

  private static func isAlreadyNullable(_ schema: JSONObject) -> Bool {
    if case .string("null") = schema["type"] {
      return true
    }
    if case .array(let types) = schema["type"], types.contains(.string("null")) {
      return true
    }
    if case .array(let branches) = schema["anyOf"] {
      for branch in branches {
        if case .object(let obj) = branch, obj["type"] == .string("null") {
          return true
        }
      }
    }
    return false
  }

  private static func makeNullable(_ schema: JSONObject) -> JSONObject {
    if isAlreadyNullable(schema) {
      return schema
    }

    let isCompositeOrRestricted =
      schema["$ref"] != nil
      || schema["anyOf"] != nil
      || schema["allOf"] != nil
      || schema["enum"] != nil
      || schema["const"] != nil

    if !isCompositeOrRestricted, case .string(let primitiveType) = schema["type"] {
      var updated = schema
      updated["type"] = .array([.string(primitiveType), .string("null")])
      return updated
    }

    if var existingAnyOf = schema["anyOf"]?.arrayValue, schema.count == 1 {
      existingAnyOf.append(.object(["type": .string("null")]))
      return JSONObject([("anyOf", .array(existingAnyOf))])
    }

    return JSONObject([
      (
        "anyOf",
        .array([
          .object(schema),
          .object(["type": .string("null")]),
        ]),
      )
    ])
  }

  // MARK: - Portable 13-Keyword Downgrade

  static func makePortableNode(_ node: JSONObject) -> JSONObject {
    if let ref = node["$ref"]?.stringValue {
      return JSONObject([("$ref", .string(ref))])
    }

    var result = JSONObject()
    var constraintHints: [String] = []
    var existingDescription: String?

    for (key, value) in node {
      if key == "description" {
        existingDescription = value.stringValue
        continue
      }

      if portableKeywords.contains(key) {
        switch key {
        case "properties":
          if let props = value.objectValue {
            var portableProps = JSONObject()
            for (propName, propVal) in props {
              portableProps[propName] = makePortableValue(propVal)
            }
            result["properties"] = .object(portableProps)
          }
        case "$defs":
          if let defs = value.objectValue {
            var portableDefs = JSONObject()
            for (defName, defVal) in defs {
              portableDefs[defName] = makePortableValue(defVal)
            }
            result["$defs"] = .object(portableDefs)
          }
        case "items":
          result["items"] = makePortableValue(value)
        case "anyOf", "allOf":
          if let branches = value.arrayValue {
            result[key] = .array(branches.map(makePortableValue))
          }
        default:
          result[key] = value
        }
      } else if let hint = constraintHint(forKeyword: key, value: value) {
        constraintHints.append(hint)
      }
    }

    if existingDescription != nil || !constraintHints.isEmpty {
      var parts: [String] = []
      if let existingDescription, !existingDescription.isEmpty {
        parts.append(existingDescription)
      }
      if !constraintHints.isEmpty {
        parts.append(constraintHints.joined(separator: " "))
      }
      result["description"] = .string(parts.joined(separator: " "))
    }

    return result
  }

  private static func makePortableValue(_ value: JSONValue) -> JSONValue {
    if case .object(let obj) = value {
      return .object(makePortableNode(obj))
    }
    return value
  }

  private static func constraintHint(forKeyword key: String, value: JSONValue) -> String? {
    switch key {
    case "minimum":
      return "Minimum value: \(formatScalar(value))."
    case "maximum":
      return "Maximum value: \(formatScalar(value))."
    case "exclusiveMinimum":
      return "Must be greater than \(formatScalar(value))."
    case "exclusiveMaximum":
      return "Must be less than \(formatScalar(value))."
    case "multipleOf":
      return "Must be a multiple of \(formatScalar(value))."
    case "minItems":
      return "Minimum items: \(formatScalar(value))."
    case "maxItems":
      return "Maximum items: \(formatScalar(value))."
    case "uniqueItems":
      return value.boolValue == true ? "Items must be unique." : nil
    case "minLength":
      return "Minimum length: \(formatScalar(value))."
    case "maxLength":
      return "Maximum length: \(formatScalar(value))."
    case "pattern":
      if let pattern = value.stringValue {
        return "Must match pattern: \(pattern)."
      }
      return nil
    case "format":
      if let format = value.stringValue {
        return "Format: \(format)."
      }
      return nil
    default:
      return nil
    }
  }

  private static func formatScalar(_ value: JSONValue) -> String {
    switch value {
    case .integer(let v): String(v)
    case .double(let v): String(v)
    case .string(let s): s
    case .bool(let b): b ? "true" : "false"
    default: value.encodedString()
    }
  }
}
