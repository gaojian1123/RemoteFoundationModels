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

  /// Follow only aliases of the root; references inside an object may legitimately be recursive.
  static func resolvedRoot(in schema: JSONObject) throws -> JSONObject {
    var root = schema
    var visited: Set<String> = []
    while let ref = root["$ref"]?.stringValue {
      guard visited.insert(ref).inserted else {
        throw Self.unsupportedGuide("The schema has a circular root reference.")
      }
      guard visited.count <= Self.maxRefDepth else {
        throw Self.unsupportedGuide("Root references exceed the schema validation depth limit.")
      }
      guard let target = resolveRef(ref, in: schema) else {
        throw Self.unsupportedGuide("The root reference must point to a local schema.")
      }
      root = target
    }
    return root
  }

  static func validateOutput(
    _ rawText: String,
    strippingCodeFence: Bool = false,
    against root: ValidationContext,
  ) throws(GeneratedContent.ParsingError) -> String {
    let finalJSON: String
    if strippingCodeFence {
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
      schema: root.schema,
      root: root,
      path: "$",
      refDepth: 0,
      into: &violations,
    )

    if !violations.isEmpty {
      let summary = EndpointURLResolver.redactingURLs(in: violations.map(\.description).joined(separator: "; "))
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
    root: ValidationContext,
    path: String,
    refDepth: Int,
    into violations: inout [GuideViolation],
  ) {
    if let ref = schema["$ref"]?.stringValue {
      guard refDepth < maxRefDepth else { return }
      if let resolved = resolveRef(ref, in: root.schema) {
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
          reason: "Expected constant value \(expectedConst.encodedString()).",
        ))
    }

    if let enumValues = schema["enum"]?.arrayValue,
      !enumValues.contains(where: { value.isJSONSchemaEqual(to: $0) })
    {
      let allowed = enumValues.map { $0.encodedString() }.joined(separator: ", ")
      violations.append(
        GuideViolation(
          path: path,
          reason: "Value is not in allowed enum [\(allowed)].",
        ))
    }

    if let typeNode = schema["type"],
      let reason = typeViolation(value, typeNode: typeNode, forGeneratedContent: root.source == .generationSchema)
    {
      violations.append(GuideViolation(path: path, reason: reason))
      return
    }

    switch value {
    case .integer, .double:
      validateNumber(value, schema: schema, path: path, into: &violations)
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

  private static func typeViolation(_ value: JSONValue, typeNode: JSONValue, forGeneratedContent: Bool) -> String? {
    let allowedTypes: [String]
    switch typeNode {
    case .string(let single):
      allowedTypes = [single]
    case .array(let list):
      allowedTypes = list.compactMap(\.stringValue)
    default:
      return nil
    }
    let matches = allowedTypes.contains { typeName in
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
    guard matches else { return "Value does not match expected type \(typeNode.encodedString())." }
    // GeneratedContent stores every number as Double, even for an Int property.
    if forGeneratedContent, allowedTypes.contains("integer"), !allowedTypes.contains("number"),
      let integer = value.int64Value, Double(exactly: integer) == nil
    {
      return "Integer cannot be represented exactly by GeneratedContent."
    }
    return nil
  }

  private static func validateNumber(
    _ value: JSONValue,
    schema: JSONObject,
    path: String,
    into violations: inout [GuideViolation],
  ) {
    if let min = schema["minimum"], compareNumeric(value, min) == .orderedAscending {
      violations.append(
        GuideViolation(
          path: path,
          reason: "Value \(value.encodedString()) is less than minimum \(min.encodedString()).",
        ))
    }
    if let max = schema["maximum"], compareNumeric(value, max) == .orderedDescending {
      violations.append(
        GuideViolation(
          path: path,
          reason: "Value \(value.encodedString()) exceeds maximum \(max.encodedString()).",
        ))
    }
    if let exMin = schema["exclusiveMinimum"],
      let cmp = compareNumeric(value, exMin),
      cmp != .orderedDescending
    {
      violations.append(
        GuideViolation(
          path: path,
          reason: "Value \(value.encodedString()) must be greater than \(exMin.encodedString()).",
        ))
    }
    if let exMax = schema["exclusiveMaximum"],
      let cmp = compareNumeric(value, exMax),
      cmp != .orderedAscending
    {
      violations.append(
        GuideViolation(
          path: path,
          reason: "Value \(value.encodedString()) must be less than \(exMax.encodedString()).",
        ))
    }
    if let divisorValue = schema["multipleOf"] {
      if case .integer(let intVal) = value, case .integer(let intDivisor) = divisorValue, intDivisor > 0 {
        if intVal % intDivisor != 0 {
          violations.append(
            GuideViolation(path: path, reason: "Value \(intVal) is not a multiple of \(intDivisor)."))
        }
      } else if let numeric = value.doubleValue, let divisor = divisorValue.doubleValue, divisor > 0 {
        let quotient = numeric / divisor
        if abs(quotient - quotient.rounded()) > 1e-9 {
          violations.append(
            GuideViolation(
              path: path,
              reason: "Value \(value.encodedString()) is not a multiple of \(divisorValue.encodedString()).",
            ))
        }
      }
    }
  }

  /// Compares two numeric `JSONValue`s without losing `Int64` precision above `2^53`.
  private static func compareNumeric(_ lhs: JSONValue, _ rhs: JSONValue) -> ComparisonResult? {
    switch (lhs, rhs) {
    case (.integer(let a), .integer(let b)):
      if a < b { return .orderedAscending }
      if a > b { return .orderedDescending }
      return .orderedSame
    case (.integer(let a), .double(let b, _)):
      return compareInt64AndDouble(a, b)
    case (.double(let a, _), .integer(let b)):
      switch compareInt64AndDouble(b, a) {
      case .orderedAscending: return .orderedDescending
      case .orderedDescending: return .orderedAscending
      case .orderedSame: return .orderedSame
      case nil: return nil
      }
    case (.double(let a, _), .double(let b, _)):
      guard !a.isNaN, !b.isNaN else { return nil }
      if a < b { return .orderedAscending }
      if a > b { return .orderedDescending }
      return .orderedSame
    default:
      return nil
    }
  }

  private static func compareInt64AndDouble(_ lhs: Int64, _ rhs: Double) -> ComparisonResult? {
    guard !rhs.isNaN else { return nil }
    // Both -2^63 and +2^63 are exact in IEEE 754 Double; Int64 covers [-2^63, 2^63 - 1].
    if rhs < -9_223_372_036_854_775_808.0 { return .orderedDescending }
    if rhs >= 9_223_372_036_854_775_808.0 { return .orderedAscending }
    let floored = rhs.rounded(.down)
    let intFloor = Int64(floored)
    if lhs < intFloor { return .orderedAscending }
    if lhs > intFloor { return .orderedDescending }
    return floored < rhs ? .orderedAscending : .orderedSame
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
            GuideViolation(path: path, reason: "String does not match pattern '\(pattern)'."))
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
    root: ValidationContext,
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
    let prefix = schema["prefixItems"]?.arrayValue ?? []
    let rest = schema["items"]
    guard !prefix.isEmpty || rest?.isNull == false else { return }
    for (idx, item) in items.enumerated() {
      let constraint = idx < prefix.count ? prefix[idx] : rest
      if constraint == .bool(false) {
        violations.append(GuideViolation(path: "\(path)[\(idx)]", reason: "Array item is not allowed."))
        break
      }
      guard let itemSchema = constraint?.objectValue else { continue }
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

  private static func validateObject(
    _ object: JSONObject,
    schema: JSONObject,
    root: ValidationContext,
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
      // Swift optionals accept null as absence. JSON Schema checks any value that is present.
      if root.source != .wireSchema, propVal.isNull, !requiredKeys.contains(propName) {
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

    // Foundation Models closes objects for generation, but @Generable decodes only declared fields.
    if root.source != .generationSchema, schema["additionalProperties"]?.boolValue == false {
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
    if ref == "#" { return root }
    guard ref.hasPrefix("#/") else { return nil }
    let pointerParts = ref.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false).map { part in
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
