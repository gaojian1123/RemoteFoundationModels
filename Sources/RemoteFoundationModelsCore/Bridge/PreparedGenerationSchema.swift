import Foundation
package import FoundationModels

/// Immutable, lock-free prepared representation of a JSON Schema or `FoundationModels.GenerationSchema`.
///
/// Encodes and parses a `GenerationSchema` once at construction time, keeping the original schema
/// private for client-side validation and preparing the selected wire schema before authentication.
package struct PreparedGenerationSchema: Sendable, Equatable {
  package enum ConstraintEncoding: Sendable, Equatable {
    case keywords
    case descriptionHints
  }

  package enum Encoding: Sendable, Equatable {
    case jsonSchema(strict: Bool = true, constraintEncoding: ConstraintEncoding = .keywords)
    case jsonObject
    case gemini

    package var requiresStrictObjects: Bool {
      if case .jsonSchema(let strict, _) = self { return strict }
      return false
    }

    package var keepsAllConstraintKeywords: Bool {
      switch self {
      case .jsonSchema(_, let constraintEncoding): constraintEncoding == .keywords
      case .jsonObject: true
      case .gemini: false
      }
    }
  }

  package enum WireFormat: Sendable, Equatable {
    case jsonSchema(name: String, schema: JSONObject, strict: Bool)
    case jsonObject(promptInstruction: String)
  }

  struct ValidationContext: Sendable, Equatable {
    enum Source: Sendable, Equatable {
      case generationSchema
      case rawGuide
      case wireSchema
    }

    let schema: JSONObject
    let source: Source
  }

  private let validation: ValidationContext
  fileprivate let encoding: Encoding
  package let sanitizedName: String
  package private(set) var wireSchema: JSONObject
  package private(set) var usesEnvelope = false

  /// Encodes a `FoundationModels.GenerationSchema` once and prepares it for wire transmission and validation.
  package init(_ schema: GenerationSchema, encoding: Encoding = .jsonSchema()) throws {
    let raw = try JSONObject.parse(JSONEncoder().encode(schema))
    try self.init(validation: .init(schema: raw, source: .generationSchema), name: schema.name, encoding: encoding)
  }

  /// Prepares a raw JSON schema without the numeric limits of `GeneratedContent`.
  package init(rawJSONObject: JSONObject, name: String = "structured_output", encoding: Encoding = .jsonSchema()) throws
  {
    let validation = ValidationContext(schema: rawJSONObject, source: .rawGuide)
    try self.init(validation: validation, name: name, encoding: encoding)
  }

  private init(validation: ValidationContext, name: String, encoding: Encoding) throws {
    self.validation = validation
    self.encoding = encoding
    self.sanitizedName = Self.sanitizeSchemaName(name)
    self.wireSchema = try Self.normalizeNode(validation.schema, for: encoding)
  }

  package var wireFormat: WireFormat {
    if case .jsonObject = encoding {
      return .jsonObject(
        promptInstruction:
          "Respond with a single valid JSON object matching this schema:\n\(wireSchema.encodedString())"
      )
    }
    return .jsonSchema(name: sanitizedName, schema: wireSchema, strict: encoding.requiresStrictObjects)
  }

  fileprivate mutating func prepareOutput(wrapsNonObjectRoots: Bool) throws {
    // Check the normalized pointer before wrapping, but use the declared type, not one inferred from const.
    _ = try Self.resolvedRoot(in: wireSchema)
    let root = try Self.resolvedRoot(in: validation.schema)
    guard encoding.requiresStrictObjects else { return }
    guard root["anyOf"] == nil, root["oneOf"] == nil else {
      throw Self.unsupportedGuide(
        "OpenAI structured outputs can't use a root anyOf. Nest the union in an object property."
      )
    }
    guard wrapsNonObjectRoots, let type = root["type"]?.stringValue,
      ["string", "number", "integer", "boolean", "array"].contains(type)
    else { return }
    usesEnvelope = true
    var inner = try Self.rebaseForEnvelope(wireSchema)
    let definitions = inner.removeValue(forKey: "$defs")
    wireSchema = [
      "type": "object",
      "properties": ["value": .object(inner)],
      "required": ["value"],
      "additionalProperties": false,
    ]
    wireSchema["$defs"] = definitions
  }

  /// Cleans, parses, and validates the response against the original schema.
  @discardableResult
  package func validateOutput(_ rawText: String) throws(GeneratedContent.ParsingError) -> String {
    try Self.validateOutput(rawText, strippingCodeFence: encoding == .jsonObject, against: validation)
  }

  package static func unsupportedGuide(_ reason: String) -> LanguageModelError {
    .unsupportedGenerationGuide(.init(schemaName: nil, debugDescription: reason))
  }
}

