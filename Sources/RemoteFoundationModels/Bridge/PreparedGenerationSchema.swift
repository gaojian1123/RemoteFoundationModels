import Foundation
import FoundationModels

/// Immutable, lock-free prepared representation of a JSON Schema or `FoundationModels.GenerationSchema`.
///
/// Encodes and parses a `GenerationSchema` once at construction time, keeping the original schema
/// private for client-side validation and preparing the selected wire schema before authentication.
struct PreparedGenerationSchema: Sendable, Equatable {
  enum Encoding: Sendable, Equatable {
    case openAI(OpenAIJSONSchemaOptions = .default)
    case jsonObject
    case gemini

    var requiresStrictObjects: Bool {
      if case .openAI(let options) = self { return options.strict }
      return false
    }

    var keepsAllConstraintKeywords: Bool {
      switch self {
      case .openAI(let options): options.constraintEncoding == .keywords
      case .jsonObject: true
      case .gemini: false
      }
    }
  }

  enum WireFormat: Sendable, Equatable {
    case jsonSchema(name: String, schema: JSONObject, strict: Bool)
    case jsonObject(promptInstruction: String)
  }

  struct ValidationContext: Sendable, Equatable {
    let schema: JSONObject
    let forGeneratedContent: Bool
  }

  private let validation: ValidationContext
  private let encoding: Encoding
  let sanitizedName: String
  let wireSchema: JSONObject

  /// Encodes a `FoundationModels.GenerationSchema` once and prepares it for wire transmission and validation.
  init(_ schema: GenerationSchema, encoding: Encoding = .openAI()) throws {
    let raw = try JSONObject.parse(JSONEncoder().encode(schema))
    try self.init(validation: .init(schema: raw, forGeneratedContent: true), name: schema.name, encoding: encoding)
  }

  /// Prepares a raw JSON schema without the numeric limits of `GeneratedContent`.
  init(rawJSONObject: JSONObject, name: String = "structured_output", encoding: Encoding = .openAI()) throws {
    let validation = ValidationContext(schema: rawJSONObject, forGeneratedContent: false)
    try self.init(validation: validation, name: name, encoding: encoding)
  }

  private init(validation: ValidationContext, name: String, encoding: Encoding) throws {
    self.validation = validation
    self.encoding = encoding
    self.sanitizedName = Self.sanitizeSchemaName(name)
    self.wireSchema = try Self.normalizeNode(validation.schema, for: encoding)
  }

  var wireFormat: WireFormat {
    if case .jsonObject = encoding {
      return .jsonObject(
        promptInstruction:
          "Respond with a single valid JSON object matching this schema:\n\(wireSchema.encodedString())"
      )
    }
    return .jsonSchema(name: sanitizedName, schema: wireSchema, strict: encoding.requiresStrictObjects)
  }

  /// Cleans, parses, and validates the response against the original schema.
  @discardableResult
  func validateOutput(_ rawText: String) throws(GeneratedContent.ParsingError) -> String {
    try Self.validateOutput(rawText, for: encoding, against: validation)
  }

  static func unsupportedGuide(_ reason: String) -> LanguageModelError {
    .unsupportedGenerationGuide(.init(schemaName: nil, debugDescription: reason))
  }
}

/// Prepared structured output and tool parameter schemas for a single generation turn.
struct PreparedTurnSchemas: Sendable, Equatable {
  enum Target {
    case openAI(output: OpenAIStructuredOutput, toolSchema: OpenAIJSONSchemaOptions)
    case gemini
  }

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

  init(
    schema: GenerationSchema?,
    tools: [Transcript.ToolDefinition],
    target: Target,
  ) throws {
    let outputEncoding: PreparedGenerationSchema.Encoding
    let toolEncoding: PreparedGenerationSchema.Encoding
    switch target {
    case .openAI(let output, let toolSchema):
      switch output {
      case .jsonSchema(let schema):
        outputEncoding = .openAI(schema)
      case .jsonObject:
        outputEncoding = .jsonObject
      }
      toolEncoding = .openAI(toolSchema)
    case .gemini:
      outputEncoding = .gemini
      toolEncoding = .gemini
    }

    let preparedOutput = try schema.map { try PreparedGenerationSchema($0, encoding: outputEncoding) }
    if outputEncoding.requiresStrictObjects, preparedOutput?.wireSchema["anyOf"]?.arrayValue != nil {
      throw PreparedGenerationSchema.unsupportedGuide(
        "OpenAI structured outputs can't use a root anyOf. Nest the union in an object property."
      )
    }
    let preparedTools = try tools.map { tool in
      let parameters = try PreparedGenerationSchema(tool.parameters, encoding: toolEncoding)
      guard parameters.wireSchema["type"] == "object", parameters.wireSchema["anyOf"]?.arrayValue == nil else {
        throw PreparedGenerationSchema.unsupportedGuide(
          "Function parameters require an object root. Nest unions in an object property."
        )
      }
      return Tool(name: tool.name, description: tool.description, parameters: parameters)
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
    try toolSchema.validateOutput(arguments)
  }
}
