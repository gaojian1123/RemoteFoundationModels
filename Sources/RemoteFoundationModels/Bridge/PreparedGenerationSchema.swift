import Foundation
import FoundationModels

/// Immutable, lock-free prepared representation of a JSON Schema or `FoundationModels.GenerationSchema`.
///
/// Encodes and parses a `GenerationSchema` once at construction time, keeping the original schema
/// private for full client-side `@Guide` / JSON Schema validation while eagerly precomputing the
/// sanitized schema name and strict normalized wire schema.
struct PreparedGenerationSchema: Sendable, Equatable {
  /// Wire schema encoding strategy for remote providers.
  enum Encoding: Sendable, Equatable {
    case strict
    case portable
    case jsonObject
  }

  /// Provider-ready wire format derived for a specific `Encoding`.
  enum WireFormat: Sendable, Equatable {
    case jsonSchema(name: String, schema: JSONObject)
    case jsonObject(promptInstruction: String)
  }

  struct ValidationContext: Sendable, Equatable {
    let schema: JSONObject
    let forGeneratedContent: Bool
  }

  private let validation: ValidationContext
  let sanitizedName: String
  let strictSchema: JSONObject

  /// 13-keyword portable schema derived on demand from `strictSchema`, folding unsupported
  /// validation constraints into natural-language English hints inside `description`.
  var portableSchema: JSONObject {
    Self.makePortableNode(strictSchema)
  }

  /// Encodes a `FoundationModels.GenerationSchema` once and prepares it for wire transmission and validation.
  init(_ schema: GenerationSchema) throws {
    let raw = try JSONObject.parse(JSONEncoder().encode(schema))
    self.init(validation: .init(schema: raw, forGeneratedContent: true), name: schema.name)
  }

  /// Prepares a raw JSON schema without the numeric limits of `GeneratedContent`.
  init(rawJSONObject: JSONObject, name: String = "structured_output") {
    self.init(validation: .init(schema: rawJSONObject, forGeneratedContent: false), name: name)
  }

  private init(validation: ValidationContext, name: String) {
    self.validation = validation
    self.sanitizedName = Self.sanitizeSchemaName(name)
    self.strictSchema = Self.normalizeRoot(validation.schema)
  }

  /// Returns the wire JSON Schema object for `encoding` without building prompt instructions.
  func wireSchema(for encoding: Encoding = .strict) -> JSONObject {
    switch encoding {
    case .strict:
      strictSchema
    case .portable, .jsonObject:
      portableSchema
    }
  }

  /// Produces the wire payload format for `encoding`.
  func wireFormat(for encoding: Encoding = .strict) -> WireFormat {
    switch encoding {
    case .strict:
      .jsonSchema(name: sanitizedName, schema: strictSchema)
    case .portable:
      .jsonSchema(name: sanitizedName, schema: portableSchema)
    case .jsonObject:
      makeJSONObjectWireFormat()
    }
  }

  /// Cleans (unwrapping an outer Markdown fence in `.jsonObject` encoding), parses, and validates `rawText`
  /// against the original schema.
  @discardableResult
  func validateOutput(
    _ rawText: String,
    for encoding: Encoding = .strict,
  ) throws(GeneratedContent.ParsingError) -> String {
    try Self.validateOutput(rawText, for: encoding, against: validation)
  }

  private func makeJSONObjectWireFormat() -> WireFormat {
    let promptInstruction =
      "Respond with a single valid JSON object matching this schema:\n\(portableSchema.encodedString())"
    return .jsonObject(promptInstruction: promptInstruction)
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
  private let toolSchemasByName: [String: PreparedGenerationSchema]

  var hasTools: Bool { !tools.isEmpty }

  init(output: PreparedGenerationSchema? = nil, tools: [Tool] = []) {
    self.output = output
    self.tools = tools
    self.toolSchemasByName = Dictionary(
      tools.map { ($0.name, $0.parameters) },
      uniquingKeysWith: { first, _ in first },
    )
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

  /// Accepts only tools enabled for this turn, with arguments valid under their original schema.
  func validateToolArguments(
    _ arguments: String,
    forToolNamed toolName: String,
  ) throws(GeneratedContent.ParsingError) {
    guard let toolSchema = toolSchemasByName[toolName] else {
      throw GeneratedContent.ParsingError(
        rawContent: arguments,
        debugDescription: "The requested tool is not enabled for this turn.",
      )
    }
    try toolSchema.validateOutput(arguments, for: .strict)
  }
}
