import Foundation

extension PreparedGenerationSchema {
  // Definitions stay at the document root. Only references into the moved schema change;
  // keys named "$ref" in property maps or literal enum values are not references.
  static func rebaseForEnvelope(_ node: JSONObject) throws -> JSONObject {
    func move(_ value: JSONValue) throws -> JSONValue {
      guard let child = value.objectValue else { return value }
      return .object(try rebaseForEnvelope(child))
    }

    var result = node
    for (key, value) in node {
      switch key {
      case "$ref":
        if let ref = value.stringValue, ref == "#" || (ref.hasPrefix("#/") && !ref.hasPrefix("#/$defs/")) {
          result[key] = .string("#/properties/value" + ref.dropFirst())
        }
      case "properties", "$defs":
        guard let children = value.objectValue else { continue }
        result[key] = .object(try JSONObject(children.map { (name, child) in (name, try move(child)) }))
      case "items":
        result[key] = try move(value)
      case "anyOf":
        guard let branches = value.arrayValue else { continue }
        result[key] = .array(try branches.map(move))
      case "contains", "not", "if", "then", "else", "propertyNames", "patternProperties", "dependentSchemas",
        "unevaluatedItems", "unevaluatedProperties", "contentSchema":
        throw unsupportedGuide("Can't preserve subschemas under '\(key)' in a strict output envelope.")
      default:
        break
      }
    }
    return result
  }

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

