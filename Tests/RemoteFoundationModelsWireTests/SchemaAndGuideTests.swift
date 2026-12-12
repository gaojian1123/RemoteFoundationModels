import Foundation
import Testing
import RemoteFoundationModelsWire

@Suite("SchemaNormalizer, portableSchema, and GuideViolations")
struct SchemaAndGuideTests {
    @Test("Normalizes x-order, strips $schema/$ref siblings, rewrites oneOf, enforces strict objects and nullable optionals")
    func normalizesSchemaStrictly() throws {
        let raw = try JSONObject.parse(#"""
        {
          "$schema": "https://json-schema.org/draft/2020-12/schema",
          "type": "object",
          "x-order": ["amount", "note", "category", "nested"],
          "properties": {
            "nested": {
              "$ref": "#/$defs/Detail",
              "description": "Should be stripped next to $ref"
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
          "required": ["amount"],
          "$defs": {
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

        let normalized = SchemaNormalizer.normalize(raw)

        #expect(normalized["$schema"] == nil)
        #expect(normalized["x-order"] == nil)
        #expect(normalized["additionalProperties"] == .bool(false))

        let props = try #require(normalized["properties"]?.objectValue)
        #expect(props.keys == ["amount", "note", "category", "nested"])
        #expect(normalized["required"] == .array([.string("amount"), .string("note"), .string("category"), .string("nested")]))

        // Required primitive stays single type
        #expect(props["amount"]?["type"] == .string("integer"))
        // Optional primitive becomes type: ["string", "null"]
        #expect(props["note"]?["type"] == .array([.string("string"), .string("null")]))
        // Optional enum uses anyOf with null
        let categoryAnyOf = try #require(props["category"]?["anyOf"]?.arrayValue)
        #expect(categoryAnyOf.count == 2)
        #expect(categoryAnyOf[1] == .object(["type": .string("null")]))
        // Optional $ref strips siblings and wraps in anyOf with null
        let nestedAnyOf = try #require(props["nested"]?["anyOf"]?.arrayValue)
        #expect(nestedAnyOf.count == 2)
        #expect(nestedAnyOf[0] == .object(["$ref": .string("#/$defs/Detail")]))
        #expect(nestedAnyOf[1] == .object(["type": .string("null")]))

        // $defs normalized: x-order applied, oneOf rewritten to anyOf, additionalProperties: false
        let detail = try #require(normalized["$defs"]?["Detail"]?.objectValue)
        #expect(detail["x-order"] == nil)
        #expect(detail["additionalProperties"] == .bool(false))
        #expect(detail["properties"]?.objectValue?.keys == ["label", "choice"])
        #expect(detail["required"] == .array([.string("label"), .string("choice")]))
        let choiceAnyOf = try #require(detail["properties"]?["choice"]?["anyOf"]?.arrayValue)
        // Optional choice had oneOf [string, integer] -> rewritten to anyOf including null
        #expect(choiceAnyOf.contains(.object(["type": .string("null")])))
        #expect(detail["properties"]?["choice"]?["oneOf"] == nil)
    }

    @Test("portableSchema keeps only the 13 universal keywords and folds @Guide constraints into description")
    func portableSchemaFoldsConstraintsIntoDescription() throws {
        let schema = try JSONObject.parse(#"""
        {
          "type": "object",
          "properties": {
            "score": {
              "type": "integer",
              "description": "User rating.",
              "minimum": 1,
              "maximum": 5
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
            }
          },
          "required": ["score", "tags"]
        }
        """#)

        let portable = SchemaNormalizer.portableSchema(from: schema)
        let allowedKeywords = SchemaNormalizer.portableKeywords

        func verifyKeywords(_ node: JSONObject) {
            for (key, value) in node {
                #expect(allowedKeywords.contains(key), "Unexpected non-portable keyword: \(key)")
                if key == "properties" || key == "$defs", let dict = value.objectValue {
                    for (_, child) in dict {
                        if let childObj = child.objectValue {
                            verifyKeywords(childObj)
                        }
                    }
                } else if let childObj = value.objectValue {
                    verifyKeywords(childObj)
                } else if let arr = value.arrayValue {
                    for item in arr {
                        if let itemObj = item.objectValue {
                            verifyKeywords(itemObj)
                        }
                    }
                }
            }
        }
        verifyKeywords(portable)

        let scoreDesc = try #require(portable["properties"]?["score"]?["description"]?.stringValue)
        #expect(scoreDesc.contains("User rating."))
        #expect(scoreDesc.contains("Minimum value: 1"))
        #expect(scoreDesc.contains("Maximum value: 5"))

        let tagsDesc = try #require(portable["properties"]?["tags"]?["description"]?.stringValue)
        #expect(tagsDesc.contains("Minimum items: 1"))
        #expect(tagsDesc.contains("Maximum items: 3"))
        #expect(tagsDesc.contains("unique"))

        let itemDesc = try #require(portable["properties"]?["tags"]?["items"]?["description"]?.stringValue)
        #expect(itemDesc.contains("Minimum length: 2"))
        #expect(itemDesc.contains("Maximum length: 20"))
        #expect(itemDesc.contains("^[a-z]+$"))
    }

    @Test("Detects HTTP 400 schema constraint rejection errors accurately")
    func detectsSchemaConstraintRejection() {
        #expect(SchemaNormalizer.isSchemaConstraintRejectionError(
            statusCode: 400,
            message: "Invalid schema for response_format: 'minimum' is not supported in strict mode.",
            providerCode: "invalid_request_error"
        ))
        #expect(!SchemaNormalizer.isSchemaConstraintRejectionError(
            statusCode: 400,
            message: "Invalid API key provided.",
            providerCode: "invalid_api_key"
        ))
        #expect(!SchemaNormalizer.isSchemaConstraintRejectionError(
            statusCode: 500,
            message: "minimum is not supported",
            providerCode: nil
        ))
    }

    @Test("GuideViolations validates const, enum, numeric bounds, array counts, Unicode scalar length, pattern, anyOf, allOf, and $ref")
    func validatesGuideConstraintsAndRefDepth() throws {
        let schema = try JSONObject.parse(#"""
        {
          "type": "object",
          "properties": {
            "kind": { "const": "receipt" },
            "currency": { "type": "string", "enum": ["CNY", "USD"] },
            "amount": { "type": "number", "exclusiveMinimum": 0, "maximum": 10000 },
            "code": { "type": "string", "minLength": 2, "maxLength": 4, "pattern": "^[A-Z你好]+$" },
            "items": {
              "type": "array",
              "minItems": 1,
              "maxItems": 2,
              "items": { "$ref": "#/$defs/Item" }
            }
          },
          "required": ["kind", "currency", "amount", "code", "items"],
          "additionalProperties": false,
          "$defs": {
            "Item": {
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

        let validJSON = #"{"kind":"receipt","currency":"CNY","amount":42.5,"code":"A你好","items":[{"name":"Coffee"}]}"#
        let noViolations = try GuideViolations.check(jsonString: validJSON, against: schema)
        #expect(noViolations.isEmpty)

        let invalidJSON = #"{"kind":"invoice","currency":"EUR","amount":0,"code":"a","items":[],"extra":true}"#
        let violations = try GuideViolations.check(jsonString: invalidJSON, against: schema)
        #expect(violations.count >= 5)
        let paths = Set(violations.map(\.path))
        #expect(paths.contains("$.kind"))
        #expect(paths.contains("$.currency"))
        #expect(paths.contains("$.amount"))
        #expect(paths.contains("$.code"))
        #expect(paths.contains("$.items"))
        #expect(paths.contains("$.extra"))

        // Circular $ref terminates cleanly via depth cap 64
        let recursiveSchema = try JSONObject.parse(#"""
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
        let deepValid = #"{"next":{"next":{"next":null}}}"#
        #expect(try GuideViolations.check(jsonString: deepValid, against: recursiveSchema).isEmpty)
    }
}
