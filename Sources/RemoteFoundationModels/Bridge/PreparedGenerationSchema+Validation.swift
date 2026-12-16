import Foundation
import FoundationModels

extension PreparedGenerationSchema {
  private struct GuideViolation: Sendable, Equatable, CustomStringConvertible {
    var path: String
    var reason: String

    var description: String {
      "\(path): \(reason)"
    }
  }

  private static let maxRefDepth = 64

  static func validateOutput(
    _ rawText: String,
    for encoding: Encoding,
    against rawSchema: JSONObject,
  ) throws(GeneratedContent.ParsingError) -> String {
    let finalJSON: String
    if encoding == .jsonObject {
      finalJSON = stripMarkdownCodeFence(rawText)
    } else {
      finalJSON = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    guard !finalJSON.isEmpty else {
      throw GeneratedContent.ParsingError(
        rawContent: rawText,
        debugDescription: "Structured output response was empty.",
      )
    }

    let parsedValue: JSONValue
    do {
      parsedValue = try JSONValue.parse(finalJSON)
    } catch {
      throw GeneratedContent.ParsingError(
        rawContent: finalJSON,
        underlyingError: error,
        debugDescription: "Failed to parse structured JSON output: \(error.localizedDescription)",
      )
    }

    var violations: [GuideViolation] = []
    validate(
      value: parsedValue,
      schema: rawSchema,
      root: rawSchema,
      path: "$",
      refDepth: 0,
      into: &violations,
    )

    if !violations.isEmpty {
      let summary = violations.map(\.description).joined(separator: "; ")
      throw GeneratedContent.ParsingError(
        rawContent: finalJSON,
        debugDescription: "Generated output violated schema constraints: \(summary)",
      )
    }

    return finalJSON
  }

  /// Strips a single outer Markdown code fence (such as ```json ... ```) for `json_object` schema encoding.
  private static func stripMarkdownCodeFence(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("```") else {
      return trimmed
    }
    let afterOpen = trimmed.dropFirst(3)
    guard let firstNewline = afterOpen.firstIndex(where: \.isNewline) else {
      return trimmed
    }
    var inner = afterOpen[afterOpen.index(after: firstNewline)...]
    if let closeRange = inner.range(of: "```", options: .backwards) {
      let trailing = inner[closeRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
      if trailing.isEmpty {
        inner = inner[..<closeRange.lowerBound]
      }
    }
    return inner.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func validate(
    value: JSONValue,
    schema: JSONObject,
    root: JSONObject,
    path: String,
    refDepth: Int,
    into violations: inout [GuideViolation],
  ) {
    if let ref = schema["$ref"]?.stringValue {
      guard refDepth < maxRefDepth else { return }
      if let resolved = resolveRef(ref, in: root) {
        validate(
          value: value,
          schema: resolved,
          root: root,
          path: path,
          refDepth: refDepth + 1,
          into: &violations,
        )
      }
      return
    }

    if let allOf = schema["allOf"]?.arrayValue {
      for branch in allOf {
        guard case .object(let branchObj) = branch else { continue }
        validate(
          value: value,
          schema: branchObj,
          root: root,
          path: path,
          refDepth: refDepth + 1,
          into: &violations,
        )
      }
    }

    if let anyOf = schema["anyOf"]?.arrayValue, !anyOf.isEmpty {
      let matched = anyOf.contains { branch in
        guard case .object(let branchObj) = branch else { return false }
        var branchViolations: [GuideViolation] = []
        validate(
          value: value,
          schema: branchObj,
          root: root,
          path: path,
          refDepth: refDepth + 1,
          into: &branchViolations,
        )
        return branchViolations.isEmpty
      }
      if !matched {
        violations.append(GuideViolation(path: path, reason: "Value did not satisfy any branch of anyOf."))
      }
    }

    if let oneOf = schema["oneOf"]?.arrayValue, !oneOf.isEmpty {
      var matchCount = 0
      for branch in oneOf {
        guard case .object(let branchObj) = branch else { continue }
        var branchViolations: [GuideViolation] = []
        validate(
          value: value,
          schema: branchObj,
          root: root,
          path: path,
          refDepth: refDepth + 1,
          into: &branchViolations,
        )
        if branchViolations.isEmpty {
          matchCount += 1
        }
      }
      if matchCount != 1 {
        violations.append(
          GuideViolation(path: path, reason: "Value must satisfy exactly one branch of oneOf (matched \(matchCount))."))
      }
    }

    if let expectedConst = schema["const"], !value.isJSONSchemaEqual(to: expectedConst) {
      violations.append(
        GuideViolation(
          path: path,
          reason: "Expected constant value \(expectedConst.encodedString()), got \(value.encodedString()).",
        ))
    }

    if let enumValues = schema["enum"]?.arrayValue,
      !enumValues.contains(where: { value.isJSONSchemaEqual(to: $0) })
    {
      let allowed = enumValues.map { $0.encodedString() }.joined(separator: ", ")
      violations.append(
        GuideViolation(
          path: path,
          reason: "Value \(value.encodedString()) is not in allowed enum [\(allowed)].",
        ))
    }

    if let typeNode = schema["type"], !matchesType(value, typeNode: typeNode) {
      violations.append(
        GuideViolation(
          path: path,
          reason: "Value \(value.encodedString()) does not match expected type \(typeNode.encodedString()).",
        ))
      return
    }

    switch value {
    case .integer, .double:
      if let numeric = value.doubleValue {
        validateNumber(numeric, schema: schema, path: path, into: &violations)
      }
    case .string(let str):
      validateString(str, schema: schema, path: path, into: &violations)
    case .array(let items):
      validateArray(items, schema: schema, root: root, path: path, refDepth: refDepth, into: &violations)
    case .object(let obj):
      validateObject(obj, schema: schema, root: root, path: path, refDepth: refDepth, into: &violations)
    case .null, .bool:
      break
    }
  }

  private static func matchesType(_ value: JSONValue, typeNode: JSONValue) -> Bool {
    let allowedTypes: [String]
    switch typeNode {
    case .string(let single):
      allowedTypes = [single]
    case .array(let list):
      allowedTypes = list.compactMap(\.stringValue)
    default:
      return true
    }
    return allowedTypes.contains { typeName in
      switch typeName {
      case "null": value.isNull
      case "boolean": value.boolValue != nil
      case "integer": value.int64Value != nil
      case "number": value.doubleValue != nil
      case "string": value.stringValue != nil
      case "array": value.arrayValue != nil
      case "object": value.objectValue != nil
      default: true
      }
    }
  }

  private static func validateNumber(
    _ value: Double,
    schema: JSONObject,
    path: String,
    into violations: inout [GuideViolation],
  ) {
    if let min = schema["minimum"]?.doubleValue, value < min {
      violations.append(GuideViolation(path: path, reason: "Value \(value) is less than minimum \(min)."))
    }
    if let max = schema["maximum"]?.doubleValue, value > max {
      violations.append(GuideViolation(path: path, reason: "Value \(value) exceeds maximum \(max)."))
    }
    if let exMin = schema["exclusiveMinimum"]?.doubleValue, value <= exMin {
      violations.append(GuideViolation(path: path, reason: "Value \(value) must be greater than \(exMin)."))
    }
    if let exMax = schema["exclusiveMaximum"]?.doubleValue, value >= exMax {
      violations.append(GuideViolation(path: path, reason: "Value \(value) must be less than \(exMax)."))
    }
    if let divisor = schema["multipleOf"]?.doubleValue, divisor > 0 {
      let quotient = value / divisor
      if abs(quotient - quotient.rounded()) > 1e-9 {
        violations.append(GuideViolation(path: path, reason: "Value \(value) is not a multiple of \(divisor)."))
      }
    }
  }

  private static func validateString(
    _ value: String,
    schema: JSONObject,
    path: String,
    into violations: inout [GuideViolation],
  ) {
    let scalarCount = value.unicodeScalars.count
    if let minLen = schema["minLength"]?.intValue, scalarCount < minLen {
      violations.append(
        GuideViolation(path: path, reason: "String length \(scalarCount) is less than minLength \(minLen)."))
    }
    if let maxLen = schema["maxLength"]?.intValue, scalarCount > maxLen {
      violations.append(
        GuideViolation(path: path, reason: "String length \(scalarCount) exceeds maxLength \(maxLen)."))
    }
    if let pattern = schema["pattern"]?.stringValue {
      do {
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        if regex.firstMatch(in: value, range: range) == nil {
          violations.append(
            GuideViolation(path: path, reason: "String '\(value)' does not match pattern '\(pattern)'."))
        }
      } catch {
        violations.append(
          GuideViolation(path: path, reason: "Invalid regex pattern '\(pattern)': \(error.localizedDescription)"))
      }
    }
  }

  private static func validateArray(
    _ items: [JSONValue],
    schema: JSONObject,
    root: JSONObject,
    path: String,
    refDepth: Int,
    into violations: inout [GuideViolation],
  ) {
    if let minItems = schema["minItems"]?.intValue, items.count < minItems {
      violations.append(
        GuideViolation(path: path, reason: "Array count \(items.count) is less than minItems \(minItems)."))
    }
    if let maxItems = schema["maxItems"]?.intValue, items.count > maxItems {
      violations.append(
        GuideViolation(path: path, reason: "Array count \(items.count) exceeds maxItems \(maxItems)."))
    }
    if schema["uniqueItems"]?.boolValue == true {
      for i in 0..<items.count {
        for j in (i + 1)..<items.count where items[i].isJSONSchemaEqual(to: items[j]) {
          violations.append(GuideViolation(path: "\(path)[\(j)]", reason: "Duplicate item violates uniqueItems."))
          break
        }
      }
    }
    if let itemSchema = schema["items"]?.objectValue {
      for (idx, item) in items.enumerated() {
        validate(
          value: item,
          schema: itemSchema,
          root: root,
          path: "\(path)[\(idx)]",
          refDepth: refDepth,
          into: &violations,
        )
      }
    }
  }

  private static func validateObject(
    _ object: JSONObject,
    schema: JSONObject,
    root: JSONObject,
    path: String,
    refDepth: Int,
    into violations: inout [GuideViolation],
  ) {
    let requiredList = schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
    let requiredKeys = Set(requiredList)
    for req in requiredList where object[req] == nil {
      violations.append(GuideViolation(path: "\(path).\(req)", reason: "Missing required property '\(req)'."))
    }

    let properties = schema["properties"]?.objectValue ?? JSONObject()
    for (propName, propSchemaVal) in properties {
      guard let propVal = object[propName] else { continue }
      // Treat explicit null on a non-required property in raw schemas as absent.
      if propVal.isNull && !requiredKeys.contains(propName) {
        continue
      }
      if case .object(let propSchema) = propSchemaVal {
        validate(
          value: propVal,
          schema: propSchema,
          root: root,
          path: "\(path).\(propName)",
          refDepth: refDepth,
          into: &violations,
        )
      }
    }

    if schema["additionalProperties"]?.boolValue == false {
      for (key, _) in object where properties[key] == nil {
        violations.append(
          GuideViolation(path: "\(path).\(key)", reason: "Additional property '\(key)' is not allowed."))
      }
    } else if let addPropsSchema = schema["additionalProperties"]?.objectValue {
      for (key, propVal) in object where properties[key] == nil {
        validate(
          value: propVal,
          schema: addPropsSchema,
          root: root,
          path: "\(path).\(key)",
          refDepth: refDepth,
          into: &violations,
        )
      }
    }
  }

  private static func resolveRef(_ ref: String, in root: JSONObject) -> JSONObject? {
    guard ref.hasPrefix("#/") else { return nil }
    let pointerParts = ref.dropFirst(2).split(separator: "/").map { part in
      String(part)
        .replacingOccurrences(of: "~1", with: "/")
        .replacingOccurrences(of: "~0", with: "~")
    }
    var current: JSONValue = .object(root)
    for segment in pointerParts {
      guard let next = current[segment] else { return nil }
      current = next
    }
    return current.objectValue
  }
}
