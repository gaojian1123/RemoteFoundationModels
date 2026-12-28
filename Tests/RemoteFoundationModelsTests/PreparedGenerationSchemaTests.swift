import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

@testable import RemoteFoundationModelsCore

@Generable
private struct PreparedReceiptSample {
  @Guide(description: "Merchant title")
  var merchant: String

  @Guide(description: "Total score from 1 to 10", .range(1...10))
  var score: Int

  @Guide(description: "Optional note")
  var note: String?
}

@Generable
private enum PreparedChoice {
  case count(value: Int)
  case label(text: String)
}

private struct PreparedProbeTool: Tool {
  let name = "lookup_receipt"
  let description = "Look up a receipt by identifier."

  @Generable
  struct Arguments {
    @Guide(description: "Receipt identifier")
    var id: String

    @Guide(description: "Optional locale tag")
    var locale: String?
  }

  func call(arguments: Arguments) async throws -> String {
    #"{"id":"\#(arguments.id)"}"#
  }
}

private struct TurnCaptureSnapshot: Sendable {
  let prepared: PreparedTurnSchemas
  let rawSchema: GenerationSchema?
  let rawTools: [Transcript.ToolDefinition]
}

private final class SchemaCaptureModel: LanguageModel, Sendable {
  struct Executor: LanguageModelExecutor, Sendable {
    struct Configuration: Hashable, Sendable {}
    typealias Model = SchemaCaptureModel

    let configuration: Configuration

    nonisolated(nonsending) func respond(
      to request: LanguageModelExecutorGenerationRequest,
      model: SchemaCaptureModel,
      streamingInto channel: LanguageModelExecutorGenerationChannel,
    ) async throws {
      let bridged = try BridgedGenerationRequest(request)
      let prepared = try PreparedTurnSchemas(
        schema: bridged.schema,
        tools: bridged.options.effectiveTools,
        outputEncoding: .jsonSchema(),
        toolEncoding: .jsonSchema(),
        wrapsNonObjectRoots: true,
      )
      model.captured.withLock {
        $0.append(
          TurnCaptureSnapshot(
            prepared: prepared,
            rawSchema: request.schema,
            rawTools: request.enabledToolDefinitions,
          ))
      }
      let entryID = "\(request.id.uuidString)_resp"
      await channel.send(
        .response(
          entryID: entryID,
          action: .appendText(model.cannedResponse, tokenCount: 1),
        ))
      await channel.send(
        .response(
          entryID: entryID,
          action: .updateUsage(
            input: .init(totalTokenCount: 1, cachedTokenCount: 0),
            output: .init(totalTokenCount: 1, reasoningTokenCount: 0),
          ),
        ))
    }
  }

  let capabilities = LanguageModelCapabilities([.guidedGeneration, .toolCalling])
  let executorConfiguration = Executor.Configuration()
  let cannedResponse: String
  let captured: Mutex<[TurnCaptureSnapshot]>

  init(cannedResponse: String) {
    self.cannedResponse = cannedResponse
    self.captured = Mutex([])
  }
}

