import Foundation
import FoundationModels

/// Immutable, lock-free prepared representation of a JSON Schema or `FoundationModels.GenerationSchema`.
///
/// Encodes and parses a `GenerationSchema` once at construction time, keeping the original `rawSchema`
/// private for full client-side `@Guide` / JSON Schema validation while eagerly precomputing the
/// sanitized schema name and strict normalized wire schema.
struct PreparedGenerationSchema: Sendable, Equatable {
  /// Structured-output degradation tier for remote providers.
  enum Tier: Sendable, Equatable {
    case strict
    case portable
    case jsonObject
  }

  /// Provider-ready wire format derived for a specific `Tier`.
  enum WireFormat: Sendable, Equatable {
    case jsonSchema(name: String, schema: JSONObject)
    case jsonObject(schema: JSONObject, promptInstruction: String)

    var schema: JSONObject {
      switch self {
      case .jsonSchema(_, let schema), .jsonObject(let schema, _):
        schema
      }
    }
  }

  /// Three-way HTTP 400 structured-output rejection classification.
  enum Rejection: Sendable, Equatable {
    case constraintUnsupported
    case wholeFormatUnsupported
    case unrelated
  }

  private let rawSchema: JSONObject
  let sanitizedName: String
  let strictSchema: JSONObject

  /// 13-keyword portable schema derived on demand from `strictSchema`, folding unsupported
  /// validation constraints into natural-language English hints inside `description`.
  var portableSchema: JSONObject {
    Self.makePortableNode(strictSchema)
  }

  /// Encodes a `FoundationModels.GenerationSchema` once and prepares it for wire transmission and validation.
  init(_ schema: GenerationSchema) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(schema)
    let raw = try JSONObject.parse(data)
    self.init(rawJSONObject: raw, name: schema.name)
  }

  /// Prepares a raw JSON Schema object directly without throwing.
  init(rawJSONObject: JSONObject, name: String = "structured_output") {
    self.rawSchema = rawJSONObject
    self.sanitizedName = Self.sanitizeSchemaName(name)
    self.strictSchema = Self.normalizeNode(rawJSONObject)
  }

  /// Produces the wire payload format for `tier`.
  func wireFormat(for tier: Tier = .strict) -> WireFormat {
    switch tier {
    case .strict:
      .jsonSchema(name: sanitizedName, schema: strictSchema)
    case .portable:
      .jsonSchema(name: sanitizedName, schema: portableSchema)
    case .jsonObject:
      makeJSONObjectWireFormat()
    }
  }

  /// Cleans (unwrapping an outer Markdown fence in `.jsonObject` tier), parses, and validates `rawText`
  /// against the original un-downgraded `rawSchema`.
  @discardableResult
  func validateOutput(
    _ rawText: String,
    for tier: Tier = .strict,
  ) throws(GeneratedContent.ParsingError) -> String {
    try Self.validateOutput(rawText, for: tier, against: rawSchema)
  }

  private func makeJSONObjectWireFormat() -> WireFormat {
    let portable = portableSchema
    let promptInstruction =
      "Respond with a single valid JSON object matching this schema:\n\(portable.encodedString())"
    return .jsonObject(schema: portable, promptInstruction: promptInstruction)
  }
}

/// Prepared structured output and tool parameter schemas for a single generation turn.
struct PreparedTurnSchemas: Sendable, Equatable {
  /// Prepared schema bundle for one enabled tool definition.
  struct Tool: Sendable, Equatable {
    let name: String
    let description: String
    let parameters: PreparedGenerationSchema
  }

  let output: PreparedGenerationSchema?
  let tools: [Tool]

  var hasTools: Bool { !tools.isEmpty }

  init(output: PreparedGenerationSchema? = nil, tools: [Tool] = []) {
    self.output = output
    self.tools = tools
  }

  init(schema: GenerationSchema?, tools: [Transcript.ToolDefinition]) throws {
    let preparedOutput = try schema.map { try PreparedGenerationSchema($0) }
    let preparedTools = try tools.map { tool in
      Tool(
        name: tool.name,
        description: tool.description,
        parameters: try PreparedGenerationSchema(tool.parameters),
      )
    }
    self.init(output: preparedOutput, tools: preparedTools)
  }

  init(for request: LanguageModelExecutorGenerationRequest) throws {
    let effectiveTools: [Transcript.ToolDefinition] =
      request.generationOptions.toolCallingMode == .disallowed
      ? []
      : request.enabledToolDefinitions
    try self.init(schema: request.schema, tools: effectiveTools)
  }
}