  /// Project only schema positions, keeping property names and literal values intact.
  static func normalizeNode(_ node: JSONObject, for encoding: Encoding, isRoot: Bool = true) throws -> JSONObject {
    func project(_ value: JSONValue) throws -> JSONValue {
      guard let child = value.objectValue else { return value }
      return .object(try normalizeNode(child, for: encoding, isRoot: false))
    }

    let strict = encoding.requiresStrictObjects
    let required = Set(node["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
    let ref = node["$ref"]?.stringValue
    var result = JSONObject()
    var hints: [String] = []
    for (key, value) in node {
      // A root reference still needs the definitions it points to.
      if ref != nil, key != "$ref", !(isRoot && (key == "$defs" || key == "definitions")) {
        guard key == "$schema" || key == "title" || key == "description" || isAnnotation(key) else {
          throw unsupportedGuide("Place constraints in the referenced schema, not alongside $ref.")
        }
        continue
      }
      switch key {
      case "$schema", "x-order", "const":
        continue
      case "$ref":
        if let ref, ref.hasPrefix("#/definitions/") {
          result[key] = .string("#/$defs/" + ref.dropFirst("#/definitions/".count))
        } else {
          result[key] = value
        }
      case "$defs", "definitions":
        guard let definitions = value.objectValue else { throw unsupportedGuide("Expected a map of definitions.") }
        var projected = result["$defs"]?.objectValue ?? JSONObject()
        for (name, child) in definitions {
          projected[name] = try project(child)
        }
        result["$defs"] = .object(projected)
      case "properties":
        guard let properties = value.objectValue else { throw unsupportedGuide("Expected a map of properties.") }
        let order = node["x-order"]?.arrayValue?.compactMap(\.stringValue) ?? []
        var projected = JSONObject()
        for name in orderedKeys(for: properties, preferredOrder: order) {
          guard let property = properties[name] else { continue }
          let child = try project(property)
          if strict, !required.contains(name), let schema = child.objectValue {
            projected[name] = .object(makeNullable(schema))
          } else {
            projected[name] = child
          }
        }
        result[key] = .object(projected)
      case "additionalProperties":
        if strict, value.objectValue != nil {
          throw unsupportedGuide("Strict OpenAI schemas can't represent schema-valued additionalProperties.")
        }
        result[key] = try project(value)
      case "items":
        guard value.arrayValue == nil else { throw unsupportedGuide("Expected a single schema for items.") }
        result[key] = try project(value)
      case "prefixItems", "allOf", "anyOf", "oneOf":
        guard let branches = value.arrayValue else { throw unsupportedGuide("Expected an array for \(key).") }
        if strict, key == "prefixItems" || key == "allOf" {
          throw unsupportedGuide("Strict OpenAI schemas can't represent \(key).")
        }
        if encoding == .gemini {
          if key == "allOf" {
            throw unsupportedGuide("Gemini ignores allOf. Supply a schema without intersections.")
          }
          if key == "anyOf" || key == "oneOf", let type = node["type"], !type.isNull {
            throw unsupportedGuide("Gemini ignores unions alongside type. Use a standalone union.")
          }
        }
        // Moving bounds to text can make formerly exclusive branches overlap. Check oneOf locally.
        let wireKey = key == "oneOf" && (strict || !encoding.keepsAllConstraintKeywords) ? "anyOf" : key
        guard result[wireKey] == nil else {
          throw unsupportedGuide("Can't combine oneOf and anyOf in the same schema.")
        }
        result[wireKey] = .array(try branches.map(project))
      case "type", "title", "description", "required", "enum":
        result[key] = value
      default:
        if encoding.keepsAllConstraintKeywords || (encoding == .gemini && isGeminiConstraint(key, value: value)) {
          result[key] = value
        } else if let hint = constraintHint(forKeyword: key, value: value) {
          hints.append(hint)
        } else if !isAnnotation(key), !(key == "uniqueItems" && value == false) {
          throw unsupportedGuide("The schema contains a constraint that can't be expressed by this encoding.")
        }
      }
    }
    if ref != nil { return result }

    if strict, result["properties"]?.objectValue != nil || isObjectType(result["type"]) {
      let properties = result["properties"]?.objectValue ?? JSONObject()
      guard required.isSubset(of: properties.keys) else {
        throw unsupportedGuide("Strict OpenAI schemas must declare every required property.")
      }
      result["required"] = .array(properties.keys.map(JSONValue.string))
      result["additionalProperties"] = false
    }
    // FoundationModels emits a bare string const for @Guide(.constant) and enum discriminators.
    if let constant = node["const"] {
      if let values = node["enum"]?.arrayValue, !values.contains(where: { $0.isJSONSchemaEqual(to: constant) }) {
        throw unsupportedGuide("Schema const conflicts with enum.")
      }
      result["enum"] = .array([constant])
      if case .string = constant, result["type"] == nil, result["anyOf"] == nil {
        result["type"] = "string"
      }
    }
    if !hints.isEmpty {
      if let description = node["description"]?.stringValue, !description.isEmpty {
        hints.insert(description, at: 0)
      }
      result["description"] = .string(hints.joined(separator: " "))
    }
    return result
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
    if let values = schema["enum"]?.arrayValue, !values.contains(.null) {
      return false
    }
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

    let isCompositeOrRestricted = schema["$ref"] != nil || schema["anyOf"] != nil || schema["enum"] != nil
    if !isCompositeOrRestricted, case .string(let primitiveType) = schema["type"] {
      var updated = schema
      updated["type"] = .array([.string(primitiveType), .string("null")])
      return updated
    }

    if var existingAnyOf = schema["anyOf"]?.arrayValue, schema.count == 1 {
      existingAnyOf.append(.object(["type": .string("null")]))
      return JSONObject([("anyOf", .array(existingAnyOf))])
    }

    return ["anyOf": [.object(schema), ["type": "null"]]]
  }

  private static func isGeminiConstraint(_ key: String, value: JSONValue) -> Bool {
    switch key {
    case "minimum", "maximum", "minItems", "maxItems":
      true
    case "format":
      value == "date-time" || value == "date" || value == "time"
    default:
      false
    }
  }

  private static func isAnnotation(_ key: String) -> Bool {
    switch key {
    case "$comment", "default", "examples", "deprecated", "readOnly", "writeOnly": true
    default: key.hasPrefix("x-")
    }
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
    case .double(let v, let literal): literal ?? String(v)
    case .string(let s): s
    case .bool(let b): b ? "true" : "false"
    default: value.encodedString()
    }
  }
}
