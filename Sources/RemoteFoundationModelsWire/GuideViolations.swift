import Foundation

/// Single constraint violation discovered during client-side `@Guide` / JSON Schema validation.
package struct GuideViolation: Sendable, Equatable, CustomStringConvertible {
    package var path: String
    package var reason: String

    package init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }

    package var description: String {
        "\(path): \(reason)"
    }
}

/// Client-side JSON Schema / `@Guide` validator enforcing constraints even when a remote provider
/// falls back to `portableSchema` or ignores schema bounds.
package enum GuideViolations {
    package static let maxRefDepth = 64

    package static func check(jsonString: String, against schema: JSONObject) throws -> [GuideViolation] {
        let value = try JSONValue.parse(jsonString)
        return check(value: value, against: schema)
    }

    package static func check(value: JSONValue, against schema: JSONObject) -> [GuideViolation] {
        var violations: [GuideViolation] = []
        validate(
            value: value,
            schema: schema,
            root: schema,
            path: "$",
            refDepth: 0,
            into: &violations
        )
        return violations
    }

    private static func validate(
        value: JSONValue,
        schema: JSONObject,
        root: JSONObject,
        path: String,
        refDepth: Int,
        into violations: inout [GuideViolation]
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
                    into: &violations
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
                    into: &violations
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
                    into: &branchViolations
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
                    into: &branchViolations
                )
                if branchViolations.isEmpty {
                    matchCount += 1
                }
            }
            if matchCount != 1 {
                violations.append(GuideViolation(path: path, reason: "Value must satisfy exactly one branch of oneOf (matched \(matchCount))."))
            }
        }

        if let expectedConst = schema["const"] {
            if !value.isJSONSchemaEqual(to: expectedConst) {
                violations.append(GuideViolation(
                    path: path,
                    reason: "Expected constant value \(expectedConst.encodedString()), got \(value.encodedString())."
                ))
            }
        }

        if let enumValues = schema["enum"]?.arrayValue {
            if !enumValues.contains(where: { value.isJSONSchemaEqual(to: $0) }) {
                let allowed = enumValues.map { $0.encodedString() }.joined(separator: ", ")
                violations.append(GuideViolation(
                    path: path,
                    reason: "Value \(value.encodedString()) is not in allowed enum [\(allowed)]."
                ))
            }
        }

        if let typeNode = schema["type"] {
            if !matchesType(value, typeNode: typeNode) {
                violations.append(GuideViolation(
                    path: path,
                    reason: "Value \(value.encodedString()) does not match expected type \(typeNode.encodedString())."
                ))
                return
            }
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
            case "null":
                return value.isNull
            case "boolean":
                return value.boolValue != nil
            case "integer":
                return value.int64Value != nil
            case "number":
                return value.doubleValue != nil
            case "string":
                return value.stringValue != nil
            case "array":
                return value.arrayValue != nil
            case "object":
                return value.objectValue != nil
            default:
                return true
            }
        }
    }

    private static func validateNumber(
        _ value: Double,
        schema: JSONObject,
        path: String,
        into violations: inout [GuideViolation]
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
        into violations: inout [GuideViolation]
    ) {
        let scalarCount = value.unicodeScalars.count
        if let minLen = schema["minLength"]?.intValue, scalarCount < minLen {
            violations.append(GuideViolation(path: path, reason: "String length \(scalarCount) is less than minLength \(minLen)."))
        }
        if let maxLen = schema["maxLength"]?.intValue, scalarCount > maxLen {
            violations.append(GuideViolation(path: path, reason: "String length \(scalarCount) exceeds maxLength \(maxLen)."))
        }
        if let pattern = schema["pattern"]?.stringValue {
            do {
                let regex = try NSRegularExpression(pattern: pattern)
                let range = NSRange(value.startIndex..<value.endIndex, in: value)
                if regex.firstMatch(in: value, range: range) == nil {
                    violations.append(GuideViolation(path: path, reason: "String '\(value)' does not match pattern '\(pattern)'."))
                }
            } catch {
                violations.append(GuideViolation(path: path, reason: "Invalid regex pattern '\(pattern)': \(error.localizedDescription)"))
            }
        }
    }

    private static func validateArray(
        _ items: [JSONValue],
        schema: JSONObject,
        root: JSONObject,
        path: String,
        refDepth: Int,
        into violations: inout [GuideViolation]
    ) {
        if let minItems = schema["minItems"]?.intValue, items.count < minItems {
            violations.append(GuideViolation(path: path, reason: "Array count \(items.count) is less than minItems \(minItems)."))
        }
        if let maxItems = schema["maxItems"]?.intValue, items.count > maxItems {
            violations.append(GuideViolation(path: path, reason: "Array count \(items.count) exceeds maxItems \(maxItems)."))
        }
        if schema["uniqueItems"]?.boolValue == true {
            for i in 0..<items.count {
                for j in (i + 1)..<items.count {
                    if items[i].isJSONSchemaEqual(to: items[j]) {
                        violations.append(GuideViolation(path: "\(path)[\(j)]", reason: "Duplicate item violates uniqueItems."))
                        break
                    }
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
                    into: &violations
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
        into violations: inout [GuideViolation]
    ) {
        let requiredKeys = Set(schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        for req in schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] {
            if object[req] == nil {
                violations.append(GuideViolation(path: "\(path).\(req)", reason: "Missing required property '\(req)'."))
            }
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
                    into: &violations
                )
            }
        }

        if schema["additionalProperties"]?.boolValue == false {
            for (key, _) in object where properties[key] == nil {
                violations.append(GuideViolation(path: "\(path).\(key)", reason: "Additional property '\(key)' is not allowed."))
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