@Suite("PreparedGenerationSchema Deep Module")
struct PreparedGenerationSchemaTests {
  @Test("@Generable ignores extra fields locally but preserves wire constraints and the original range")
  func generableFullLifecycle() throws {
    let schema = PreparedReceiptSample.generationSchema
    let prepared = try PreparedGenerationSchema(schema)
    let openAI = try PreparedGenerationSchema(schema, encoding: .jsonSchema(constraintEncoding: .descriptionHints))
    let nonStrict = try PreparedGenerationSchema(schema, encoding: .jsonSchema(strict: false))
    let gemini = try PreparedGenerationSchema(schema, encoding: .gemini)
    let prompted = try PreparedGenerationSchema(schema, encoding: .jsonObject)
    #expect(prepared == (try PreparedGenerationSchema(schema)))
    #expect(!prepared.sanitizedName.isEmpty)

    let strict = prepared.wireSchema
    #expect(strict["x-order"] == nil)
    #expect(strict["$schema"] == nil)
    #expect(strict["additionalProperties"] == .bool(false))
    #expect(strict["properties"]?.objectValue?.keys == ["merchant", "score", "note"])
    #expect(strict["required"] == .array([.string("merchant"), .string("score"), .string("note")]))
    #expect(strict["properties"]?["score"]?["minimum"] == .integer(1))
    #expect(strict["properties"]?["score"]?["maximum"] == .integer(10))

    let score = try #require(openAI.wireSchema["properties"]?["score"]?.objectValue)
    #expect(score["minimum"] == nil)
    #expect(score["maximum"] == nil)
    #expect(score["description"]?.stringValue?.contains("Minimum value: 1.") == true)
    #expect(score["description"]?.stringValue?.contains("Maximum value: 10.") == true)
    #expect(gemini.wireSchema["properties"]?["score"] == strict["properties"]?["score"])
    let withExtra = #"{"merchant":"Cafe","score":1,"note":"fresh","extra":{"score":99}}"#
    try assertSchemaInvariants(
      JSONObject.parse(JSONEncoder().encode(schema)),
      validExamples: [#"{"merchant":"Cafe","score":1,"note":"fresh"}"#],
      optionalExamples: [(#"{"merchant":"Cafe","score":8,"note":null}"#, #"{"merchant":"Cafe","score":8}"#)],
      invalidExamples: [withExtra, #"{"merchant":"Cafe","score":99,"note":null}"#],
    )

    for output in [prepared, openAI] {
      #expect(output.wireFormat == .jsonSchema(name: prepared.sanitizedName, schema: output.wireSchema, strict: true))
    }
    if case .jsonObject(let instruction) = prompted.wireFormat {
      #expect(instruction.lowercased().contains("json"))
      #expect(instruction.contains(prompted.wireSchema.encodedString()))
      #expect(prompted.wireSchema["required"] == ["merchant", "score"])
      #expect(prompted.wireSchema["properties"]?["score"]?["minimum"] == 1)
    } else {
      Issue.record("Expected .jsonObject for .jsonObject encoding")
    }

    let validStrict = try prepared.validateOutput(#"  {"merchant":"Cafe","score":8,"note":null}  "#)
    #expect(validStrict == #"{"merchant":"Cafe","score":8,"note":null}"#)

    let validJSONObject = try prompted.validateOutput("```json\n{\"merchant\":\"Roastery\",\"score\":7}\n```")
    #expect(validJSONObject == #"{"merchant":"Roastery","score":7}"#)

    for output in [prepared, openAI, nonStrict, gemini, prompted] {
      #expect(try output.validateOutput(withExtra) == withExtra)
      #expect(throws: GeneratedContent.ParsingError.self) {
        try validateWire(withExtra, against: output.wireSchema)
      }
      do {
        try output.validateOutput(#"{"merchant":"Cafe","score":99,"note":null,"extra":true}"#)
        Issue.record("Expected GeneratedContent.ParsingError")
      } catch {
        #expect(error.rawContent.contains("99"))
        #expect(error.debugDescription.contains("$.score"))
        #expect(error.debugDescription.contains("maximum"))
        #expect(!error.debugDescription.contains("99"))
        #expect(!error.debugDescription.contains("$.extra"))
      }
    }
  }

  @Test("PreparedTurnSchemas filters disabled tools and keeps JSON prompt handling out of tool validation")
  func preparedTurnSchemasFilteringAndInitializers() async throws {
    // Default empty initializer
    let empty = try PreparedTurnSchemas()
    #expect(empty.output == nil)
    #expect(empty.tools.isEmpty)
    #expect(empty.hasTools == false)

    // Explicit memberwise initializer
    let manualSchema = try PreparedGenerationSchema(rawJSONObject: ["type": .string("object")], name: "Manual")
    let manual = try PreparedTurnSchemas(
      output: manualSchema,
      tools: [.init(name: "ping", description: "Ping", parameters: manualSchema)],
    )
    #expect(manual.output == manualSchema)
    #expect(manual.hasTools == true)
    #expect(manual.tools.count == 1)

    // Real LanguageModelExecutorGenerationRequest via LanguageModelSession
    let model = SchemaCaptureModel(cannedResponse: #"{"merchant":"Blue Bottle","score":9,"note":null}"#)
    let session = LanguageModelSession(model: model, tools: [PreparedProbeTool()])

    try await session.respond(to: "Structured with tools", generating: PreparedReceiptSample.self)
    try await session.respond(
      to: "Structured with disallowed tools",
      generating: PreparedReceiptSample.self,
      options: GenerationOptions(toolCallingMode: .disallowed),
    )

    let textModel = SchemaCaptureModel(cannedResponse: "Hello")
    let textSession = LanguageModelSession(model: textModel, tools: [PreparedProbeTool()])
    try await textSession.respond(to: "Plain text with tools")

    let structuredSnapshots = model.captured.withLock { $0 }
    #expect(structuredSnapshots.count == 2)

    // Turn 1: tools enabled + structured output
    let allowedTurn = structuredSnapshots[0].prepared
    let allowedOutput = try #require(allowedTurn.output)
    #expect(allowedOutput == (try PreparedGenerationSchema(PreparedReceiptSample.generationSchema)))
    #expect(allowedTurn.hasTools == true)
    #expect(allowedTurn.tools.count == 1)
    #expect(allowedTurn.tools[0].name == "lookup_receipt")
    #expect(allowedTurn.tools[0].description == "Look up a receipt by identifier.")
    #expect(allowedTurn.tools[0].parameters.wireSchema["additionalProperties"] == .bool(false))
    #expect(allowedTurn.tools[0].parameters.wireSchema["properties"]?.objectValue?.keys == ["id", "locale"])
    try allowedTurn.validateToolArguments(#"{"id":"r-1","extra":true}"#, forToolNamed: "lookup_receipt")
    for invalid in [#"{"extra":"r-1"}"#, #"{"id":1,"extra":"r-1"}"#] {
      #expect(throws: GeneratedContent.ParsingError.self) {
        try allowedTurn.validateToolArguments(invalid, forToolNamed: "lookup_receipt")
      }
    }
    try assertSchemaInvariants(
      JSONObject.parse(JSONEncoder().encode(PreparedReceiptSample.generationSchema)),
      optionalExamples: [
        (#"{"merchant":"Blue Bottle","score":9,"note":null}"#, #"{"merchant":"Blue Bottle","score":9}"#)
      ],
      invalidExamples: [#"{"merchant":"Blue Bottle","score":0,"note":null}"#],
    )
    try assertSchemaInvariants(
      JSONObject.parse(JSONEncoder().encode(PreparedProbeTool.Arguments.generationSchema)),
      validExamples: [#"{"id":"r-1","locale":"en-US"}"#],
      optionalExamples: [(#"{"id":"r-1","locale":null}"#, #"{"id":"r-1"}"#)],
      invalidExamples: [#"{"locale":"en-US"}"#],
    )

    // Turn 2: toolCallingMode == .disallowed -> tools cleared while output preserved
    let disallowedTurn = structuredSnapshots[1].prepared
    #expect(disallowedTurn.output != nil)
    #expect(disallowedTurn.hasTools == false)
    #expect(disallowedTurn.tools.isEmpty)

    let directWithTools = try PreparedTurnSchemas(
      schema: structuredSnapshots[0].rawSchema,
      tools: structuredSnapshots[0].rawTools,
      outputEncoding: .jsonSchema(),
      toolEncoding: .jsonSchema(),
      wrapsNonObjectRoots: true,
    )
    #expect(directWithTools == allowedTurn)

    let prompted = try PreparedTurnSchemas(
      schema: structuredSnapshots[0].rawSchema,
      tools: structuredSnapshots[0].rawTools,
      outputEncoding: .jsonObject,
      toolEncoding: .jsonSchema(),
      wrapsNonObjectRoots: false,
    )
    #expect(prompted.tools == directWithTools.tools)
    #expect(throws: GeneratedContent.ParsingError.self) {
      try prompted.validateToolArguments("```json\n{\"id\":\"r-1\"}\n```", forToolNamed: "lookup_receipt")
    }

    let directWithoutTools = try PreparedTurnSchemas(
      schema: structuredSnapshots[0].rawSchema,
      tools: [],
      outputEncoding: .jsonSchema(),
      toolEncoding: .jsonSchema(),
      wrapsNonObjectRoots: true,
    )
    #expect(directWithoutTools == disallowedTurn)

    // Unstructured turn with tools
    let textSnapshots = textModel.captured.withLock { $0 }
    #expect(textSnapshots.count == 1)
    #expect(textSnapshots[0].prepared.output == nil)
    #expect(textSnapshots[0].prepared.hasTools == true)
    #expect(textSnapshots[0].prepared.tools.count == 1)
  }

  @Test(
    "Normalizes x-order, strips $schema/$ref siblings, rewrites oneOf/definitions, enforces strict objects and nullable optionals"
  )
  func normalizesRawJSONSchemaStrictly() throws {
    let raw = try JSONObject.parse(
      #"""
      {
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "type": "object",
        "additionalProperties": true,
        "x-order": ["amount", "note", "amount", "unknownKey", "category", "nested"],
        "properties": {
          "nested": {
            "$ref": "#/definitions/Detail",
            "description": "Should be stripped next to $ref",
            "title": "Also stripped"
          },
          "emptyObj": {
            "type": "object"
          },
          "alreadyNullable": {
            "type": ["string", "null"]
          },
          "category": {
            "type": "string",
            "enum": ["food", "travel"]
          },
          "note": {
            "type": "string",
            "minLength": 1
          },
          "amount": {
            "type": "integer",
            "minimum": 1
          }
        },
        "required": ["amount", "emptyObj"],
        "definitions": {
          "Detail": {
            "type": "object",
            "x-order": ["label", "choice"],
            "properties": {
              "choice": {
                "oneOf": [
                  { "type": "string" },
                  { "type": "integer" }
                ]
              },
              "label": { "type": "string" }
            },
            "required": ["label"]
          }
        }
      }
      """#)

    let prepared = try PreparedGenerationSchema(rawJSONObject: raw, name: "StrictReceipt")
    let normalized = prepared.wireSchema

    #expect(normalized["$schema"] == nil)
    #expect(normalized["x-order"] == nil)
    #expect(normalized["definitions"] == nil)
    #expect(normalized["additionalProperties"] == .bool(false))

    let props = try #require(normalized["properties"]?.objectValue)
    let order = ["amount", "note", "category", "nested", "alreadyNullable", "emptyObj"]
    for encoding in [
      PreparedGenerationSchema.Encoding.jsonSchema(), .jsonSchema(constraintEncoding: .descriptionHints),
      .jsonSchema(strict: false), .jsonObject, .gemini,
    ] {
      let schema = try PreparedGenerationSchema(rawJSONObject: raw, encoding: encoding).wireSchema
      let encoded = try #require(schema["properties"]?.encodedString())
      let fields = encoded.matches(of: /"(amount|note|category|nested|alreadyNullable|emptyObj)":/)
      #expect(fields.map { String($0.1) } == order)
      if encoding.requiresStrictObjects {
        #expect(schema["required"] == .array(order.map(JSONValue.string)))
      } else {
        #expect(schema["required"] == ["amount", "emptyObj"])
        #expect(schema["additionalProperties"] == true)
        #expect(schema["properties"]?["note"]?["type"] == "string")
        #expect(schema["properties"]?["category"]?["enum"] == ["food", "travel"])
        #expect(schema["properties"]?["nested"]?["$ref"] == .string("#/$defs/Detail"))
        #expect(schema["$defs"]?["Detail"]?["required"] == ["label"])
        #expect(schema["$defs"]?["Detail"]?["additionalProperties"] == nil)
      }
    }

    // Required primitive stays single type
    #expect(props["amount"]?["type"] == .string("integer"))
    // Optional primitive becomes type: ["string", "null"]
    #expect(props["note"]?["type"] == .array([.string("string"), .string("null")]))
    // Already-nullable optional is not double-wrapped
    #expect(props["alreadyNullable"]?["type"] == .array([.string("string"), .string("null")]))
    #expect(props["alreadyNullable"]?["anyOf"] == nil)
    // Optional enum uses anyOf with null
    let categoryAnyOf = try #require(props["category"]?["anyOf"]?.arrayValue)
    #expect(categoryAnyOf.count == 2)
    #expect(categoryAnyOf[1] == .object(["type": .string("null")]))
    // Optional $ref strips siblings and wraps in anyOf with null
    let nestedAnyOf = try #require(props["nested"]?["anyOf"]?.arrayValue)
    #expect(nestedAnyOf.count == 2)
    #expect(nestedAnyOf[0] == .object(["$ref": .string("#/$defs/Detail")]))
    #expect(nestedAnyOf[1] == .object(["type": .string("null")]))
    // Property-less object node still gets required: [] and additionalProperties: false
    #expect(props["emptyObj"]?["required"] == .array([]))
    #expect(props["emptyObj"]?["additionalProperties"] == .bool(false))

    // `definitions` migrated into `$defs`, `oneOf` rewritten to `anyOf`
    let detail = try #require(normalized["$defs"]?["Detail"]?.objectValue)
    #expect(detail["x-order"] == nil)
    #expect(detail["additionalProperties"] == .bool(false))
    #expect(detail["properties"]?.objectValue?.keys == ["label", "choice"])
    #expect(detail["required"] == .array([.string("label"), .string("choice")]))
    let choiceAnyOf = try #require(detail["properties"]?["choice"]?["anyOf"]?.arrayValue)
    #expect(choiceAnyOf.contains(.object(["type": .string("null")])))
    #expect(detail["properties"]?["choice"]?["oneOf"] == nil)

    try assertSchemaInvariants(
      raw,
      validExamples: [
        #"{"amount":10,"note":"lunch","category":"food","nested":{"label":"coffee","choice":"hot"},"alreadyNullable":null,"emptyObj":{}}"#
      ],
      optionalExamples: [
        (
          #"{"amount":1,"note":null,"category":null,"nested":null,"alreadyNullable":"ok","emptyObj":{}}"#,
          #"{"amount":1,"alreadyNullable":"ok","emptyObj":{}}"#,
        )
      ],
      invalidExamples: [
        #"{"amount":0,"note":null,"category":"food","nested":null,"alreadyNullable":null,"emptyObj":{}}"#,
        #"{"amount":1,"note":"","category":"invalid","nested":null,"alreadyNullable":null,"emptyObj":{}}"#,
      ],
    )
  }

  @Test("Gemini keeps supported constraints and OpenAI description hints express each constraint once")
  func constraintsAndHints() throws {
    let raw = try JSONObject.parse(
      #"""
      {
        "type": "object",
        "properties": {
          "score": {
            "type": "integer",
            "description": "User rating.",
            "minimum": 1,
            "maximum": 5,
            "exclusiveMinimum": 0,
            "exclusiveMaximum": 6,
            "multipleOf": 1,
            "x-custom-ext": "dropped"
          },
          "email": {
            "type": "string",
            "minLength": 5,
            "maxLength": 80,
            "pattern": "^[^@]+@[^@]+$",
            "format": "email"
          },
          "date": { "type": "string", "format": "date-time" },
          "tags": {
            "type": "array",
            "items": {
              "type": "string",
              "minLength": 2,
              "maxLength": 20,
              "pattern": "^[a-z]+$"
            },
            "minItems": 1,
            "maxItems": 3,
            "uniqueItems": true
          },
          "duplicatesAllowed": {
            "type": "array",
            "items": { "type": "string" },
            "uniqueItems": false
          }
        },
        "required": ["score", "email", "tags", "duplicatesAllowed"]
      }
      """#)

    let openAI = try PreparedGenerationSchema(
      rawJSONObject: raw, encoding: .jsonSchema(constraintEncoding: .descriptionHints),
    ).wireSchema
    let gemini = try PreparedGenerationSchema(rawJSONObject: raw, encoding: .gemini).wireSchema
    try assertSchemaInvariants(
      raw,
      optionalExamples: [
        (
          #"{"score":3,"email":"user@example.com","date":null,"tags":["swift","ios"],"duplicatesAllowed":["a","a"]}"#,
          #"{"score":3,"email":"user@example.com","tags":["swift","ios"],"duplicatesAllowed":["a","a"]}"#,
        )
      ],
      invalidExamples: [
        #"{"score":0,"email":"user@example.com","tags":["swift"],"duplicatesAllowed":[]}"#,
        #"{"score":3,"email":"bad","tags":["a","a"],"duplicatesAllowed":[]}"#,
      ],
    )

    let scoreDesc = try #require(openAI["properties"]?["score"]?["description"]?.stringValue)
    #expect(scoreDesc.contains("Minimum value: 1."))
    #expect(scoreDesc.contains("Maximum value: 5."))
    let geminiScore = try #require(gemini["properties"]?["score"]?.objectValue)
    #expect(geminiScore["minimum"] == 1)
    #expect(geminiScore["maximum"] == 5)
    #expect(geminiScore["description"]?.stringValue?.contains("Minimum value:") == false)
    #expect(geminiScore["description"]?.stringValue?.contains("Maximum value:") == false)
    #expect(openAI["properties"]?["date"]?["description"] == "Format: date-time.")
    #expect(gemini["properties"]?["date"]?["format"] == "date-time")
    #expect(gemini["properties"]?["date"]?["description"] == nil)

    let tagsDesc = try #require(openAI["properties"]?["tags"]?["description"]?.stringValue)
    #expect(tagsDesc.contains("Minimum items: 1."))
    #expect(tagsDesc.contains("Maximum items: 3."))
    #expect(tagsDesc.contains("Items must be unique."))
    #expect(gemini["properties"]?["tags"]?["minItems"] == 1)
    #expect(gemini["properties"]?["tags"]?["maxItems"] == 3)
    #expect(gemini["properties"]?["tags"]?["description"] == "Items must be unique.")

    for schema in [openAI, gemini] {
      let properties = try #require(schema["properties"]?.objectValue)
      let description = try #require(properties["score"]?["description"]?.stringValue)
      #expect(description.hasPrefix("User rating."))
      #expect(description.contains("Must be greater than 0."))
      #expect(description.contains("Must be less than 6."))
      #expect(description.contains("Must be a multiple of 1."))

      let emailDesc = try #require(properties["email"]?["description"]?.stringValue)
      #expect(emailDesc.contains("Minimum length: 5."))
      #expect(emailDesc.contains("Maximum length: 80."))
      #expect(emailDesc.contains("Must match pattern: ^[^@]+@[^@]+$."))
      #expect(emailDesc.contains("Format: email."))
      #expect(properties["email"]?["format"] == nil)

      let itemDesc = try #require(properties["tags"]?["items"]?["description"]?.stringValue)
      #expect(itemDesc.contains("Minimum length: 2."))
      #expect(itemDesc.contains("Maximum length: 20."))
      #expect(itemDesc.contains("^[a-z]+$"))
      #expect(properties["duplicatesAllowed"]?["description"] == nil)
    }
  }

  @Test("Constants become singleton enums without rewriting data or property names")
  func constantEnums() throws {
    let raw: JSONObject = [
      "type": "object",
      "properties": [
        "allOf": ["const": "receipt"],
        "minimum": ["enum": ["food", "tea"], "const": "tea"],
        "optional": ["const": "value"],
      ],
      "required": ["allOf", "minimum"],
    ]
    try assertSchemaInvariants(
      raw,
      optionalExamples: [
        (#"{"allOf":"receipt","minimum":"tea","optional":null}"#, #"{"allOf":"receipt","minimum":"tea"}"#)
      ],
      invalidExamples: [#"{"allOf":"receipt","minimum":"food","optional":null}"#],
    )
    for encoding in [
      PreparedGenerationSchema.Encoding.jsonSchema(), .jsonSchema(constraintEncoding: .descriptionHints), .gemini,
    ] {
      let prepared = try PreparedGenerationSchema(rawJSONObject: raw, encoding: encoding)
      let fields = try #require(prepared.wireSchema["properties"])
      #expect(fields["allOf"]?["type"] == "string")
      #expect(fields["allOf"]?["enum"] == ["receipt"])
      #expect(fields["minimum"]?["enum"] == ["tea"])
      if encoding == .gemini {
        #expect(fields["optional"]?["enum"] == ["value"])
      } else {
        #expect(fields["optional"]?["anyOf"]?[0]?["enum"] == ["value"])
      }
      #expect(throws: LanguageModelError.self) {
        try PreparedGenerationSchema(rawJSONObject: ["const": "a", "enum": ["b"]], encoding: encoding)
      }
    }
  }

  @Test("Root unions work in Gemini and prompts but not strict OpenAI outputs or tool parameters")
  func rootUnions() throws {
    let schema = PreparedChoice.generationSchema
    let tool = Transcript.ToolDefinition(name: "choose", description: "Choose a value", parameters: schema)
    let strict: (output: PreparedGenerationSchema.Encoding, tool: PreparedGenerationSchema.Encoding, wraps: Bool) =
      (.jsonSchema(), .jsonSchema(), true)
    let prompt: (output: PreparedGenerationSchema.Encoding, tool: PreparedGenerationSchema.Encoding, wraps: Bool) =
      (.jsonObject, .jsonSchema(), false)
    let geminiTarget:
      (output: PreparedGenerationSchema.Encoding, tool: PreparedGenerationSchema.Encoding, wraps: Bool) =
        (.gemini, .gemini, false)
    #expect(throws: LanguageModelError.self) {
      try PreparedTurnSchemas(
        schema: schema, tools: [], outputEncoding: strict.output, toolEncoding: strict.tool,
        wrapsNonObjectRoots: strict.wraps,
      )
    }
    for target in [strict, geminiTarget, prompt] {
      #expect(throws: LanguageModelError.self) {
        try PreparedTurnSchemas(
          schema: nil, tools: [tool], outputEncoding: target.output, toolEncoding: target.tool,
          wrapsNonObjectRoots: target.wraps,
        )
      }
    }

    let prompted = try PreparedTurnSchemas(
      schema: schema, tools: [], outputEncoding: prompt.output, toolEncoding: prompt.tool,
      wrapsNonObjectRoots: prompt.wraps,
    )
    #expect(prompted.output?.wireSchema["anyOf"]?.arrayValue?.count == 2)
    let gemini = try PreparedTurnSchemas(
      schema: schema, tools: [], outputEncoding: geminiTarget.output, toolEncoding: geminiTarget.tool,
      wrapsNonObjectRoots: geminiTarget.wraps,
    )
    let output = try #require(gemini.output)
    #expect(output.wireSchema["anyOf"]?.arrayValue?.count == 2)
    let definitions = try #require(output.wireSchema["$defs"]?.objectValue)
    let tags = definitions.compactMap { _, value in value["properties"]?["type"]?["enum"]?[0]?.stringValue }
    #expect(Set(tags) == ["count", "label"])
    try assertSchemaInvariants(
      JSONObject.parse(JSONEncoder().encode(schema)),
      validExamples: [#"{"type":"label","text":"abc"}"#],
      invalidExamples: [#"{"type":"other","text":"abc"}"#],
    )
  }

  @Test("Gemini rejects a union beside type rather than sending an ignored constraint")
  func geminiConditionalUnion() throws {
    let raw: JSONObject = [
      "type": "object",
      "properties": [
        "value": ["type": "string", "anyOf": [["enum": ["yes"]], ["enum": ["no"]]]]
      ],
      "required": ["value"],
    ]
    try assertSchemaInvariants(
      raw,
      rejecting: [.gemini],
      validExamples: [#"{"value":"yes"}"#],
      invalidExamples: [#"{"value":"maybe"}"#],
    )
  }

  @Test("Local root aliases preserve definitions and the original tool constraints")
  func referencedToolRoot() throws {
    let raw: JSONObject = [
      "$ref": "#/definitions/Alias",
      "definitions": [
        "Alias": ["$ref": "#/definitions/Args~1v1~0"],
        "Args/v1~": [
          "type": "object",
          "properties": [
            "count": ["type": "integer", "minimum": 1],
            "children": ["type": "array", "items": ["$ref": "#"]],
          ],
          "required": ["count", "children"],
        ],
      ],
    ]
    let valid = #"{"count":1,"children":[{"count":2,"children":[]}]}"#
    let invalid = #"{"count":1,"children":[{"count":0,"children":[]}]}"#
    try assertSchemaInvariants(raw, validExamples: [valid], invalidExamples: [invalid])
    for encoding in [
      PreparedGenerationSchema.Encoding.jsonSchema(constraintEncoding: .descriptionHints),
      .jsonSchema(strict: false), .gemini,
    ] {
      let schema = try PreparedGenerationSchema(rawJSONObject: raw, encoding: encoding)
      let turn = try PreparedTurnSchemas(
        output: schema, tools: [.init(name: "lookup", description: "Lookup", parameters: schema)],
      )
      let wire = turn.tools[0].parameters.wireSchema
      #expect(wire["$ref"] == "#/$defs/Alias")
      #expect(wire["$defs"]?["Alias"]?["$ref"] == "#/$defs/Args~1v1~0")
      #expect(wire["$defs"]?["Args/v1~"]?["type"] == "object")
      try turn.validateToolArguments(valid, forToolNamed: "lookup")
      #expect(throws: GeneratedContent.ParsingError.self) {
        try turn.validateToolArguments(invalid, forToolNamed: "lookup")
      }
    }
  }

  @Test(
    "An enveloped array keeps local aliases, recursive items and original constraints",
    arguments: [PreparedGenerationSchema.ConstraintEncoding.keywords, .descriptionHints],
  )
  func envelopedReferences(_ encoding: PreparedGenerationSchema.ConstraintEncoding) throws {
    let raw: JSONObject = [
      "$ref": "#/definitions/Rows",
      "definitions": [
        "Rows": ["type": "array", "items": ["$ref": "#/definitions/Item~1v1"]],
        "Item/v1": [
          "type": "object",
          "properties": ["count": ["type": "integer", "minimum": 1], "children": ["$ref": "#"]],
          "required": ["count", "children"],
        ],
      ],
    ]
    let valid = #"[{"count":1,"children":[{"count":2,"children":[]}]}]"#
    let invalid = #"[{"count":1,"children":[{"count":0,"children":[]}]}]"#
    try assertSchemaInvariants(raw, validExamples: [valid], invalidExamples: [invalid], checkEnvelope: true)
    let prepared = try PreparedGenerationSchema(
      rawJSONObject: raw, encoding: .jsonSchema(constraintEncoding: encoding),
    )
    let output = try #require(try PreparedTurnSchemas(output: prepared).output)
    let wire = output.wireSchema
    #expect(wire["type"] == "object")
    let count = try #require(wire["$defs"]?["Item/v1"]?["properties"]?["count"])
    #expect(count["minimum"] == (encoding == .keywords ? 1 : nil))
    #expect(count["description"] == (encoding == .descriptionHints ? "Minimum value: 1." : nil))
  }

  @Test("Unsupported subschemas cannot leave a dangling reference in an envelope")
  func unsupportedEnvelopeReference() throws {
    let raw: JSONObject = [
      "type": "array", "items": ["type": "string"], "contains": ["$ref": "#/items"],
    ]
    let prepared = try PreparedGenerationSchema(rawJSONObject: raw)
    #expect(throws: LanguageModelError.self) { try PreparedTurnSchemas(output: prepared) }
    let bare = try PreparedTurnSchemas(output: prepared, wrapsNonObjectRoots: false)
    #expect(bare.output?.wireSchema == raw)
  }

  @Test("A type inferred from a string constant does not opt an unclassified root into wrapping")
  func untypedRootConstant() throws {
    let constant: JSONObject = ["const": "yes"]
    let reference: JSONObject = ["$ref": "#/$defs/Answer", "$defs": ["Answer": .object(constant)]]
    for raw in [constant, reference] {
      try assertSchemaInvariants(raw, validExamples: [#""yes""#], invalidExamples: [#""no""#])
      let prepared = try PreparedGenerationSchema(rawJSONObject: raw)
      let output = try #require(try PreparedTurnSchemas(output: prepared).output)
      #expect(output.wireSchema == prepared.wireSchema)
    }
  }

  @Test("Referenced root unions obey the same restrictions as inline unions")
  func referencedRootUnion() throws {
    let raw: JSONObject = [
      "$ref": "#/$defs/Alias",
      "$defs": [
        "Alias": ["$ref": "#/$defs/Choice"],
        "Choice": ["anyOf": [["type": "string"], ["type": "integer"]]],
      ],
    ]
    try assertSchemaInvariants(raw, validExamples: ["1"], invalidExamples: ["true"])
    let strict = try PreparedGenerationSchema(rawJSONObject: raw)
    #expect(throws: LanguageModelError.self) { try PreparedTurnSchemas(output: strict) }
    for encoding in [PreparedGenerationSchema.Encoding.jsonSchema(strict: false), .gemini] {
      let schema = try PreparedGenerationSchema(rawJSONObject: raw, encoding: encoding)
      _ = try PreparedTurnSchemas(output: schema)
      #expect(throws: LanguageModelError.self) {
        try PreparedTurnSchemas(tools: [.init(name: "choose", description: "Choose", parameters: schema)])
      }
    }
  }

  @Test("An output root must still resolve after nested definitions are normalized")
  func normalizedRootReference() throws {
    let raw: JSONObject = [
      "$ref": "#/$defs/Container/definitions/Answer",
      "$defs": ["Container": ["definitions": ["Answer": ["type": "array", "items": ["type": "string"]]]]],
    ]
    let schema = try PreparedGenerationSchema(rawJSONObject: raw)
    try schema.validateOutput(#"["red"]"#)
    #expect(throws: LanguageModelError.self) { try PreparedTurnSchemas(output: schema) }
  }

  @Test("A root alias chain must lead to an existing schema", arguments: ["#/$defs/Missing", "#/$defs/A", "#"])
  func invalidRootReferences(_ target: String) throws {
    let raw: JSONObject = [
      "$ref": "#/$defs/A",
      "$defs": ["A": ["$ref": "#/$defs/B"], "B": ["$ref": .string(target)]],
    ]
    let schema = try PreparedGenerationSchema(rawJSONObject: raw)
    #expect(throws: LanguageModelError.self) { try PreparedTurnSchemas(output: schema) }
    #expect(throws: LanguageModelError.self) {
      try PreparedTurnSchemas(tools: [.init(name: "lookup", description: "Lookup", parameters: schema)])
    }
  }

  @Test("Projection doesn't erase structural constraints or exclude an optional enum's null value")
  func structuralConstraints() throws {
    try assertSchemaInvariants(
      ["type": "object", "required": ["undeclared"]],
      rejecting: [.strict],
      validExamples: [#"{"undeclared":1}"#], invalidExamples: ["{}"],
    )
    try assertSchemaInvariants(
      ["$ref": "#/$defs/Value", "$defs": ["Value": ["type": "integer"]], "minimum": 1],
      rejecting: [.strict, .declared, .gemini],
    )
    let raw: JSONObject = [
      "type": "object", "properties": ["color": ["type": ["string", "null"], "enum": ["red", "blue"]]],
    ]
    try assertSchemaInvariants(
      raw, validExamples: [#"{"color":"red"}"#], optionalExamples: [(#"{"color":null}"#, "{}")],
      invalidExamples: [#"{"color":"green"}"#],
    )
  }

  @Test("An unsupported output guide fails before credential lookup or HTTP")
  func unsupportedGuideBeforeAuthentication() async throws {
    let lookups = Mutex(0)
    let transport = StubHTTPTransport()
    let endpoint = RemoteEndpoint.openAI(
      authentication: .apiKey {
        lookups.withLock { $0 += 1 }
        return "unused"
      },
      transport: transport,
    )
    let session = LanguageModelSession(model: OpenAIResponsesModel(id: "test", endpoint: endpoint))
    do {
      try await session.respond(to: "Choose", generating: PreparedChoice.self)
      Issue.record("Expected the root union to be rejected")
    } catch LanguageModelError.unsupportedGenerationGuide(let guide) {
      #expect(guide.debugDescription.contains("anyOf"))
    }
    #expect(lookups.withLock { $0 } == 0)
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("Gemini prefixItems constrain individual positions; items only constrains the remaining elements")
  func tupleItems() throws {
    let raw: JSONObject = [
      "type": "array", "minItems": 2,
      "prefixItems": [["type": "string", "minLength": 2], ["type": "integer", "minimum": 1]],
      "items": ["type": "boolean"],
    ]
    try assertSchemaInvariants(
      raw,
      rejecting: [.strict],
      validExamples: [#"["AB",1]"#, #"["AB",2,true,false]"#],
      invalidExamples: [#"["A",1]"#, #"["AB",0]"#, #"["AB",2,"extra"]"#],
    )
    let gemini = try PreparedGenerationSchema(rawJSONObject: raw, encoding: .gemini)
    #expect(gemini.wireSchema["prefixItems"]?[0]?["description"] == "Minimum length: 2.")
    #expect(gemini.wireSchema["prefixItems"]?[1]?["minimum"] == 1)
    #expect(throws: GeneratedContent.ParsingError.self) { try gemini.validateOutput(#"["A",1]"#) }

    var fixed = raw
    fixed["items"] = false
    try assertSchemaInvariants(
      fixed, rejecting: [.strict],
      validExamples: [#"["AB",1]"#], invalidExamples: [#"["AB",1,true]"#],
    )
  }

  @Test("Preserve schema-valued additionalProperties outside strict objects and reject tuple-form items")
  func childSchemas() throws {
    let map: JSONObject = [
      "type": "object", "additionalProperties": ["type": "integer", "minimum": 1, "multipleOf": 2],
    ]
    try assertSchemaInvariants(
      map, rejecting: [.strict],
      validExamples: [#"{"extra":2}"#], invalidExamples: [#"{"extra":3}"#],
    )
    let gemini = try PreparedGenerationSchema(rawJSONObject: map, encoding: .gemini)
    let values = try #require(gemini.wireSchema["additionalProperties"])
    #expect(values["minimum"] == 1)
    #expect(values["description"] == "Must be a multiple of 2.")
    try assertSchemaInvariants(
      ["type": "array", "items": [["type": "integer"]]],
      rejecting: [.strict, .declared, .gemini],
    )
  }

  @Test("Sanitizes schema names: ASCII [A-Za-z0-9_-], trims underscores, empty fallback, 64-char truncation")
  func sanitizesSchemaNames() throws {
    func sanitized(_ name: String) throws -> String {
      try PreparedGenerationSchema(rawJSONObject: ["type": "object"], name: name).sanitizedName
    }
    #expect(try PreparedGenerationSchema(rawJSONObject: ["type": "object"]).sanitizedName == "structured_output")
    #expect(try sanitized("Order_V2-beta") == "Order_V2-beta")
    #expect(try sanitized("My.Module/Receipt (v1)!") == "My_Module_Receipt__v1")
    #expect(try sanitized("  你好_item  ") == "item")
    #expect(try sanitized("") == "structured_output")
    #expect(try sanitized("   ___   ") == "structured_output")
    #expect(try sanitized("🎉🚀") == "structured_output")

    let longName = String(repeating: "a", count: 80)
    let sanitizedLong = try sanitized(longName)
    #expect(sanitizedLong.count == 64)
    #expect(sanitizedLong == String(repeating: "a", count: 64))
  }

  @Test(
    "Validates const, enum, numeric bounds, multipleOf 1e-9 tolerance, Unicode scalar length, pattern, uniqueItems, oneOf, and 64-level circular $ref"
  )
  func validatesConstraintsAndEdgeCases() throws {
    let raw = try JSONObject.parse(
      #"""
      {
        "type": "object",
        "properties": {
          "kind": { "const": "receipt" },
          "currency": { "type": "string", "enum": ["CNY", "USD"] },
          "amount": { "type": "number", "exclusiveMinimum": 0, "exclusiveMaximum": 10000, "multipleOf": 0.1 },
          "code": { "type": "string", "minLength": 2, "maxLength": 4, "pattern": "^[A-Z你好👍]+$" },
          "choice": {
            "oneOf": [
              { "type": "integer", "maximum": 10 },
              { "type": "integer", "minimum": 5 }
            ]
          },
          "items": {
            "type": "array",
            "minItems": 1,
            "maxItems": 2,
            "uniqueItems": true,
            "items": { "$ref": "#/$defs/Item~1Entry" }
          },
          "note": { "type": "string" }
        },
        "required": ["kind", "currency", "amount", "code", "choice", "items"],
        "additionalProperties": false,
        "$defs": {
          "Item/Entry": {
            "type": "object",
            "properties": {
              "name": { "type": "string", "minLength": 1 }
            },
            "required": ["name"],
            "additionalProperties": false
          }
        }
      }
      """#)

    let prepared = try PreparedGenerationSchema(rawJSONObject: raw)

    // 0.3 / 0.1 exercises floating-point multipleOf 1e-9 tolerance; "A👍好" is 3 Unicode scalars;
    // choice=3 matches only first oneOf branch; optional note=null is tolerated.
    let validJSON =
      #"{"kind":"receipt","currency":"CNY","amount":0.3,"code":"A👍好","choice":3,"items":[{"name":"Coffee"}],"note":null}"#
    #expect(try prepared.validateOutput(validJSON) == validJSON)

    // Invalid JSON hitting multiple constraint paths including nested $ref item path
    let invalidJSON =
      #"{"kind":"invoice","currency":"EUR","amount":0.35,"code":"a","choice":7,"items":[{"name":""},{"name":""}],"extra":true}"#
    try assertSchemaInvariants(
      raw,
      optionalExamples: [
        (
          validJSON,
          #"{"kind":"receipt","currency":"CNY","amount":0.3,"code":"A👍好","choice":3,"items":[{"name":"Coffee"}]}"#,
        )
      ],
      invalidExamples: [invalidJSON],
    )
    do {
      try prepared.validateOutput(invalidJSON)
      Issue.record("Expected GeneratedContent.ParsingError")
    } catch {
      #expect(error.rawContent == invalidJSON)
      #expect(error.debugDescription.contains("$.kind"))
      #expect(error.debugDescription.contains("$.currency"))
      #expect(error.debugDescription.contains("$.amount"))
      #expect(error.debugDescription.contains("$.code"))
      #expect(error.debugDescription.contains("$.choice"))
      #expect(error.debugDescription.contains("$.items[0].name"))
      #expect(error.debugDescription.contains("$.items[1]"))
      #expect(error.debugDescription.contains("additionalProperties"))
      for literal in ["receipt", "CNY", "0.35", "^[A-Z", "$.extra"] {
        #expect(!error.debugDescription.contains(literal))
      }
    }

    // allOf & anyOf validation (including failure paths) and required null rejection
    let composite: JSONObject = [
      "type": .string("object"),
      "properties": .object([
        "bounded": .object([
          "allOf": .array([
            .object(["type": .string("integer"), "minimum": .integer(10)]),
            .object(["type": .string("integer"), "maximum": .integer(20)]),
          ])
        ]),
        "either": .object([
          "anyOf": .array([
            .object(["type": .string("string"), "minLength": .integer(2)]),
            .object(["type": .string("integer"), "minimum": .integer(1)]),
          ])
        ]),
      ]),
      "required": .array([.string("bounded"), .string("either")]),
    ]
    let compositeSchema = try PreparedGenerationSchema(rawJSONObject: composite, encoding: .jsonObject)
    try assertSchemaInvariants(
      composite,
      rejecting: [.strict, .gemini],
      validExamples: [
        #"{"bounded":15,"either":"ok"}"#,
        #"{"bounded":15,"either":2}"#,
      ],
      invalidExamples: [
        #"{"bounded":25,"either":"x"}"#,
        #"{"bounded":null,"either":"ok"}"#,
      ],
    )
    do {
      try compositeSchema.validateOutput(#"{"bounded":25,"either":"x"}"#)
      Issue.record("Expected GeneratedContent.ParsingError for allOf/anyOf violations")
    } catch {
      #expect(error.debugDescription.contains("$.bounded"))
      #expect(error.debugDescription.contains("$.either"))
    }
    do {
      try compositeSchema.validateOutput(#"{"bounded":null,"either":"ok"}"#)
      Issue.record("Expected GeneratedContent.ParsingError for null on required property")
    } catch {
      #expect(error.debugDescription.contains("$.bounded"))
    }

    // Unicode scalar count: "👍" is 1 scalar (UTF-16 count 2), "a\u{0301}" is 2 scalars (Character count 1)
    let scalarSchema: JSONObject = [
      "type": .string("object"),
      "properties": .object([
        "emoji": .object(["type": .string("string"), "minLength": .integer(1), "maxLength": .integer(1)]),
        "combining": .object(["type": .string("string"), "minLength": .integer(2), "maxLength": .integer(2)]),
      ]),
      "required": .array([.string("emoji"), .string("combining")]),
    ]
    try assertSchemaInvariants(
      scalarSchema,
      validExamples: ["{\"emoji\":\"👍\",\"combining\":\"a\u{0301}\"}"],
      invalidExamples: ["{\"emoji\":\"a\u{0301}\",\"combining\":\"👍\"}"],
    )

    // Invalid regex pattern produces ParsingError rather than crashing
    let badRegex: JSONObject = [
      "type": .string("object"),
      "properties": .object([
        "text": .object(["type": .string("string"), "pattern": .string("[unterminated")])
      ]),
      "required": .array([.string("text")]),
    ]
    let badRegexSchema = try PreparedGenerationSchema(rawJSONObject: badRegex)
    try assertSchemaInvariants(badRegex, invalidExamples: [#"{"text":"abc"}"#])
    do {
      try badRegexSchema.validateOutput(#"{"text":"abc"}"#)
      Issue.record("Expected GeneratedContent.ParsingError for invalid regex")
    } catch {
      #expect(error.debugDescription.contains("$.text"))
    }

    // Circular $ref terminates cleanly even beyond 64-level depth cap
    let recursiveRaw = try JSONObject.parse(
      #"""
      {
        "$ref": "#/$defs/Node",
        "$defs": {
          "Node": {
            "type": "object",
            "properties": {
              "next": {
                "anyOf": [
                  { "$ref": "#/$defs/Node" },
                  { "type": "null" }
                ]
              }
            },
            "required": ["next"]
          }
        }
      }
      """#)
    var deepJSON = "null"
    for _ in 0..<70 {
      deepJSON = #"{"next":\#(deepJSON)}"#
    }
    try assertSchemaInvariants(
      recursiveRaw,
      validExamples: [deepJSON, #"{"next":null}"#],
      invalidExamples: [#"{"next":123}"#],
    )

    // Object-valued `const` and `enum` hold opaque JSON data, not sub-schemas.
    let opaqueDataRaw = try JSONObject.parse(
      #"""
      {
        "type": "object",
        "properties": {
          "literalConst": {
            "const": { "$ref": "#/$defs/literal", "customKey": 1 }
          },
          "literalEnum": {
            "enum": [
              { "$ref": "#/$defs/literal", "customKey": 1 },
              { "definitions": { "x": 2 } }
            ]
          }
        },
        "required": ["literalConst", "literalEnum"]
      }
      """#)
    try assertSchemaInvariants(
      opaqueDataRaw,
      validExamples: [
        ##"{"literalConst":{"$ref":"#/$defs/literal","customKey":1},"literalEnum":{"definitions":{"x":2}}}"##
      ],
      invalidExamples: [
        ##"{"literalConst":{"$ref":"#/$defs/other","customKey":1},"literalEnum":{"definitions":{"x":2}}}"##
      ],
    )

    // Root-relative local `$ref` outside `$defs` (such as `#/properties/a`) resolves against the schema root.
    let siblingRefRaw = try JSONObject.parse(
      #"""
      {
        "type": "object",
        "properties": {
          "a": { "type": "string", "minLength": 2 },
          "b": { "$ref": "#/properties/a" }
        },
        "required": ["a", "b"]
      }
      """#)
    try assertSchemaInvariants(
      siblingRefRaw,
      validExamples: [#"{"a":"ok","b":"go"}"#],
      invalidExamples: [
        #"{"a":"ok","b":"x"}"#,
        #"{"a":"ok","b":123}"#,
      ],
    )
  }

  @Test("Only jsonObject strips fences, and it still rejects invalid output")
  func jsonObjectFencesEmptyAndMalformedOutputs() throws {
    let raw = try JSONObject.parse(
      #"""
      {
        "type": "object",
        "properties": {
          "title": { "type": "string", "minLength": 1 },
          "code": { "type": "string" },
          "count": { "type": "integer", "minimum": 1 }
        },
        "required": ["title", "count"],
        "additionalProperties": false
      }
      """#)
    let prepared = try PreparedGenerationSchema(rawJSONObject: raw)
    let prompted = try PreparedGenerationSchema(rawJSONObject: raw, encoding: .jsonObject)
    try assertSchemaInvariants(
      raw,
      validExamples: [#"{"title":"Snippet","code":"x","count":2}"#],
      optionalExamples: [(#"{"title":"Ok","code":null,"count":1}"#, #"{"title":"Ok","count":1}"#)],
      invalidExamples: [
        #"{"title":"Bad","code":null,"count":0}"#
      ],
    )

    // `.jsonObject` strips outer fence (LF and CRLF) and preserves inner backticks inside JSON string
    let lfFenced = "```json\n{\"title\":\"Snippet\",\"code\":\"```swift\\nlet x = 1\\n```\",\"count\":2}\n```"
    let lfResult = try prompted.validateOutput(lfFenced)
    #expect(lfResult == #"{"title":"Snippet","code":"```swift\nlet x = 1\n```","count":2}"#)

    let crlfFenced = "```json\r\n{\"title\":\"CRLF\",\"count\":3}\r\n```"
    let crlfResult = try prompted.validateOutput(crlfFenced)
    #expect(crlfResult == #"{"title":"CRLF","count":3}"#)

    // `.jsonObject` allows omitting optional `code`, while still enforcing `minimum: 1` on `count`
    do {
      try prompted.validateOutput("```\n{\"title\":\"Bad\",\"count\":0}\n```")
      Issue.record("Expected GeneratedContent.ParsingError")
    } catch {
      #expect(error.debugDescription.contains("$.count"))
    }

    for encoding in [
      PreparedGenerationSchema.Encoding.jsonSchema(), .jsonSchema(constraintEncoding: .descriptionHints), .gemini,
    ] {
      let output = try PreparedGenerationSchema(rawJSONObject: raw, encoding: encoding)
      #expect(throws: GeneratedContent.ParsingError.self) {
        try output.validateOutput("```json\n{\"title\":\"Ok\",\"count\":1}\n```")
      }
    }

    // Empty and whitespace-only outputs throw ParsingError with original rawContent
    for emptyInput in ["", "   \n\t  "] {
      do {
        try prepared.validateOutput(emptyInput)
        Issue.record("Expected empty output ParsingError")
      } catch {
        #expect(error.rawContent == emptyInput)
        #expect(error.debugDescription.lowercased().contains("empty"))
      }
    }
    do {
      let emptyFence = "```json\n   \n```"
      try prompted.validateOutput(emptyFence)
      Issue.record("Expected empty fenced output ParsingError")
    } catch {
      #expect(error.rawContent == "```json\n   \n```")
      #expect(error.debugDescription.lowercased().contains("empty"))
    }

    // Malformed JSON throws ParsingError with rawContent
    do {
      try prepared.validateOutput("{not valid json")
      Issue.record("Expected malformed JSON ParsingError")
    } catch {
      #expect(error.rawContent == "{not valid json")
    }

    let malformed = #"{"title":"Snippet","count":01}"#
    do {
      try prepared.validateOutput(malformed)
      Issue.record("Expected a malformed number")
    } catch {
      #expect(error.rawContent == malformed)
      #expect(!error.debugDescription.contains("Snippet"))
      #expect(error.debugDescription.contains("byte "))
    }
  }

  @Test("Prompts and non-strict tools preserve intersections; strict OpenAI and Gemini reject them")
  func preservesAllOfBranchIntersectionSemantics() throws {
    let raw: JSONObject = [
      "allOf": .array([
        .object([
          "type": .string("object"),
          "properties": .object([
            "a": .object(["type": .string("string")]),
            "choice": .object([
              "oneOf": .array([
                .object(["type": .string("string")]),
                .object(["type": .string("integer")]),
              ])
            ]),
          ]),
          "required": .array([.string("a"), .string("choice")]),
        ]),
        .object([
          "$ref": .string("#/definitions/Second~1Part")
        ]),
      ]),
      "definitions": .object([
        "Second/Part": .object([
          "type": .string("object"),
          "properties": .object(["b": .object(["type": .string("integer")])]),
          "required": .array([.string("b")]),
        ])
      ]),
    ]

    let prepared = try PreparedGenerationSchema(rawJSONObject: raw, encoding: .jsonObject)
    let intersection = try #require(prepared.wireSchema["allOf"]?.arrayValue)
    #expect(intersection.count == 2)
    #expect(intersection[0]["additionalProperties"] == nil)
    #expect(intersection[0]["properties"]?["choice"]?["oneOf"]?.arrayValue?.count == 2)
    #expect(intersection[1]["$ref"] == .string("#/$defs/Second~1Part"))
    // Referenced definition (including RFC 6901 escaped key) must omit `additionalProperties: false`
    #expect(prepared.wireSchema["$defs"]?["Second/Part"]?["additionalProperties"] == nil)

    let validated = try prepared.validateOutput(#"{"a":"ok","choice":"x","b":42}"#)
    #expect(validated == #"{"a":"ok","choice":"x","b":42}"#)
    try assertSchemaInvariants(
      raw,
      rejecting: [.strict, .gemini],
      validExamples: [#"{"a":"ok","choice":"x","b":42}"#],
      invalidExamples: [#"{"a":"ok","choice":"x"}"#],
    )

    // Parent object combining `properties` + `allOf` + nested `oneOf` inside `allOf`
    let parentAndNestedRaw: JSONObject = [
      "type": .string("object"),
      "properties": .object(["a": .object(["type": .string("string")])]),
      "required": .array([.string("a")]),
      "allOf": .array([
        .object([
          "oneOf": .array([
            .object([
              "type": .string("object"),
              "properties": .object(["b": .object(["type": .string("integer")])]),
              "required": .array([.string("b")]),
            ]),
            .object([
              "type": .string("object"),
              "properties": .object(["c": .object(["type": .string("boolean")])]),
              "required": .array([.string("c")]),
            ]),
          ])
        ])
      ]),
    ]
    let parentPrepared = try PreparedGenerationSchema(rawJSONObject: parentAndNestedRaw, encoding: .jsonObject)
    #expect(parentPrepared.wireSchema["additionalProperties"] == nil)
    let nestedOneOf = try #require(parentPrepared.wireSchema["allOf"]?[0]?["oneOf"]?.arrayValue)
    #expect(nestedOneOf.count == 2)
    #expect(nestedOneOf[0]["additionalProperties"] == nil)
    #expect(nestedOneOf[1]["additionalProperties"] == nil)
    try assertSchemaInvariants(
      parentAndNestedRaw,
      rejecting: [.strict, .gemini],
      validExamples: [
        #"{"a":"ok","b":7}"#,
        #"{"a":"ok","c":true}"#,
      ],
      invalidExamples: [#"{"a":"ok"}"#],
    )

    // Overlapping nested properties (`x.a` & `x.b`) across `allOf` branches must stay open,
    // while an explicit `additionalProperties: false` on an `allOf` branch is preserved.
    let nestedAllOfRaw: JSONObject = [
      "allOf": .array([
        .object([
          "type": .string("object"),
          "properties": .object([
            "x": .object([
              "type": .string("object"),
              "properties": .object(["a": .object(["type": .string("integer")])]),
              "required": .array([.string("a")]),
            ])
          ]),
          "required": .array([.string("x")]),
        ]),
        .object([
          "type": .string("object"),
          "additionalProperties": .bool(false),
          "properties": .object([
            "x": .object([
              "type": .string("object"),
              "properties": .object(["b": .object(["type": .string("integer")])]),
              "required": .array([.string("b")]),
            ])
          ]),
          "required": .array([.string("x")]),
        ]),
      ])
    ]
    let nestedPrepared = try PreparedGenerationSchema(
      rawJSONObject: nestedAllOfRaw, encoding: .jsonSchema(strict: false),
    )
    let nested = try #require(nestedPrepared.wireSchema["allOf"]?.arrayValue)
    #expect(nested[0]["additionalProperties"] == nil)
    #expect(nested[0]["properties"]?["x"]?["additionalProperties"] == nil)
    #expect(nested[1]["additionalProperties"] == .bool(false))
    #expect(nested[1]["properties"]?["x"]?["additionalProperties"] == nil)
    try assertSchemaInvariants(
      nestedAllOfRaw,
      rejecting: [.strict, .gemini],
      validExamples: [#"{"x":{"a":1,"b":2}}"#],
      invalidExamples: [#"{"x":{"a":1,"b":2},"extra":true}"#],
    )
    #expect(throws: GeneratedContent.ParsingError.self) {
      try validateWire(#"{"x":{"a":1,"b":2},"extra":true}"#, against: nestedPrepared.wireSchema)
    }

    // Optional properties inside `allOf` branches must not be forced into `required` or made nullable,
    // and typeless `required` / `additionalProperties` branches inside `allOf` must not be discarded.
    let typelessAndOptionalAllOfRaw: JSONObject = [
      "allOf": .array([
        .object([
          "type": .string("object"),
          "properties": .object([
            "a": .object(["type": .string("string")]),
            "opt": .object(["type": .string("integer")]),
            "extra": .object(["type": .string("string")]),
          ]),
          "required": .array([.string("a")]),
        ]),
        .object([
          "required": .array([.string("extra")])
        ]),
        .object([
          "additionalProperties": .bool(false),
          "properties": .object([
            "a": .object(["type": .string("string")]),
            "opt": .object(["type": .string("integer")]),
            "extra": .object(["type": .string("string")]),
          ]),
        ]),
      ])
    ]
    let typelessPrepared = try PreparedGenerationSchema(
      rawJSONObject: typelessAndOptionalAllOfRaw, encoding: .jsonObject,
    )
    try assertSchemaInvariants(
      typelessAndOptionalAllOfRaw,
      rejecting: [.strict, .gemini],
      validExamples: [#"{"a":"ok","extra":"yes"}"#],
      invalidExamples: [
        #"{"a":"ok"}"#,
        #"{"a":"ok","extra":"yes","bogus":1}"#,
      ],
    )
    let branches = try #require(typelessPrepared.wireSchema["allOf"]?.arrayValue)
    #expect(branches[0]["required"] == .array([.string("a")]))
    #expect(branches[0]["properties"]?["opt"]?["type"] == .string("integer"))
    #expect(branches[1]["required"] == .array([.string("extra")]))
    #expect(branches[2]["additionalProperties"] == .bool(false))

    #expect(throws: GeneratedContent.ParsingError.self) {
      try validateWire(#"{"a":"ok"}"#, against: typelessPrepared.wireSchema)
    }
    #expect(throws: GeneratedContent.ParsingError.self) {
      try validateWire(#"{"a":"ok","extra":"yes","bogus":1}"#, against: typelessPrepared.wireSchema)
    }

    // A root `$ref` needs its sibling definitions in every encoding.
    let rootRefRaw: JSONObject = [
      "$ref": .string("#/definitions/Payload"),
      "description": .string("Stripped root sibling"),
      "definitions": .object([
        "Payload": .object([
          "type": .string("object"),
          "properties": .object(["count": .object(["type": .string("integer"), "minimum": .integer(1)])]),
          "required": .array([.string("count")]),
        ])
      ]),
    ]
    let rootRefPrepared = try PreparedGenerationSchema(rawJSONObject: rootRefRaw, name: "RootRef")
    #expect(rootRefPrepared.wireSchema["$ref"] == .string("#/$defs/Payload"))
    #expect(rootRefPrepared.wireSchema["description"] == nil)
    #expect(rootRefPrepared.wireSchema["$defs"]?["Payload"]?["properties"]?["count"]?["minimum"] == .integer(1))
    for encoding in [PreparedGenerationSchema.Encoding.jsonSchema(constraintEncoding: .descriptionHints), .gemini] {
      let wire = try PreparedGenerationSchema(rawJSONObject: rootRefRaw, encoding: encoding).wireSchema
      #expect(wire["$ref"] == .string("#/$defs/Payload"))
      let count = try #require(wire["$defs"]?["Payload"]?["properties"]?["count"])
      #expect(count["minimum"] == (encoding == .gemini ? .integer(1) : nil))
    }
    try assertSchemaInvariants(
      rootRefRaw,
      validExamples: [#"{"count":2}"#],
      invalidExamples: [#"{"count":0}"#],
    )

    // Object-valued `additionalProperties` within an intersection still validates locally.
    let addPropsSchemaRaw: JSONObject = [
      "allOf": .array([
        .object([
          "type": .string("object"),
          "additionalProperties": .object(["type": .string("integer"), "minimum": .integer(1)]),
        ])
      ])
    ]
    let addPropsPrepared = try PreparedGenerationSchema(rawJSONObject: addPropsSchemaRaw, encoding: .jsonObject)
    #expect(addPropsPrepared.wireSchema["allOf"]?[0]?["additionalProperties"]?["minimum"] == 1)
    try assertSchemaInvariants(
      addPropsSchemaRaw,
      rejecting: [.strict, .gemini],
      validExamples: [#"{"extra":2}"#],
      invalidExamples: [#"{"extra":0}"#],
    )
  }

  @Test("JSONObject.isValidJSONObjectString accepts only valid top-level JSON objects")
  func validatesJSONObjectStrings() {
    #expect(JSONObject.isValidJSONObjectString("{}"))
    #expect(JSONObject.isValidJSONObjectString(#"{"a":1,"b":[true,null,"ok"]}"#))
    #expect(JSONObject.isValidJSONObjectString("  \n\t {\"nested\":{\"x\":42}} \r\n "))
    #expect(JSONObject.isValidJSONObjectString(#"{"text":"escaped \",} and ,] and \\"}"#))

    #expect(!JSONObject.isValidJSONObjectString(""))
    #expect(!JSONObject.isValidJSONObjectString("   \n\t  "))
    #expect(!JSONObject.isValidJSONObjectString("[]"))
    #expect(!JSONObject.isValidJSONObjectString("[1, 2, 3]"))
    #expect(!JSONObject.isValidJSONObjectString(#""hello""#))
    #expect(!JSONObject.isValidJSONObjectString("123"))
    #expect(!JSONObject.isValidJSONObjectString("true"))
    #expect(!JSONObject.isValidJSONObjectString("false"))
    #expect(!JSONObject.isValidJSONObjectString("null"))
    #expect(!JSONObject.isValidJSONObjectString(#"{"unterminated":1"#))
    #expect(!JSONObject.isValidJSONObjectString(#"{"a":1} trailing"#))
    #expect(!JSONObject.isValidJSONObjectString("{\"nested\":[{\"a\":1, \r\n}]}"))
    #expect(!JSONObject.isValidJSONObjectString(#"{"nested":["a\\", ]}"#))
    #expect(!JSONObject.isValidJSONObjectString("{'a':1}"))
    #expect(!JSONObject.isValidJSONObjectString("{a:1}"))
  }

  @Test("Wire JSON accepts a UTF-8 BOM but not UTF-16 or UTF-32")
  func wireJSONEncoding() throws {
    let text = #"{"id":9223372036854775807}"#
    let bytes = Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)
    #expect(try JSONObject.parse(bytes)["id"] == .integer(.max))
    #expect(try JSONDecoder().decode(JSONObject.self, from: bytes)["id"] == .integer(.max))
    for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian, .utf32LittleEndian, .utf32BigEndian] {
      let data = try #require(text.data(using: encoding))
      #expect(throws: JSONParsingError.self) { try JSONObject.parse(data) }
    }
  }

  @Test("JSON diagnostics report the byte offset without copying decoder text or payload keys")
  func decodingDiagnostics() {
    let cause = NSError(
      domain: NSCocoaErrorDomain, code: 3840,
      userInfo: [NSDebugDescriptionErrorKey: "Bad escape in private response", "NSJSONSerializationErrorIndex": 32],
    )
    let context = DecodingError.Context(
      codingPath: ["items".codingKey, 2.codingKey, "private-key".codingKey],
      debugDescription: "Invalid string from private account",
      underlyingError: cause,
    )
    let diagnostic = JSONParsingError(.dataCorrupted(context)).localizedDescription
    #expect(diagnostic.contains("byte 32"))
    #expect(!diagnostic.contains("private"))
  }

  private enum Shape {
    case strict, declared, gemini
  }

  private func validateWire(_ json: String, against schema: JSONObject) throws {
    _ = try PreparedGenerationSchema.validateOutput(json, against: .init(schema: schema, source: .wireSchema))
  }

  private func assertSchemaInvariants(
    _ original: JSONObject,
    rejecting: [Shape] = [],
    validExamples: [String] = [],
    optionalExamples: [(explicitNull: String, omitted: String)] = [],
    invalidExamples: [String] = [],
    checkEnvelope: Bool = false,
    sourceLocation: SourceLocation = #_sourceLocation,
  ) throws {
    let variants: [(PreparedGenerationSchema.Encoding, Shape)] = [
      (.jsonSchema(), .strict),
      (.jsonSchema(constraintEncoding: .descriptionHints), .strict),
      (.jsonSchema(strict: false), .declared),
      (.jsonSchema(strict: false, constraintEncoding: .descriptionHints), .declared),
      (.jsonObject, .declared),
      (.gemini, .gemini),
    ]
    for (encoding, shape) in variants {
      if rejecting.contains(shape) {
        #expect(throws: LanguageModelError.self, sourceLocation: sourceLocation) {
          try PreparedGenerationSchema(rawJSONObject: original, encoding: encoding)
        }
        continue
      }
      let prepared = try PreparedGenerationSchema(rawJSONObject: original, encoding: encoding)
      if checkEnvelope && shape == .strict {
        let output = try #require(try PreparedTurnSchemas(output: prepared).output)
        verifyLocalRefsResolve(output.wireSchema, tierLabel: "envelope \(encoding)", sourceLocation: sourceLocation)
        for example in validExamples {
          try output.validateOutput(example)
          try validateWire(#"{"value":\#(example)}"#, against: output.wireSchema)
        }
        for example in invalidExamples {
          #expect(throws: GeneratedContent.ParsingError.self, sourceLocation: sourceLocation) {
            try output.validateOutput(example)
          }
        }
      }
      let wire = prepared.wireSchema
      verifyLocalRefsResolve(wire, tierLabel: "\(encoding)", sourceLocation: sourceLocation)
      if !encoding.keepsAllConstraintKeywords {
        verifyProjectedKeywords(wire, for: shape, sourceLocation: sourceLocation)
      }
      for validExample in validExamples {
        try prepared.validateOutput(validExample)
        try validateWire(validExample, against: wire)
      }
      for (explicitNull, omitted) in optionalExamples {
        try prepared.validateOutput(explicitNull)
        try prepared.validateOutput(omitted)
        try validateWire(shape == .strict ? explicitNull : omitted, against: wire)
        #expect(throws: GeneratedContent.ParsingError.self, sourceLocation: sourceLocation) {
          try validateWire(shape == .strict ? omitted : explicitNull, against: wire)
        }
      }
      for invalidExample in invalidExamples {
        #expect(throws: GeneratedContent.ParsingError.self, sourceLocation: sourceLocation) {
          try prepared.validateOutput(invalidExample)
        }
      }
    }
  }

  private func verifyLocalRefsResolve(
    _ root: JSONObject,
    tierLabel: String,
    sourceLocation: SourceLocation,
  ) {
    func walk(_ node: JSONObject, path: String) {
      #expect(
        node["definitions"] == nil,
        "\(tierLabel) at \(path) contains residual 'definitions'",
        sourceLocation: sourceLocation,
      )

      if let ref = node["$ref"]?.stringValue {
        if ref == "#/definitions" || ref.hasPrefix("#/definitions/") {
          Issue.record(
            "\(tierLabel) at \(path) contains residual #/definitions/ pointer: \(ref)",
            sourceLocation: sourceLocation,
          )
        } else if ref.hasPrefix("#/") {
          let suffix = ref.dropFirst(2)
          let segments =
            suffix.isEmpty
            ? []
            : suffix.split(separator: "/", omittingEmptySubsequences: false).map { segment in
              String(segment)
                .replacingOccurrences(of: "~1", with: "/")
                .replacingOccurrences(of: "~0", with: "~")
            }
          var current: JSONValue = .object(root)
          var resolved = !segments.isEmpty
          for segment in segments {
            guard let next = current[segment] else {
              resolved = false
              break
            }
            current = next
          }
          #expect(
            resolved && current.objectValue != nil,
            "\(tierLabel) at \(path) has dangling local $ref '\(ref)'",
            sourceLocation: sourceLocation,
          )
        }
      }

      forEachChildSchema(in: node, path: path) { childObj, childPath in
        walk(childObj, path: childPath)
      }
    }

    walk(root, path: "$")
  }

  @Test("Preserves exact Int64 bounds above 2^53 during numeric validation")
  func preservesExactInt64BoundsAboveDoublePrecision() throws {
    let raw: JSONObject = [
      "type": .string("object"),
      "properties": .object([
        "id": .object([
          "type": .string("integer"),
          "minimum": .integer(9_007_199_254_740_993),
          "maximum": .integer(9_007_199_254_740_995),
        ]),
        "strictID": .object([
          "type": .string("integer"),
          "exclusiveMinimum": .integer(9_007_199_254_740_992),
          "exclusiveMaximum": .integer(9_007_199_254_740_996),
          "multipleOf": .integer(3),
        ]),
        "mixedBound": .object([
          "type": .string("integer"),
          "minimum": .double(9_007_199_254_740_992.0),
          "exclusiveMinimum": .double(9_007_199_254_740_992.0),
        ]),
      ]),
      "required": .array([.string("id"), .string("strictID"), .string("mixedBound")]),
    ]

    try assertSchemaInvariants(
      raw,
      validExamples: [
        #"{"id":9007199254740993,"strictID":9007199254740993,"mixedBound":9007199254740993}"#,
        #"{"id":9007199254740995,"strictID":9007199254740993,"mixedBound":9007199254740995}"#,
      ],
      invalidExamples: [
        // 9007199254740992 rounds to the exact same Double as 9007199254740993!
        #"{"id":9007199254740992,"strictID":9007199254740993,"mixedBound":9007199254740993}"#,
        // Decoding this fraction as Int64 can truncate it to the permitted multiple of three.
        #"{"id":9007199254740993,"strictID":9007199254740993.1,"mixedBound":9007199254740993}"#,
        // Even Decimal rounds the nonzero tail away.
        #"{"id":9007199254740993,"strictID":9007199254740993.00000000000000000000000000000000000000001,"mixedBound":9007199254740993}"#,
        #"{"id":9007199254740996,"strictID":9007199254740993,"mixedBound":9007199254740993}"#,
        #"{"id":9007199254740993,"strictID":9007199254740992,"mixedBound":9007199254740993}"#,
        #"{"id":9007199254740993,"strictID":9007199254740995,"mixedBound":9007199254740993}"#,
        #"{"id":9007199254740993,"strictID":9007199254740993,"mixedBound":9007199254740992}"#,
      ],
    )
  }

  @Test("Only mathematically integral decimal and exponent forms satisfy integer schemas")
  func integerSpellings() throws {
    try assertSchemaInvariants(
      ["type": "integer"],
      validExamples: ["1.0", "-3.00000000000000000000000000000000000000000", "1e3", "0.03e2", "300e-2", "0e-100"],
      invalidExamples: [
        "3.00000000000000001", "-3.00000000000000000000000000000000000000001",
        "300000000000000000000000000000000000000001e-41",
        "9223372036854775807.00000000000000000000000000000000000000001", "-9223372036854775809",
      ],
    )
  }

  @Test("Exact integer tokens survive nested decoding without changing strings or fractional numbers")
  func preciseNumberTokens() throws {
    let longInteger = "9007199254740992" + String(repeating: "0", count: 360) + "e-360"
    let fraction = "3.00000000000000000000000000000000000000001"
    let raw = #"{"text":"\"9007199254740993","ids":[\#(longInteger),9223372036854775807.0,\#(fraction)],"ids":[]}"#
    let decoded = try JSONObject.parse(raw)
    #expect(decoded["text"]?.stringValue == "\"9007199254740993")
    #expect(decoded["ids"]?[0] == .integer(9_007_199_254_740_992))
    #expect(decoded["ids"]?[1] == .integer(.max))
    #expect(decoded["ids"]?[2]?.encodedString() == fraction)
    #expect(decoded["ids"]?[2]?.int64Value == nil)
    try assertSchemaInvariants(["type": "number"], validExamples: [fraction])
  }

  @Test("Schema equality compares retained fractions by value without rounding", arguments: [16, 40])
  func retainedFractionEquality(zeroCount: Int) throws {
    let zeros = String(repeating: "0", count: zeroCount)
    let original = "3.\(zeros)1"
    let equivalent = [original + "0", "3\(zeros)1e-\(zeroCount + 1)", "0.3\(zeros)10E+1"]
    let distinct = ["3", "3.\(zeros)2", "-\(original)"]
    let value = try JSONValue.parse(original)
    let constraints: [JSONObject] = [["const": value], ["enum": .array([value])]]
    for constraint in constraints {
      try assertSchemaInvariants(
        constraint,
        validExamples: equivalent,
        invalidExamples: distinct,
      )
    }
    try assertSchemaInvariants(
      ["type": "array", "uniqueItems": true],
      validExamples: distinct.map { "[\(original),\($0)]" },
      invalidExamples: equivalent.map { "[\(original),\($0)]" },
    )
    for token in equivalent {
      #expect(try JSONValue.parse(token).encodedString() == token)
    }
  }

  private func verifyProjectedKeywords(
    _ node: JSONObject,
    for shape: Shape,
    sourceLocation: SourceLocation = #_sourceLocation,
  ) {
    var allowed: Set<String> = [
      "$defs", "$ref", "additionalProperties", "anyOf", "description", "enum", "items", "properties", "required",
      "title", "type",
    ]
    if shape == .gemini {
      allowed.formUnion(["minimum", "maximum", "minItems", "maxItems", "prefixItems", "format"])
    } else if shape == .declared {
      allowed.formUnion(["prefixItems", "oneOf", "allOf"])
    }
    for (key, _) in node {
      #expect(
        allowed.contains(key),
        "Unexpected keyword for \(shape): \(key)",
        sourceLocation: sourceLocation,
      )
    }
    forEachChildSchema(in: node) { childObj, _ in
      verifyProjectedKeywords(childObj, for: shape, sourceLocation: sourceLocation)
    }
  }

  private func forEachChildSchema(
    in node: JSONObject,
    path: String = "$",
    _ body: (JSONObject, String) -> Void,
  ) {
    for (key, value) in node {
      switch key {
      case "properties", "$defs", "definitions", "patternProperties", "dependentSchemas":
        if let dict = value.objectValue {
          for (childKey, child) in dict {
            if let childObj = child.objectValue {
              body(childObj, "\(path).\(key).\(childKey)")
            }
          }
        }
      case "items", "additionalProperties", "not", "if", "then", "else", "contains",
        "propertyNames", "unevaluatedItems", "unevaluatedProperties", "contentSchema":
        if let childObj = value.objectValue {
          body(childObj, "\(path).\(key)")
        } else if key == "items", let arr = value.arrayValue {
          for (idx, item) in arr.enumerated() {
            if let itemObj = item.objectValue {
              body(itemObj, "\(path).\(key)[\(idx)]")
            }
          }
        }
      case "allOf", "anyOf", "oneOf", "prefixItems":
        if let arr = value.arrayValue {
          for (idx, item) in arr.enumerated() {
            if let itemObj = item.objectValue {
              body(itemObj, "\(path).\(key)[\(idx)]")
            }
          }
        }
      default:
        // Leave data-bearing keywords (such as `const`, `enum`, `default`, `examples`) opaque.
        continue
      }
    }
  }
}
