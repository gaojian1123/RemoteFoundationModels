import Foundation
import FoundationModels
import Synchronization
import Testing
@testable import RemoteFoundationModels

@Generable
private struct PreparedReceiptSample {
  @Guide(description: "Merchant title")
  var merchant: String

  @Guide(description: "Total score from 1 to 10", .range(1...10))
  var score: Int

  @Guide(description: "Optional note")
  var note: String?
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

    init(configuration: Configuration) {
      self.configuration = configuration
    }

    nonisolated(nonsending) func respond(
      to request: LanguageModelExecutorGenerationRequest,
      model: SchemaCaptureModel,
      streamingInto channel: LanguageModelExecutorGenerationChannel,
    ) async throws {
      let bridged = try BridgedGenerationRequest(request)
      let prepared = try PreparedTurnSchemas(schema: bridged.schema, tools: bridged.options.effectiveTools)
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
  @Test("@Generable full lifecycle: strict, portable, jsonObject wire formats, validation, and equality")
  func generableFullLifecycle() throws {
    let prepared = try PreparedGenerationSchema(PreparedReceiptSample.generationSchema)
    let preparedAgain = try PreparedGenerationSchema(PreparedReceiptSample.generationSchema)
    #expect(prepared == preparedAgain)
    #expect(!prepared.sanitizedName.isEmpty)

    // Strict schema normalization
    let strict = prepared.strictSchema
    #expect(strict["x-order"] == nil)
    #expect(strict["$schema"] == nil)
    #expect(strict["additionalProperties"] == .bool(false))
    #expect(strict["properties"]?.objectValue?.keys == ["merchant", "score", "note"])
    #expect(strict["required"] == .array([.string("merchant"), .string("score"), .string("note")]))
    #expect(strict["properties"]?["score"]?["minimum"] == .integer(1))
    #expect(strict["properties"]?["score"]?["maximum"] == .integer(10))

    // Portable schema derived on demand from strictSchema
    let portable = prepared.portableSchema
    #expect(portable["properties"]?["score"]?["minimum"] == nil)
    #expect(portable["properties"]?["score"]?["maximum"] == nil)
    let scoreDesc = try #require(portable["properties"]?["score"]?["description"]?.stringValue)
    #expect(scoreDesc.contains("1"))
    #expect(scoreDesc.contains("10"))
    try assertSchemaInvariants(
      prepared,
      validExamples: [
        #"{"merchant":"Cafe","score":8,"note":null}"#,
        #"{"merchant":"Cafe","score":1,"note":"fresh"}"#,
      ],
      invalidExamples: [
        #"{"merchant":"Cafe","score":99,"note":null}"#
      ],
    )

    // WireFormat for all 3 tiers
    let strictWire = prepared.wireFormat()
    if case .jsonSchema(let name, let schema) = strictWire {
      #expect(name == prepared.sanitizedName)
      #expect(schema == strict)
    } else {
      Issue.record("Expected .jsonSchema for .strict tier")
    }
    #expect(strictWire.schema == strict)

    let portableWire = prepared.wireFormat(for: .portable)
    if case .jsonSchema(let name, let schema) = portableWire {
      #expect(name == prepared.sanitizedName)
      #expect(schema == portable)
    } else {
      Issue.record("Expected .jsonSchema for .portable tier")
    }
    #expect(portableWire.schema == portable)

    let jsonObjectWire = prepared.wireFormat(for: .jsonObject)
    if case .jsonObject(let schema, let instruction) = jsonObjectWire {
      #expect(schema == portable)
      #expect(instruction.lowercased().contains("json"))
      #expect(instruction.contains(portable.encodedString()))
    } else {
      Issue.record("Expected .jsonObject for .jsonObject tier")
    }
    #expect(jsonObjectWire.schema == portable)

    // Validation across tiers
    let validStrict = try prepared.validateOutput(#"  {"merchant":"Cafe","score":8,"note":null}  "#)
    #expect(validStrict == #"{"merchant":"Cafe","score":8,"note":null}"#)

    let validPortable = try prepared.validateOutput(
      #"{"merchant":"Cafe","score":1,"note":"fresh"}"#,
      for: .portable,
    )
    #expect(validPortable == #"{"merchant":"Cafe","score":1,"note":"fresh"}"#)

    // Tier 3 omits optional property and unwraps Markdown fence
    let validTier3 = try prepared.validateOutput(
      "```json\n{\"merchant\":\"Roastery\",\"score\":7}\n```",
      for: .jsonObject,
    )
    #expect(validTier3 == #"{"merchant":"Roastery","score":7}"#)

    // Violating @Guide(.range(1...10)) fails in ALL tiers against original rawSchema
    for tier in [PreparedGenerationSchema.Tier.strict, .portable, .jsonObject] {
      do {
        _ = try prepared.validateOutput(#"{"merchant":"Cafe","score":99,"note":null}"#, for: tier)
        Issue.record("Expected GeneratedContent.ParsingError for tier \(tier)")
      } catch {
        #expect(error.rawContent.contains("99"))
        #expect(error.debugDescription.contains("$.score"))
      }
    }
  }

  @Test("PreparedTurnSchemas handles request tool filtering (.disallowed), (schema:tools:), and direct init")
  func preparedTurnSchemasFilteringAndInitializers() async throws {
    // Default empty initializer
    let empty = PreparedTurnSchemas()
    #expect(empty.output == nil)
    #expect(empty.tools.isEmpty)
    #expect(empty.hasTools == false)

    // Explicit memberwise initializer
    let manualSchema = PreparedGenerationSchema(rawJSONObject: ["type": .string("object")], name: "Manual")
    let manual = PreparedTurnSchemas(
      output: manualSchema,
      tools: [.init(name: "ping", description: "Ping", parameters: manualSchema)],
    )
    #expect(manual.output == manualSchema)
    #expect(manual.hasTools == true)
    #expect(manual.tools.count == 1)

    // Real LanguageModelExecutorGenerationRequest via LanguageModelSession
    let model = SchemaCaptureModel(cannedResponse: #"{"merchant":"Blue Bottle","score":9,"note":null}"#)
    let session = LanguageModelSession(model: model, tools: [PreparedProbeTool()])

    _ = try await session.respond(to: "Structured with tools", generating: PreparedReceiptSample.self)
    _ = try await session.respond(
      to: "Structured with disallowed tools",
      generating: PreparedReceiptSample.self,
      options: GenerationOptions(toolCallingMode: .disallowed),
    )

    let textModel = SchemaCaptureModel(cannedResponse: "Hello")
    let textSession = LanguageModelSession(model: textModel, tools: [PreparedProbeTool()])
    _ = try await textSession.respond(to: "Plain text with tools")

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
    #expect(allowedTurn.tools[0].parameters.strictSchema["additionalProperties"] == .bool(false))
    #expect(allowedTurn.tools[0].parameters.strictSchema["properties"]?.objectValue?.keys == ["id", "locale"])
    try assertSchemaInvariants(
      allowedOutput,
      validExamples: [#"{"merchant":"Blue Bottle","score":9,"note":null}"#],
      invalidExamples: [#"{"merchant":"Blue Bottle","score":0,"note":null}"#],
    )
    try assertSchemaInvariants(
      allowedTurn.tools[0].parameters,
      validExamples: [
        #"{"id":"r-1","locale":null}"#,
        #"{"id":"r-1","locale":"en-US"}"#,
      ],
      invalidExamples: [#"{"locale":"en-US"}"#],
    )

    // Turn 2: toolCallingMode == .disallowed -> tools cleared while output preserved
    let disallowedTurn = structuredSnapshots[1].prepared
    #expect(disallowedTurn.output != nil)
    #expect(disallowedTurn.hasTools == false)
    #expect(disallowedTurn.tools.isEmpty)

    // Direct `init(schema:tools:)` mirrors Wave 2 bridged entry point without duplicate `.disallowed` logic
    let directWithTools = try PreparedTurnSchemas(
      schema: structuredSnapshots[0].rawSchema,
      tools: structuredSnapshots[0].rawTools,
    )
    #expect(directWithTools == allowedTurn)

    let directWithoutTools = try PreparedTurnSchemas(
      schema: structuredSnapshots[0].rawSchema,
      tools: [],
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
          },
          "emptyObj": {
            "type": "object"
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

    let prepared = PreparedGenerationSchema(rawJSONObject: raw, name: "StrictReceipt")
    let normalized = prepared.strictSchema

    #expect(normalized["$schema"] == nil)
    #expect(normalized["x-order"] == nil)
    #expect(normalized["definitions"] == nil)
    #expect(normalized["additionalProperties"] == .bool(false))

    let props = try #require(normalized["properties"]?.objectValue)
    #expect(props.keys == ["amount", "note", "category", "nested", "alreadyNullable", "emptyObj"])
    #expect(
      normalized["required"]
        == .array([
          .string("amount"),
          .string("note"),
          .string("category"),
          .string("nested"),
          .string("alreadyNullable"),
          .string("emptyObj"),
        ]))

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
      prepared,
      validExamples: [
        #"{"amount":10,"note":"lunch","category":"food","nested":{"label":"coffee","choice":"hot"},"alreadyNullable":null,"emptyObj":{}}"#,
        #"{"amount":1,"note":null,"category":null,"nested":null,"alreadyNullable":"ok","emptyObj":{}}"#,
      ],
      invalidExamples: [
        #"{"amount":0,"note":null,"category":"food","nested":null,"alreadyNullable":null,"emptyObj":{}}"#,
        #"{"amount":1,"note":"","category":"invalid","nested":null,"alreadyNullable":null,"emptyObj":{}}"#,
      ],
    )
  }

  @Test("portableSchema keeps exact 13 universal keywords and folds all constraint hints into description")
  func portableSchemaWhitelistAndConstraintHints() throws {
    #expect(PreparedGenerationSchema.portableKeywords.count == 13)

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

    let prepared = PreparedGenerationSchema(rawJSONObject: raw)
    let portable = prepared.portableSchema
    try assertSchemaInvariants(
      prepared,
      validExamples: [
        #"{"score":3,"email":"user@example.com","tags":["swift","ios"],"duplicatesAllowed":["a","a"]}"#
      ],
      invalidExamples: [
        #"{"score":0,"email":"user@example.com","tags":["swift"],"duplicatesAllowed":[]}"#,
        #"{"score":3,"email":"bad","tags":["a","a"],"duplicatesAllowed":[]}"#,
      ],
    )

    let scoreDesc = try #require(portable["properties"]?["score"]?["description"]?.stringValue)
    #expect(scoreDesc.hasPrefix("User rating."))
    #expect(scoreDesc.contains("Minimum value: 1."))
    #expect(scoreDesc.contains("Maximum value: 5."))
    #expect(scoreDesc.contains("Must be greater than 0."))
    #expect(scoreDesc.contains("Must be less than 6."))
    #expect(scoreDesc.contains("Must be a multiple of 1."))

    let emailDesc = try #require(portable["properties"]?["email"]?["description"]?.stringValue)
    #expect(emailDesc.contains("Minimum length: 5."))
    #expect(emailDesc.contains("Maximum length: 80."))
    #expect(emailDesc.contains("Must match pattern: ^[^@]+@[^@]+$."))
    #expect(emailDesc.contains("Format: email."))

    let tagsDesc = try #require(portable["properties"]?["tags"]?["description"]?.stringValue)
    #expect(tagsDesc.contains("Minimum items: 1."))
    #expect(tagsDesc.contains("Maximum items: 3."))
    #expect(tagsDesc.contains("Items must be unique."))

    let itemDesc = try #require(portable["properties"]?["tags"]?["items"]?["description"]?.stringValue)
    #expect(itemDesc.contains("Minimum length: 2."))
    #expect(itemDesc.contains("Maximum length: 20."))
    #expect(itemDesc.contains("^[a-z]+$"))

    // uniqueItems: false should not emit a uniqueness hint
    #expect(portable["properties"]?["duplicatesAllowed"]?["description"] == nil)
  }

  @Test("Sanitizes schema names: ASCII [A-Za-z0-9_-], trims underscores, empty fallback, 64-char truncation")
  func sanitizesSchemaNames() {
    let emptyObj: JSONObject = ["type": .string("object")]

    #expect(PreparedGenerationSchema(rawJSONObject: emptyObj).sanitizedName == "structured_output")
    #expect(PreparedGenerationSchema(rawJSONObject: emptyObj, name: "Order_V2-beta").sanitizedName == "Order_V2-beta")
    #expect(
      PreparedGenerationSchema(rawJSONObject: emptyObj, name: "My.Module/Receipt (v1)!").sanitizedName
        == "My_Module_Receipt__v1")
    #expect(PreparedGenerationSchema(rawJSONObject: emptyObj, name: "  你好_item  ").sanitizedName == "item")
    #expect(PreparedGenerationSchema(rawJSONObject: emptyObj, name: "").sanitizedName == "structured_output")
    #expect(PreparedGenerationSchema(rawJSONObject: emptyObj, name: "   ___   ").sanitizedName == "structured_output")
    #expect(PreparedGenerationSchema(rawJSONObject: emptyObj, name: "🎉🚀").sanitizedName == "structured_output")

    let longName = String(repeating: "a", count: 80)
    let sanitizedLong = PreparedGenerationSchema(rawJSONObject: emptyObj, name: longName).sanitizedName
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

    let prepared = PreparedGenerationSchema(rawJSONObject: raw)

    // 0.3 / 0.1 exercises floating-point multipleOf 1e-9 tolerance; "A👍好" is 3 Unicode scalars;
    // choice=3 matches only first oneOf branch; optional note=null is tolerated.
    let validJSON =
      #"{"kind":"receipt","currency":"CNY","amount":0.3,"code":"A👍好","choice":3,"items":[{"name":"Coffee"}],"note":null}"#
    #expect(try prepared.validateOutput(validJSON) == validJSON)

    // Invalid JSON hitting multiple constraint paths including nested $ref item path
    let invalidJSON =
      #"{"kind":"invoice","currency":"EUR","amount":0.35,"code":"a","choice":7,"items":[{"name":""},{"name":""}],"extra":true}"#
    try assertSchemaInvariants(prepared, validExamples: [validJSON], invalidExamples: [invalidJSON])
    do {
      _ = try prepared.validateOutput(invalidJSON)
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
      #expect(error.debugDescription.contains("$.extra"))
    }

    // allOf & anyOf validation (including failure paths) and required null rejection
    let compositeSchema = PreparedGenerationSchema(
      rawJSONObject: [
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
      ])
    try assertSchemaInvariants(
      compositeSchema,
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
      _ = try compositeSchema.validateOutput(#"{"bounded":25,"either":"x"}"#)
      Issue.record("Expected GeneratedContent.ParsingError for allOf/anyOf violations")
    } catch {
      #expect(error.debugDescription.contains("$.bounded"))
      #expect(error.debugDescription.contains("$.either"))
    }
    do {
      _ = try compositeSchema.validateOutput(#"{"bounded":null,"either":"ok"}"#)
      Issue.record("Expected GeneratedContent.ParsingError for null on required property")
    } catch {
      #expect(error.debugDescription.contains("$.bounded"))
    }

    // Unicode scalar count: "👍" is 1 scalar (UTF-16 count 2), "a\u{0301}" is 2 scalars (Character count 1)
    let scalarSchema = PreparedGenerationSchema(
      rawJSONObject: [
        "type": .string("object"),
        "properties": .object([
          "emoji": .object(["type": .string("string"), "minLength": .integer(1), "maxLength": .integer(1)]),
          "combining": .object(["type": .string("string"), "minLength": .integer(2), "maxLength": .integer(2)]),
        ]),
        "required": .array([.string("emoji"), .string("combining")]),
      ])
    try assertSchemaInvariants(
      scalarSchema,
      validExamples: ["{\"emoji\":\"👍\",\"combining\":\"a\u{0301}\"}"],
      invalidExamples: ["{\"emoji\":\"a\u{0301}\",\"combining\":\"👍\"}"],
    )

    // Invalid regex pattern produces ParsingError rather than crashing
    let badRegexSchema = PreparedGenerationSchema(
      rawJSONObject: [
        "type": .string("object"),
        "properties": .object([
          "text": .object(["type": .string("string"), "pattern": .string("[unterminated")])
        ]),
        "required": .array([.string("text")]),
      ])
    try assertSchemaInvariants(badRegexSchema, invalidExamples: [#"{"text":"abc"}"#])
    do {
      _ = try badRegexSchema.validateOutput(#"{"text":"abc"}"#)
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
    let recursive = PreparedGenerationSchema(rawJSONObject: recursiveRaw)
    var deepJSON = "null"
    for _ in 0..<70 {
      deepJSON = #"{"next":\#(deepJSON)}"#
    }
    try assertSchemaInvariants(
      recursive,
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
    let opaqueDataSchema = PreparedGenerationSchema(rawJSONObject: opaqueDataRaw)
    try assertSchemaInvariants(
      opaqueDataSchema,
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
    let siblingRefSchema = PreparedGenerationSchema(rawJSONObject: siblingRefRaw)
    try assertSchemaInvariants(
      siblingRefSchema,
      validExamples: [#"{"a":"ok","b":"go"}"#],
      invalidExamples: [
        #"{"a":"ok","b":"x"}"#,
        #"{"a":"ok","b":123}"#,
      ],
    )
  }

  @Test("Tier 3 fence stripping, strict/portable fence rejection, optional omission, empty and malformed outputs")
  func tier3FencesEmptyAndMalformedOutputs() throws {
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
    let prepared = PreparedGenerationSchema(rawJSONObject: raw)
    try assertSchemaInvariants(
      prepared,
      validExamples: [
        #"{"title":"Ok","code":null,"count":1}"#,
        #"{"title":"Snippet","code":"x","count":2}"#,
      ],
      invalidExamples: [
        #"{"title":"Bad","code":null,"count":0}"#
      ],
    )

    // Tier 3 strips outer fence (LF and CRLF) and preserves inner backticks inside JSON string
    let lfFenced = "```json\n{\"title\":\"Snippet\",\"code\":\"```swift\\nlet x = 1\\n```\",\"count\":2}\n```"
    let lfResult = try prepared.validateOutput(lfFenced, for: .jsonObject)
    #expect(lfResult == #"{"title":"Snippet","code":"```swift\nlet x = 1\n```","count":2}"#)

    let crlfFenced = "```json\r\n{\"title\":\"CRLF\",\"count\":3}\r\n```"
    let crlfResult = try prepared.validateOutput(crlfFenced, for: .jsonObject)
    #expect(crlfResult == #"{"title":"CRLF","count":3}"#)

    // Tier 3 allows omitting optional `code`, while still enforcing `minimum: 1` on `count`
    do {
      _ = try prepared.validateOutput("```\n{\"title\":\"Bad\",\"count\":0}\n```", for: .jsonObject)
      Issue.record("Expected GeneratedContent.ParsingError")
    } catch {
      #expect(error.debugDescription.contains("$.count"))
    }

    // Strict and portable tiers MUST NOT strip Markdown fences
    for tier in [PreparedGenerationSchema.Tier.strict, .portable] {
      #expect(throws: GeneratedContent.ParsingError.self) {
        _ = try prepared.validateOutput("```json\n{\"title\":\"Ok\",\"count\":1}\n```", for: tier)
      }
    }

    // Empty and whitespace-only outputs throw ParsingError with original rawContent
    for emptyInput in ["", "   \n\t  "] {
      do {
        _ = try prepared.validateOutput(emptyInput)
        Issue.record("Expected empty output ParsingError")
      } catch {
        #expect(error.rawContent == emptyInput)
        #expect(error.debugDescription.lowercased().contains("empty"))
      }
    }
    do {
      let emptyFence = "```json\n   \n```"
      _ = try prepared.validateOutput(emptyFence, for: .jsonObject)
      Issue.record("Expected empty fenced output ParsingError")
    } catch {
      #expect(error.rawContent == "```json\n   \n```")
      #expect(error.debugDescription.lowercased().contains("empty"))
    }

    // Malformed JSON throws ParsingError with rawContent
    do {
      _ = try prepared.validateOutput("{not valid json")
      Issue.record("Expected malformed JSON ParsingError")
    } catch {
      #expect(error.rawContent == "{not valid json")
    }
  }

  @Test("Anthropic folds unsupported bounds without losing supported keywords, names or original validation")
  func anthropicSchemaConstraints() throws {
    let schema = PreparedGenerationSchema(
      rawJSONObject: [
        "type": "object", "required": ["minimum"],
        "properties": [
          "minimum": ["type": "array", "minItems": 2, "maxItems": 4, "items": ["$ref": "#/$defs/item"]],
          "optional": ["type": "array", "minItems": 0, "items": ["type": "number", "minimum": 2]],
        ],
        "$defs": ["item": ["type": "string", "description": "Name", "minLength": 3, "pattern": "^[a-z]+$"]],
      ], name: "Bounded",
    )
    let wire = schema.anthropicSchema
    let item = try #require(wire["$defs"]?["item"]?.objectValue)
    #expect(item["pattern"] == "^[a-z]+$" && item["minLength"] == nil)
    #expect(item["description"]?.stringValue == "Name Minimum length: 3.")
    #expect(wire["properties"]?["minimum"]?["minItems"] == nil)
    #expect(wire["properties"]?["minimum"]?["description"]?.stringValue?.contains("Minimum items: 2.") == true)
    #expect(wire["properties"]?["optional"]?["minItems"] == 0)
    #expect(wire["properties"]?["optional"]?["items"]?["minimum"] == nil)
    #expect(wire["required"] == ["minimum"])
    #expect(wire["properties"]?["optional"]?["type"] == "array")
    try assertSchemaInvariants(
      schema, validExamples: [#"{"minimum":["abc","def"],"optional":[]}"#],
      invalidExamples: [#"{"minimum":["abc"],"optional":[]}"#],
    )
  }

  @Test("Messages keeps nested optional fields out of the union budget without changing OpenAI strict schemas")
  func anthropicOptionalFields() throws {
    let fields = JSONObject((0..<17).map { ("field\($0)", JSONValue.object(["type": "string"])) })
    let prepared = PreparedGenerationSchema(rawJSONObject: [
      "type": "object", "required": ["rows"],
      "properties": ["rows": ["type": "array", "items": ["$ref": "#/$defs/row"]]],
      "$defs": ["row": ["type": "object", "properties": .object(fields)]],
    ])
    let row = try #require(prepared.anthropicSchema["$defs"]?["row"])
    #expect(row["required"] == [])
    #expect(row["properties"] == .object(fields))
    let messages = PreparedGenerationSchema(rawJSONObject: prepared.anthropicSchema)
    try messages.validateOutput(#"{"rows":[{"field0":"one"}]}"#)
    #expect(prepared.strictSchema["$defs"]?["row"]?["required"]?.arrayValue?.count == 17)
    #expect(prepared.strictSchema["$defs"]?["row"]?["properties"]?["field0"]?["type"] == ["string", "null"])
    try assertSchemaInvariants(prepared, validExamples: [#"{"rows":[]}"#], invalidExamples: ["{}"])
  }

  @Test("Three-state HTTP 400 rejection classification matrix including format disambiguation")
  func classifiesRejectionsAccurately() {
    for message in [
      "output_config.format.schema: format is not supported",
      "Unsupported regex feature in pattern field",
      "Invalid regex in pattern field",
    ] {
      #expect(
        PreparedGenerationSchema.classifyRejection(
          statusCode: 400, message: message, requiresExplicitConstraint: true,
        ) == .constraintUnsupported, "\(message)",
      )
    }
    for reason in ["not supported", "not permitted", "not allowed"] {
      #expect(
        PreparedGenerationSchema.classifyRejection(
          statusCode: 400, message: "output_config.format.schema: pattern is \(reason)",
          requiresExplicitConstraint: true,
        ) == .constraintUnsupported)
    }
    // 1. Specific constraint unsupported -> .constraintUnsupported
    let constraintCases: [(String, String?)] = [
      ("output_config.format.schema: pattern is not supported", nil),
      ("tools[0].input_schema: minimum is not supported", nil),
      ("Invalid schema for response_format: 'minimum' is not supported in strict mode.", "invalid_request_error"),
      ("Unsupported json_schema keyword: minimum is not supported", nil),
      ("Unsupported schema keyword: minimum is not supported in response_format", "invalid_request"),
      ("Invalid schema: minimum is not supported", nil),
      // Real `"format"` constraint inside `response_format` / `text.format` survives stripping
      ("response_format error: string 'format' is not supported", nil),
      ("text.format schema validation: format 'email' is not valid", nil),
      ("Unrecognized keyword: pattern in json_schema", nil),
      ("Unknown keyword 'x-order' in response_format", nil),
      ("oneOf is not permitted in strict mode", nil),
      ("exclusiveMinimum is unsupported", nil),
      ("exclusiveMaximum does not support float", nil),
      ("minItems cannot use non-zero bound", nil),
      ("maxItems is not allowed", nil),
      ("minLength is not supported", nil),
      ("maxLength is not supported", nil),
      ("multipleOf is not supported", nil),
      ("uniqueItems is not supported", nil),
      ("additionalProperties is not supported", nil),
      // Generic schema rejection without whole-format markers
      ("Invalid schema: schema is not supported", "invalid_request"),
      ("Validation rule is not supported", "invalid_schema_error"),
    ]
    for (message, code) in constraintCases {
      #expect(
        PreparedGenerationSchema.classifyRejection(statusCode: 400, message: message, providerCode: code)
          == .constraintUnsupported,
        "Expected .constraintUnsupported for: \(message)",
      )
    }

    // 2. Whole format unsupported -> .wholeFormatUnsupported
    let wholeFormatCases: [String] = [
      "output_config.format is not supported",
      // Disambiguation: `"format"` inside `response_format` / `text.format` MUST NOT be misclassified as constraintUnsupported
      "response_format json_schema is not supported",
      "text.format json_schema is not supported",
      "Invalid response_format parameter",
      "Invalid text.format type: json_schema",
      "Structured output is unavailable on this model",
      "Structured outputs are not supported by this model",
      "This model only supports json_object for response_format",
      "text.format is unavailable for this deployment",
      "json_schema is not allowed for this endpoint",
      "Invalid schema for response_format",
    ]
    for message in wholeFormatCases {
      #expect(
        PreparedGenerationSchema.classifyRejection(statusCode: 400, message: message) == .wholeFormatUnsupported,
        "Expected .wholeFormatUnsupported for: \(message)",
      )
    }

    // 3. Non-400 status codes -> always .unrelated
    for status in [200, 401, 403, 404, 422, 429, 500, 503] {
      #expect(
        PreparedGenerationSchema.classifyRejection(
          statusCode: status,
          message: "minimum is not supported",
        ) == .unrelated)
      #expect(
        PreparedGenerationSchema.classifyRejection(
          statusCode: status,
          message: "response_format json_schema is not supported",
        ) == .unrelated)
    }

    // 4. Unrelated HTTP 400 errors -> .unrelated (including prose containing "information", image format, and token limits)
    let unrelatedCases: [(String, String?)] = [
      ("Unsupported parameter output_config.effort", nil),
      ("tools[0].strict is not supported", nil),
      ("Invalid API key provided.", "invalid_api_key"),
      ("Unsupported parameter: max_completion_tokens", nil),
      ("Invalid parameter 'max_completion_tokens': maximum allowed is 4096, value is not valid", nil),
      ("Unsupported image format", nil),
      ("Unsupported value: temperature is not supported", nil),
      ("Unsupported parameter 'temperature'. For more information, see the documentation.", nil),
      ("Invalid tools parameter: strict is not supported", nil),
      ("response_format json_schema accepted", nil),
      ("minimum value configured to 1", nil),
    ]
    for (message, code) in unrelatedCases {
      #expect(
        PreparedGenerationSchema.classifyRejection(statusCode: 400, message: message, providerCode: code) == .unrelated,
        "Expected .unrelated for: \(message)",
      )
    }

    // Whole-format rejections mentioning "information", "output format", or "json_schema" + "format"
    // must NOT false-match standalone "format" or "schema"
    #expect(
      PreparedGenerationSchema.classifyRejection(
        statusCode: 400,
        message: "response_format json_schema is not supported. For more information, see docs.",
      ) == .wholeFormatUnsupported)
    #expect(
      PreparedGenerationSchema.classifyRejection(
        statusCode: 400,
        message: "The output format 'json_schema' is not supported",
      ) == .wholeFormatUnsupported)
    #expect(
      PreparedGenerationSchema.classifyRejection(
        statusCode: 400,
        message: "This model does not support the json_schema format",
      ) == .wholeFormatUnsupported)
    #expect(
      PreparedGenerationSchema.classifyRejection(
        statusCode: 400,
        message: "Unsupported format: json_schema",
      ) == .wholeFormatUnsupported)

    // Standalone "format" keyword rejection & explicit "unknown/unrecognized keyword" signals map to .constraintUnsupported
    #expect(
      PreparedGenerationSchema.classifyRejection(
        statusCode: 400,
        message: "Schema constraint 'format' is not supported for this model.",
      ) == .constraintUnsupported)
    #expect(
      PreparedGenerationSchema.classifyRejection(
        statusCode: 400,
        message: "Unknown keyword 'minimum'",
      ) == .constraintUnsupported)
    #expect(
      PreparedGenerationSchema.classifyRejection(
        statusCode: 400,
        message: "Unrecognized keyword: pattern",
      ) == .constraintUnsupported)
  }

  @Test(
    "Preserves allOf object branch intersection semantics while normalizing $ref pointers and nested oneOf inside allOf"
  )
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

    let prepared = PreparedGenerationSchema(rawJSONObject: raw, name: "AllOfIntersection")
    let strictBranches = try #require(prepared.strictSchema["allOf"]?.arrayValue)
    #expect(strictBranches.count == 2)
    #expect(strictBranches[0]["additionalProperties"] == nil)
    #expect(strictBranches[0]["properties"]?["choice"]?["anyOf"]?.arrayValue?.count == 2)
    #expect(strictBranches[0]["properties"]?["choice"]?["oneOf"] == nil)
    #expect(strictBranches[1]["$ref"] == .string("#/$defs/Second~1Part"))
    // Referenced definition (including RFC 6901 escaped key) must omit `additionalProperties: false`
    #expect(prepared.strictSchema["$defs"]?["Second/Part"]?["additionalProperties"] == nil)

    let portableBranches = try #require(prepared.portableSchema["allOf"]?.arrayValue)
    #expect(portableBranches.count == 2)
    #expect(portableBranches[0]["additionalProperties"] == nil)
    #expect(portableBranches[0]["properties"]?["choice"]?["anyOf"]?.arrayValue?.count == 2)
    #expect(portableBranches[1]["$ref"] == .string("#/$defs/Second~1Part"))
    #expect(prepared.portableSchema["$defs"]?["Second/Part"]?["additionalProperties"] == nil)

    let validated = try prepared.validateOutput(#"{"a":"ok","choice":"x","b":42}"#, for: .strict)
    #expect(validated == #"{"a":"ok","choice":"x","b":42}"#)
    try assertSchemaInvariants(
      prepared,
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
    let parentPrepared = PreparedGenerationSchema(rawJSONObject: parentAndNestedRaw, name: "ParentAllOf")
    #expect(parentPrepared.strictSchema["additionalProperties"] == nil)
    let nestedAnyOf = try #require(parentPrepared.strictSchema["allOf"]?[0]?["anyOf"]?.arrayValue)
    #expect(nestedAnyOf.count == 2)
    #expect(nestedAnyOf[0]["additionalProperties"] == nil)
    #expect(nestedAnyOf[1]["additionalProperties"] == nil)
    try assertSchemaInvariants(
      parentPrepared,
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
    let nestedPrepared = PreparedGenerationSchema(rawJSONObject: nestedAllOfRaw, name: "NestedAllOf")
    let nestedStrict = try #require(nestedPrepared.strictSchema["allOf"]?.arrayValue)
    #expect(nestedStrict[0]["additionalProperties"] == nil)
    #expect(nestedStrict[0]["properties"]?["x"]?["additionalProperties"] == nil)
    #expect(nestedStrict[1]["additionalProperties"] == .bool(false))
    #expect(nestedStrict[1]["properties"]?["x"]?["additionalProperties"] == nil)
    try assertSchemaInvariants(
      nestedPrepared,
      validExamples: [#"{"x":{"a":1,"b":2}}"#],
      invalidExamples: [#"{"x":{"a":1,"b":2},"extra":true}"#],
    )
    let nestedWireValidator = PreparedGenerationSchema(rawJSONObject: nestedPrepared.strictSchema, name: "WireCheck3")
    #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try nestedWireValidator.validateOutput(#"{"x":{"a":1,"b":2},"extra":true}"#, for: .strict)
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
    let typelessPrepared = PreparedGenerationSchema(rawJSONObject: typelessAndOptionalAllOfRaw, name: "TypelessAllOf")
    try assertSchemaInvariants(
      typelessPrepared,
      validExamples: [#"{"a":"ok","extra":"yes"}"#],
      invalidExamples: [
        #"{"a":"ok"}"#,
        #"{"a":"ok","extra":"yes","bogus":1}"#,
      ],
    )
    for tierSchema in [typelessPrepared.strictSchema, typelessPrepared.portableSchema] {
      let branches = try #require(tierSchema["allOf"]?.arrayValue)
      #expect(branches[0]["required"] == .array([.string("a")]))
      #expect(branches[0]["properties"]?["opt"]?["type"] == .string("integer"))
      #expect(branches[1]["required"] == .array([.string("extra")]))
      #expect(branches[2]["additionalProperties"] == .bool(false))

      let wireValidator = PreparedGenerationSchema(rawJSONObject: tierSchema, name: "WireCheckTypeless")
      // Invalid: missing typeless `required: ["extra"]`
      #expect(throws: GeneratedContent.ParsingError.self) {
        _ = try wireValidator.validateOutput(#"{"a":"ok"}"#, for: .strict)
      }
      // Invalid: extra key violates `additionalProperties: false` branch
      #expect(throws: GeneratedContent.ParsingError.self) {
        _ = try wireValidator.validateOutput(#"{"a":"ok","extra":"yes","bogus":1}"#, for: .strict)
      }
    }

    // Root schema with `$ref` + sibling `definitions` must preserve normalized `$defs` in both tiers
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
    let rootRefPrepared = PreparedGenerationSchema(rawJSONObject: rootRefRaw, name: "RootRef")
    #expect(rootRefPrepared.strictSchema["$ref"] == .string("#/$defs/Payload"))
    #expect(rootRefPrepared.strictSchema["description"] == nil)
    #expect(rootRefPrepared.strictSchema["$defs"]?["Payload"]?["properties"]?["count"]?["minimum"] == .integer(1))
    #expect(rootRefPrepared.portableSchema["$ref"] == .string("#/$defs/Payload"))
    #expect(rootRefPrepared.portableSchema["$defs"]?["Payload"]?["properties"]?["count"]?["minimum"] == nil)
    try assertSchemaInvariants(
      rootRefPrepared,
      validExamples: [#"{"count":2}"#],
      invalidExamples: [#"{"count":0}"#],
    )

    // Object-valued `additionalProperties` preserved in `allOf` must also downgrade recursively in `portableSchema`
    let addPropsSchemaRaw: JSONObject = [
      "allOf": .array([
        .object([
          "type": .string("object"),
          "additionalProperties": .object(["type": .string("integer"), "minimum": .integer(1)]),
        ])
      ])
    ]
    let addPropsPrepared = PreparedGenerationSchema(rawJSONObject: addPropsSchemaRaw, name: "AddPropsAllOf")
    let portableAddProps = addPropsPrepared.portableSchema["allOf"]?[0]?["additionalProperties"]?.objectValue
    #expect(portableAddProps?["minimum"] == nil)
    #expect(portableAddProps?["description"]?.stringValue?.contains("Minimum value: 1.") == true)
    try assertSchemaInvariants(
      addPropsPrepared,
      validExamples: [#"{"extra":2}"#],
      invalidExamples: [#"{"extra":0}"#],
    )
    _ = try addPropsPrepared.validateOutput(#"{"extra":2}"#, for: .portable)
    #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try addPropsPrepared.validateOutput(#"{"extra":0}"#, for: .portable)
    }
  }

  @Test("JSONObject.isValidJSONObjectString accepts only valid top-level JSON objects")
  func validatesJSONObjectStrings() {
    #expect(JSONObject.isValidJSONObjectString("{}"))
    #expect(JSONObject.isValidJSONObjectString(#"{"a":1,"b":[true,null,"ok"]}"#))
    #expect(JSONObject.isValidJSONObjectString("  \n\t {\"nested\":{\"x\":42}} \r\n "))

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
    #expect(!JSONObject.isValidJSONObjectString("{'a':1}"))
    #expect(!JSONObject.isValidJSONObjectString("{a:1}"))
  }

  private func assertSchemaInvariants(
    _ prepared: PreparedGenerationSchema,
    validExamples: [String] = [],
    invalidExamples: [String] = [],
    sourceLocation: SourceLocation = #_sourceLocation,
  ) throws {
    let projections = [
      ("strictSchema", prepared.strictSchema),
      ("portableSchema", prepared.portableSchema),
      ("anthropicSchema", prepared.anthropicSchema),
    ]
    verifyOnlyPortableKeywords(prepared.portableSchema, sourceLocation: sourceLocation)
    for (label, wire) in projections {
      verifyLocalRefsResolve(wire, tierLabel: label, sourceLocation: sourceLocation)
      let validator = PreparedGenerationSchema(rawJSONObject: wire, name: prepared.sanitizedName)
      for example in validExamples {
        _ = try validator.validateOutput(example, for: .strict)
      }
    }
    for validExample in validExamples {
      _ = try prepared.validateOutput(validExample, for: .strict)
    }

    for invalidExample in invalidExamples {
      #expect(throws: GeneratedContent.ParsingError.self, sourceLocation: sourceLocation) {
        _ = try prepared.validateOutput(invalidExample, for: .strict)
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

  private func verifyOnlyPortableKeywords(
    _ node: JSONObject,
    sourceLocation: SourceLocation = #_sourceLocation,
  ) {
    let allowed = PreparedGenerationSchema.portableKeywords
    for (key, _) in node {
      #expect(
        allowed.contains(key),
        "Unexpected non-portable keyword: \(key)",
        sourceLocation: sourceLocation,
      )
    }
    forEachChildSchema(in: node) { childObj, _ in
      verifyOnlyPortableKeywords(childObj, sourceLocation: sourceLocation)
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
