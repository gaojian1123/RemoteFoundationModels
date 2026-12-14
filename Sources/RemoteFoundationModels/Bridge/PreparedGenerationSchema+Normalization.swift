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

  /// Normalizes a root JSON Schema document, tracking any `$defs`/`definitions` reachable from
  /// an `allOf` intersection context so referenced definitions do not gain `additionalProperties: false`.
  static func normalizeRoot(_ root: JSONObject, preserveOptionalProperties: Bool = false) -> JSONObject {
    let allOfDefs = collectAllOfReferencedDefinitions(in: root)
    return normalizeNode(
      root, isRoot: true, allOfReferencedDefs: allOfDefs, preserveOptionalProperties: preserveOptionalProperties,
    )
  }

  /// Normalizes a JSON Schema node for strict remote structured-output compatibility.
  ///
  /// - Reorders `properties` and `required` according to `x-order`
  /// - Strips `$schema`, `x-order`, and any sibling keywords next to `$ref` (preserving root `$defs`/`definitions`)
  /// - Rewrites `oneOf` to `anyOf` and `definitions` to `$defs`
  /// - Closes non-intersected objects and, unless preserving optionality, makes optional properties required and nullable
  static func normalizeNode(
    _ node: JSONObject,
    isRoot: Bool = false,
    inAllOfBranch: Bool = false,
    allOfReferencedDefs: Set<String> = [],
    preserveOptionalProperties: Bool = false,
  ) -> JSONObject {
    func normalizeValue(_ value: JSONValue, inAllOfBranch: Bool) -> JSONValue {
      guard let child = value.objectValue else { return value }
      return .object(
        normalizeNode(child, inAllOfBranch: inAllOfBranch, preserveOptionalProperties: preserveOptionalProperties))
    }

    // `$ref` must have zero sibling keywords under strict remote JSON Schema (except root `$defs`/
    // `definitions`, which define the `$ref` target itself); also rewrite Draft-07 `#/definitions/...`
    // pointers because `definitions` is migrated to `$defs`.
    if let ref = node["$ref"]?.stringValue {
      let rewritten =
        ref.hasPrefix("#/definitions/")
        ? "#/$defs/" + ref.dropFirst("#/definitions/".count)
        : ref
      var refObject = JSONObject([("$ref", .string(rewritten))])
      if isRoot {
        var normalizedDefs = JSONObject()
        for defsKey in ["$defs", "definitions"] {
          if let defs = node[defsKey]?.objectValue {
            for (defName, defVal) in defs {
              normalizedDefs[defName] = normalizeValue(
                defVal,
                inAllOfBranch: allOfReferencedDefs.contains(defName),
              )
            }
          }
        }
        if !normalizedDefs.isEmpty {
          refObject["$defs"] = .object(normalizedDefs)
        }
      }
      return refObject
    }

    var result = JSONObject()
    let xOrder = node["x-order"]?.arrayValue?.compactMap(\.stringValue) ?? []
    let originalRequired = Set(node["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])

    let childInAllOf = inAllOfBranch || (node["allOf"] != nil)

    var combinedAnyOf: [JSONValue] = []
    if let anyOf = node["anyOf"]?.arrayValue {
      combinedAnyOf.append(contentsOf: anyOf.map { normalizeValue($0, inAllOfBranch: childInAllOf) })
    }
    if let oneOf = node["oneOf"]?.arrayValue {
      combinedAnyOf.append(contentsOf: oneOf.map { normalizeValue($0, inAllOfBranch: childInAllOf) })
    }

    var hasObjectProperties = false
    var orderedPropertyNames: [String] = []

    for (key, value) in node {
      switch key {
      case "$schema", "x-order", "oneOf", "anyOf", "required", "additionalProperties":
        continue

      case "allOf":
        if let branches = value.arrayValue {
          result["allOf"] = .array(branches.map { normalizeValue($0, inAllOfBranch: true) })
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
            let base = normalizeNode(
              propObj, inAllOfBranch: childInAllOf, preserveOptionalProperties: preserveOptionalProperties,
            )
            if preserveOptionalProperties || childInAllOf || originalRequired.contains(propName) {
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
        result["items"] = normalizeValue(value, inAllOfBranch: childInAllOf)

      case "$defs", "definitions":
        if let defs = value.objectValue {
          var normalizedDefs = result["$defs"]?.objectValue ?? JSONObject()
          for (defName, defVal) in defs {
            normalizedDefs[defName] = normalizeValue(
              defVal,
              inAllOfBranch: allOfReferencedDefs.contains(defName),
            )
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
    if childInAllOf {
      // Preserve authored `required` and `additionalProperties` verbatim (even on typeless branches
      // such as `{"required": ["extra"]}` or `{"additionalProperties": false}`), never auto-closing
      // objects or forcing optional fields into `required` across `allOf` intersections.
      if let req = node["required"] {
        result["required"] = req
      }
      if let explicitAdditionalProperties = node["additionalProperties"] {
        result["additionalProperties"] = normalizeValue(explicitAdditionalProperties, inAllOfBranch: true)
      }
    } else if isObjectNode {
      if hasObjectProperties {
        let required =
          preserveOptionalProperties ? orderedPropertyNames.filter(originalRequired.contains) : orderedPropertyNames
        result["required"] = .array(required.map { .string($0) })
      } else if let req = node["required"] {
        result["required"] = req
      } else {
        result["required"] = .array([])
      }
      result["additionalProperties"] = .bool(false)
    } else {
      if let req = node["required"] {
        result["required"] = req
      }
      if let explicitAdditionalProperties = node["additionalProperties"] {
        result["additionalProperties"] = normalizeValue(explicitAdditionalProperties, inAllOfBranch: false)
      }
    }

    return result
  }

  /// Collects root local definition names (`$defs` / `definitions`) transitively reachable from
  /// any `allOf` intersection branch across `allOf` / `anyOf` / `oneOf` / `$ref`.
  private static func collectAllOfReferencedDefinitions(in root: JSONObject) -> Set<String> {
    var allDefs: [String: JSONObject] = [:]
    for defsKey in ["$defs", "definitions"] {
      if let defs = root[defsKey]?.objectValue {
        for (name, value) in defs {
          if let obj = value.objectValue {
            allDefs[name] = obj
          }
        }
      }
    }
    guard !allDefs.isEmpty else { return [] }

    var referenced: Set<String> = []
    var visitedDefs: Set<String> = []

    func localDefinitionName(from ref: String) -> String? {
      let rawSuffix: Substring
      if ref.hasPrefix("#/$defs/") {
        rawSuffix = ref.dropFirst("#/$defs/".count)
      } else if ref.hasPrefix("#/definitions/") {
        rawSuffix = ref.dropFirst("#/definitions/".count)
      } else {
        return nil
      }
      // Only match direct single-segment root definition pointers; decode RFC 6901 escapes.
      guard !rawSuffix.isEmpty, !rawSuffix.contains("/") else {
        return nil
      }
      return String(rawSuffix)
        .replacingOccurrences(of: "~1", with: "/")
        .replacingOccurrences(of: "~0", with: "~")
    }

    func walk(_ node: JSONObject, inAllOf: Bool) {
      let childInAllOf = inAllOf || (node["allOf"] != nil)
      if childInAllOf, let ref = node["$ref"]?.stringValue, let defName = localDefinitionName(from: ref) {
        referenced.insert(defName)
        if visitedDefs.insert(defName).inserted, let defObj = allDefs[defName] {
          walk(defObj, inAllOf: true)
        }
        return
      }
      if let branches = node["allOf"]?.arrayValue {
        for case .object(let branch) in branches {
          walk(branch, inAllOf: true)
        }
      }
      for key in ["anyOf", "oneOf"] {
        if let branches = node[key]?.arrayValue {
          for case .object(let branch) in branches {
            walk(branch, inAllOf: childInAllOf)
          }
        }
      }
      if let props = node["properties"]?.objectValue {
        for (_, propVal) in props {
          if case .object(let propObj) = propVal {
            walk(propObj, inAllOf: childInAllOf)
          }
        }
      }
      if case .object(let itemsObj) = node["items"] {
        walk(itemsObj, inAllOf: childInAllOf)
      }
      if case .object(let addPropsObj) = node["additionalProperties"] {
        walk(addPropsObj, inAllOf: childInAllOf)
      }
      for defsKey in ["$defs", "definitions"] {
        if let defs = node[defsKey]?.objectValue {
          for (_, defVal) in defs {
            if case .object(let defObj) = defVal {
              walk(defObj, inAllOf: false)
            }
          }
        }
      }
    }

    walk(root, inAllOf: false)
    return referenced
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

  // MARK: - Wire constraint projection

  static func makePortableNode(_ node: JSONObject) -> JSONObject {
    project(node) { key, _ in !portableKeywords.contains(key) }
  }

  /// Anthropic accepts simple patterns, formats and minItems 0/1 even in strict tools.
  static func makeAnthropicNode(_ node: JSONObject) -> JSONObject {
    project(node) { key, value in
      switch key {
      case "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf",
        "minLength", "maxLength", "maxItems", "uniqueItems":
        true
      case "minItems":
        value.intValue != 0 && value.intValue != 1
      default:
        false
      }
    }
  }

  private static func project(_ node: JSONObject, folding: (String, JSONValue) -> Bool) -> JSONObject {
    func projectValue(_ value: JSONValue) -> JSONValue {
      guard let child = value.objectValue else { return value }
      return .object(project(child, folding: folding))
    }

    if let ref = node["$ref"]?.stringValue {
      var refObject = JSONObject([("$ref", .string(ref))])
      if let defs = node["$defs"]?.objectValue, !defs.isEmpty {
        var portableDefs = JSONObject()
        for (defName, defVal) in defs {
          portableDefs[defName] = projectValue(defVal)
        }
        refObject["$defs"] = .object(portableDefs)
      }
      return refObject
    }

    var result = JSONObject()
    var constraintHints: [String] = []
    var existingDescription: String?

    for (key, value) in node {
      if key == "description" {
        existingDescription = value.stringValue
        continue
      }

      if !folding(key, value) {
        switch key {
        case "properties":
          if let props = value.objectValue {
            var portableProps = JSONObject()
            for (propName, propVal) in props {
              portableProps[propName] = projectValue(propVal)
            }
            result["properties"] = .object(portableProps)
          }
        case "$defs":
          if let defs = value.objectValue {
            var portableDefs = JSONObject()
            for (defName, defVal) in defs {
              portableDefs[defName] = projectValue(defVal)
            }
            result["$defs"] = .object(portableDefs)
          }
        case "items", "additionalProperties":
          result[key] = projectValue(value)
        case "anyOf", "allOf":
          if let branches = value.arrayValue {
            result[key] = .array(branches.map(projectValue))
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
