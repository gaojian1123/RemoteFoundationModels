import Foundation
import FoundationModels
import Synchronization
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

@Generable
private struct StructuredReceipt {
  @Guide(description: "Merchant title")
  var merchant: String

  @Guide(description: "Rating from 1 to 10", .range(1...10))
  var rating: Int

  @Guide(description: "Optional note")
  var note: String?
}

@Generable
private struct LookupArgs {
  @Guide(description: "Receipt ID")
  var id: String
}

private struct ReceiptLookupTool: Tool {
  let name = "lookup_receipt"
  let description = "Look up receipt details by ID."

  func call(arguments: LookupArgs) async throws -> String {
    #"{"merchant":"Blue Bottle","rating":9}"#
  }
}

@Suite("GeminiInteractions Structured Output")
struct GeminiInteractionsStructuredOutputTests {
  @Test(
    "Streams structured output via response_format, preserves x-order, and ignores spurious trailing empty object step")
  func streamsStructuredOutput() async throws {
    let transport = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(
        named: "gemini-structured-output.sse",
        chunking: .splitUTF8AndCRLF,
      )
    ])
    let model = GeminiInteractionsModel(
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      transport: transport,
    )
    let session = LanguageModelSession(model: model)

    let stream = session.streamResponse(
      to: Prompt("Extract receipt"),
      generating: StructuredReceipt.self,
    )

    var snapshotCount = 0
    for try await _ in stream {
      snapshotCount += 1
    }
    let response = try await stream.collect()

    #expect(snapshotCount >= 2)
    #expect(response.content.merchant == "Blue Bottle")
    #expect(response.content.rating == 9)
    #expect(response.content.note == nil)

    let body = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    #expect(body["stream"] == .bool(true))
    #expect(body["response_mime_type"] == nil)

    let responseFormat = try #require(body["response_format"]?.objectValue)
    #expect(responseFormat["type"] == .string("text"))
    #expect(responseFormat["mime_type"] == .string("application/json"))

    let schema = try #require(responseFormat["schema"]?.objectValue)
    #expect(schema["x-order"] == nil)
    #expect(schema["additionalProperties"] == .bool(false))
    #expect(schema["properties"]?.objectValue?.keys == ["merchant", "rating", "note"])
    #expect(schema["required"] == .array([.string("merchant"), .string("rating"), .string("note")]))
    #expect(schema["properties"]?["rating"]?["minimum"] == .integer(1))
    #expect(schema["properties"]?["rating"]?["maximum"] == .integer(10))
  }

  @Test("Retries once with Tier 2 portableSchema on HTTP 400 schema constraint rejection and never uses json_object")
  func fallsBackFromTier1ToTier2PortableSchema() async throws {
    let schemaErrorJSON =
      #"{"error":{"code":"invalid_request","message":"Unsupported schema keyword: minimum is not supported in response_format"}}"#
    let transport = StubHTTPTransport([
      StubHTTPResponse.json(statusCode: 400, body: schemaErrorJSON),
      try StubHTTPResponse.sseFixture(named: "gemini-structured-output.sse", chunking: .whole),
    ])

    let model = GeminiInteractionsModel(
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      options: GeminiInteractionsOptions(retryPolicy: .disabled),
      transport: transport,
    )
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(
      to: Prompt("Extract receipt"),
      generating: StructuredReceipt.self,
    )
    #expect(response.content.merchant == "Blue Bottle")
    #expect(response.content.rating == 9)

    #expect(transport.recordedRequests.count == 2)

    let req1Body = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    let req1Schema = try #require(req1Body["response_format"]?["schema"]?.objectValue)
    #expect(req1Schema["properties"]?["rating"]?["minimum"] == .integer(1))

    let req2Body = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
    let req2Format = try #require(req2Body["response_format"]?.objectValue)
    #expect(req2Format["type"] == .string("text"))
    #expect(req2Format["mime_type"] == .string("application/json"))
    let req2Schema = try #require(req2Format["schema"]?.objectValue)
    #expect(req2Schema["properties"]?["rating"]?["minimum"] == nil)
    #expect(req2Schema["properties"]?["rating"]?["maximum"] == nil)
    let ratingDesc = try #require(req2Schema["properties"]?["rating"]?["description"]?.stringValue)
    #expect(ratingDesc.contains("1"))
    #expect(ratingDesc.contains("10"))
  }

  @Test("Stops at Tier 2 without attempting Tier 3 json_object if portableSchema also receives HTTP 400")
  func neverFallsBackToTier3JsonObject() async throws {
    let schemaErrorJSON = #"{"error":{"code":"invalid_request","message":"Invalid schema: schema is not supported"}}"#
    let transport = StubHTTPTransport([
      StubHTTPResponse.json(statusCode: 400, body: schemaErrorJSON),
      StubHTTPResponse.json(statusCode: 400, body: schemaErrorJSON),
      try StubHTTPResponse.sseFixture(named: "gemini-structured-output.sse", chunking: .whole),
    ])
    let model = GeminiInteractionsModel(
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      options: GeminiInteractionsOptions(retryPolicy: .disabled),
      transport: transport,
    )
    let session = LanguageModelSession(model: model)

    do {
      _ = try await session.respond(to: Prompt("Extract"), generating: StructuredReceipt.self)
      Issue.record("Expected RemoteModelError.httpError(statusCode: 400)")
    } catch let error as RemoteModelError {
      #expect(error.statusCode == 400)
    } catch {
      Issue.record("Expected RemoteModelError, got \(error)")
    }
    // Strictly Tier 1 + Tier 2 only (2 requests, never a 3rd request)
    #expect(transport.recordedRequests.count == 2)
  }

  @Test("Fails immediately after 1 request without Tier 2 fallback when whole json_schema format is unsupported")
  func failsImmediatelyWithoutTier2OnWholeFormatUnsupported() async throws {
    let wholeFormatErrorJSON =
      #"{"error":{"code":"invalid_request","message":"response_format json_schema is not supported"}}"#
    let transport = StubHTTPTransport([
      StubHTTPResponse.json(statusCode: 400, body: wholeFormatErrorJSON),
      try StubHTTPResponse.sseFixture(named: "gemini-structured-output.sse", chunking: .whole),
    ])
    let model = GeminiInteractionsModel(
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      options: GeminiInteractionsOptions(
        allowsPortableSchemaFallback: true,
        retryPolicy: .disabled,
      ),
      transport: transport,
    )
    let session = LanguageModelSession(model: model)

    do {
      _ = try await session.respond(to: Prompt("Extract"), generating: StructuredReceipt.self)
      Issue.record("Expected RemoteModelError.httpError(statusCode: 400)")
    } catch let error as RemoteModelError {
      #expect(error.statusCode == 400)
    } catch {
      Issue.record("Expected RemoteModelError, got \(error)")
    }
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("Enforces client-side GuideViolations.check on structured responses")
  func enforcesClientSideGuideViolations() async throws {
    let outOfRangeSSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_bad_guide","status":"in_progress"}}

      event: step.start
      data: {"event_type":"step.start","index":0,"step":{"type":"model_output","content":[{"type":"text","text":"{\\"merchant\\":\\"Cafe\\",\\"rating\\":99,\\"note\\":null}"}]}}

      event: step.stop
      data: {"event_type":"step.stop","index":0}

      event: interaction.completed
      data: {"event_type":"interaction.completed","interaction":{"id":"int_bad_guide","status":"completed"}}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
        chunks: [Data(outOfRangeSSE.utf8)],
      )
    ])
    let model = GeminiInteractionsModel(
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      transport: transport,
    )
    let session = LanguageModelSession(model: model)

    do {
      _ = try await session.respond(to: Prompt("Extract"), generating: StructuredReceipt.self)
      Issue.record("Expected GeneratedContent.ParsingError")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.rawContent.contains("99"))
      #expect(error.debugDescription.contains("rating"))
    } catch {
      Issue.record("Expected GeneratedContent.ParsingError, got \(error)")
    }
  }

  @Test(
    "Throws GeneratedContent.ParsingError and still notifies tokenUsageObserver when structured output ends incomplete")
  func throwsParsingErrorOnIncompleteStructuredOutput() async throws {
    let incompleteSSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_inc","status":"in_progress"}}

      event: step.start
      data: {"event_type":"step.start","index":0,"step":{"type":"model_output"}}

      event: step.delta
      data: {"event_type":"step.delta","index":0,"delta":{"type":"text","text":"{\\"merchant\\":\\"Trunc"}}

      event: step.stop
      data: {"event_type":"step.stop","index":0}

      event: interaction.completed
      data: {"event_type":"interaction.completed","interaction":{"id":"int_inc","status":"incomplete","usage":{"total_input_tokens":42,"total_output_tokens":18,"total_thought_tokens":7}}}

      data: [DONE]

      """
    let observedUsage = Mutex<[RemoteTokenUsage]>([])
    let transport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
        chunks: [Data(incompleteSSE.utf8)],
      )
    ])
    let model = GeminiInteractionsModel(
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      transport: transport,
      tokenUsageObserver: { usage in
        observedUsage.withLock { $0.append(usage) }
      },
    )
    let session = LanguageModelSession(model: model)

    await #expect(throws: GeneratedContent.ParsingError.self) {
      _ = try await session.respond(to: Prompt("Extract"), generating: StructuredReceipt.self)
    }
    let recorded = observedUsage.withLock { $0 }
    #expect(
      recorded == [RemoteTokenUsage(inputTokens: 42, outputTokens: 25, cachedInputTokens: 0, reasoningTokens: 7)])
  }

  @Test("Skips structured validation during intermediate requires_action tool rounds and validates final turn")
  func supportsToolCallingBeforeFinalStructuredOutput() async throws {
    let toolRoundSSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_ts_1","status":"in_progress"}}

      event: step.start
      data: {"event_type":"step.start","index":0,"step":{"type":"function_call","id":"call_r1","name":"lookup_receipt","arguments":{"id":"rcpt-1"}}}

      event: step.stop
      data: {"event_type":"step.stop","index":0}

      event: interaction.completed
      data: {"event_type":"interaction.completed","interaction":{"id":"int_ts_1","status":"requires_action","usage":{"total_input_tokens":40,"total_output_tokens":10,"total_thought_tokens":5}}}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
        chunks: [Data(toolRoundSSE.utf8)],
      ),
      try StubHTTPResponse.sseFixture(named: "gemini-structured-output.sse", chunking: .whole),
    ])
    let model = GeminiInteractionsModel(
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      transport: transport,
    )
    let session = LanguageModelSession(model: model, tools: [ReceiptLookupTool()])
    let response = try await session.respond(
      to: Prompt("Look up rcpt-1"),
      generating: StructuredReceipt.self,
    )
    #expect(response.content.merchant == "Blue Bottle")
    #expect(response.content.rating == 9)
    #expect(transport.recordedRequests.count == 2)
  }

  @Test(
    "tokenUsageObserver reports inclusive output and thought tokens even when schema validation throws ParsingError")
  func tokenUsageObserverReportsUsageOnParsingError() async throws {
    let invalidJSON = """
      {
        "id": "int_bad_guide",
        "status": "completed",
        "steps": [
          {
            "type": "model_output",
            "content": [{ "type": "text", "text": "{\\"merchant\\":\\"Cafe\\",\\"rating\\":99}" }]
          }
        ],
        "usage": {
          "total_input_tokens": 150,
          "total_output_tokens": 28,
          "total_thought_tokens": 14,
          "total_cached_tokens": 30
        }
      }
      """
    let observedUsage = Mutex<[RemoteTokenUsage]>([])
    let transport = StubHTTPTransport([.json(body: invalidJSON)])
    let model = GeminiInteractionsModel(
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      transport: transport,
      tokenUsageObserver: { usage in
        observedUsage.withLock { $0.append(usage) }
      },
    )
    let session = LanguageModelSession(model: model)
    do {
      _ = try await session.respond(to: Prompt("Extract"), generating: StructuredReceipt.self)
      Issue.record("Expected GeneratedContent.ParsingError")
    } catch is GeneratedContent.ParsingError {
      // expected
    }
    let recorded = observedUsage.withLock { $0 }
    #expect(
      recorded == [RemoteTokenUsage(inputTokens: 150, outputTokens: 42, cachedInputTokens: 30, reasoningTokens: 14)])
  }
}