/// Prepared structured output and tool parameter schemas for a single generation turn.
package struct PreparedTurnSchemas: Sendable, Equatable {
  /// Prepared schema bundle for one enabled tool definition.
  package struct Tool: Sendable, Equatable {
    package let name: String
    package let description: String
    package let parameters: PreparedGenerationSchema

    package init(name: String, description: String, parameters: PreparedGenerationSchema) {
      self.name = name
      self.description = description
      self.parameters = parameters
    }
  }

  package let output: PreparedGenerationSchema?
  package let tools: [Tool]
  private let toolSchemasByName: [String: PreparedGenerationSchema]

  package var hasTools: Bool { !tools.isEmpty }

  package init(output: PreparedGenerationSchema? = nil, tools: [Tool] = [], wrapsNonObjectRoots: Bool = true) throws {
    var output = output
    try output?.prepareOutput(wrapsNonObjectRoots: wrapsNonObjectRoots)
    for tool in tools {
      let root = try PreparedGenerationSchema.resolvedRoot(in: tool.parameters.wireSchema)
      guard root["type"] == "object", root["anyOf"]?.arrayValue == nil else {
        throw PreparedGenerationSchema.unsupportedGuide(
          "Function parameters require an object root. Nest unions in an object property."
        )
      }
    }
    self.output = output
    self.tools = tools
    self.toolSchemasByName = Dictionary(
      tools.map { ($0.name, $0.parameters) },
      uniquingKeysWith: { first, _ in first },
    )
  }

  private init(
    output: PreparedGenerationSchema?,
    tools: [Tool],
    toolSchemasByName: [String: PreparedGenerationSchema],
  ) {
    self.output = output
    self.tools = tools
    self.toolSchemasByName = toolSchemasByName
  }

  /// Returns a copy whose response-time validation allows only functions in `allowedNames`.
  package func restrictingValidation(to allowedNames: Set<String>?) -> PreparedTurnSchemas {
    guard let allowedNames else { return self }
    return PreparedTurnSchemas(
      output: output,
      tools: tools,
      toolSchemasByName: toolSchemasByName.filter { allowedNames.contains($0.key) },
    )
  }

  package init(
    schema: GenerationSchema?,
    tools: [Transcript.ToolDefinition],
    outputEncoding: PreparedGenerationSchema.Encoding = .jsonSchema(),
    toolEncoding: PreparedGenerationSchema.Encoding = .jsonSchema(),
    wrapsNonObjectRoots: Bool = true,
  ) throws {
    let preparedOutput = try schema.map { try PreparedGenerationSchema($0, encoding: outputEncoding) }
    let preparedTools = try tools.map { tool in
      Tool(
        name: tool.name, description: tool.description,
        parameters: try PreparedGenerationSchema(tool.parameters, encoding: toolEncoding),
      )
    }
    try self.init(output: preparedOutput, tools: preparedTools, wrapsNonObjectRoots: wrapsNonObjectRoots)
  }

  /// Accepts only tools enabled for this turn, with arguments valid under their original schema.
  package func validateToolArguments(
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
