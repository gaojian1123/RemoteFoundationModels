import Foundation
package import FoundationModels
package import RemoteFoundationModelsWire

/// Bridges Apple `FoundationModels.GenerationSchema` to deterministic wire JSON Schema
/// normalization, `portableSchema` fallback, and client-side `GuideViolations` checking.
package enum GenerationSchemaBridge {
    package static func encodeToJSONObject(_ schema: GenerationSchema) throws -> JSONObject {
        let data = try JSONEncoder().encode(schema)
        return try JSONObject.parse(data)
    }

    package static func normalizedJSONObject(_ schema: GenerationSchema) throws -> JSONObject {
        let raw = try encodeToJSONObject(schema)
        return SchemaNormalizer.normalize(raw)
    }

    package static func portableJSONObject(_ schema: GenerationSchema) throws -> JSONObject {
        let raw = try encodeToJSONObject(schema)
        return SchemaNormalizer.portableSchema(from: raw)
    }

    package static func validate(jsonString: String, against schema: GenerationSchema) throws {
        let rawSchema = try encodeToJSONObject(schema)
        let violations: [GuideViolation]
        do {
            violations = try GuideViolations.check(jsonString: jsonString, against: rawSchema)
        } catch {
            throw GeneratedContent.ParsingError(
                rawContent: jsonString,
                underlyingError: error,
                debugDescription: "Failed to parse structured JSON output: \(error.localizedDescription)"
            )
        }
        if !violations.isEmpty {
            let summary = violations.map(\.description).joined(separator: "; ")
            throw GeneratedContent.ParsingError(
                rawContent: jsonString,
                debugDescription: "Generated output violated schema constraints: \(summary)"
            )
        }
    }
}
