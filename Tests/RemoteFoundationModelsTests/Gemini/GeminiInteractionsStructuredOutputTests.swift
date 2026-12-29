import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

@Generable
private struct StructuredReceipt {
  @Guide(description: "Merchant title", .pattern(/^.+$/))
  var merchant: String

  @Guide(description: "Rating from 1 to 10", .range(1...10))
  var rating: Int

  @Guide(description: "Optional note")
  var note: String?
}

@Generable
private struct LookupArgs {
  @Guide(description: "Receipt ID", .pattern(/^rcpt-[0-9]+$/))
  var id: String

  var locale: String?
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
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen"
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

    let bytes = try #require(transport.recordedRequests[0].body)
    let body = try TestJSON.parse(bytes)
    #expect(body["stream"] == .bool(true))
    #expect(body["response_mime_type"] == nil)

    let responseFormat = try #require(body["response_format"]?.objectValue)
    #expect(responseFormat["type"] == .string("text"))
    #expect(responseFormat["mime_type"] == .string("application/json"))

    let schema = try #require(responseFormat["schema"]?.objectValue)
    #expect(schema["x-order"] == nil)
    #expect(schema["additionalProperties"] == .bool(false))
    // Check order on the actual wire, not a decoded dictionary.
    let fields = String(decoding: bytes, as: UTF8.self).matches(of: /"(merchant|rating|note)"\s*:/)
    #expect(fields.map { String($0.1) } == ["merchant", "rating", "note"])
    #expect(schema["required"] == .array([.string("merchant"), .string("rating")]))
    #expect(schema["properties"]?["note"]?["type"] == .string("string"))
    #expect(schema["properties"]?["rating"]?["minimum"] == .integer(1))
    #expect(schema["properties"]?["rating"]?["maximum"] == .integer(10))
  }

  @Test("Gemini keeps numeric bounds but describes patterns for both output and tools")
  func outputAndToolConstraints() async throws {
    let transport = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(named: "gemini-structured-output.sse", chunking: .whole)
    ])

    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(execution: .init(retryPolicy: .disabled)) },
    )
    let session = LanguageModelSession(model: model, tools: [ReceiptLookupTool()])
    let response = try await session.respond(
      to: Prompt("Extract receipt"),
      generating: StructuredReceipt.self,
    )
    #expect(response.content.merchant == "Blue Bottle")
    #expect(response.content.rating == 9)
    #expect(transport.recordedRequests.count == 1)

    let reqBody = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    let reqFormat = try #require(reqBody["response_format"]?.objectValue)
    #expect(reqFormat["type"] == .string("text"))
    #expect(reqFormat["mime_type"] == .string("application/json"))
    let reqSchema = try #require(reqFormat["schema"]?.objectValue)
    let merchant = try #require(reqSchema["properties"]?["merchant"]?.objectValue)
    #expect(merchant["pattern"] == nil)
    #expect(merchant["description"] == .string("Merchant title Must match pattern: ^.+$."))
    let rating = try #require(reqSchema["properties"]?["rating"]?.objectValue)
    #expect(rating["minimum"] == .integer(1))
    #expect(rating["maximum"] == .integer(10))
    #expect(rating["description"] == .string("Rating from 1 to 10"))

    let toolsArr = try #require(reqBody["tools"]?.arrayValue)
    #expect(toolsArr.count == 1)
    #expect(toolsArr[0]["parameters"]?["additionalProperties"] == .bool(false))
    #expect(toolsArr[0]["parameters"]?["required"] == .array([.string("id")]))
    #expect(toolsArr[0]["parameters"]?["properties"]?["locale"]?["type"] == .string("string"))
    let id = try #require(toolsArr[0]["parameters"]?["properties"]?["id"]?.objectValue)
    let original = try TestJSON.parse(JSONEncoder().encode(LookupArgs.generationSchema))
    let pattern = try #require(original["properties"]?["id"]?["pattern"]?.stringValue)
    #expect(id["pattern"] == nil)
    #expect(id["description"] == .string("Receipt ID Must match pattern: \(pattern)."))
  }

  @Test("A pattern sent as a hint is still enforced on Gemini answers and tool calls", arguments: [true, false])
  func enforcesPatternHints(toolCall: Bool) async throws {
    let step =
      toolCall
      ? #"{"type":"function_call","id":"c1","name":"lookup_receipt","arguments":{"id":"wrong"}}"#
      : #"{"type":"model_output","content":[{"type":"text","text":"{\"merchant\":\"\",\"rating\":3}"}]}"#
    let status = toolCall ? "requires_action" : "completed"
    let transport = StubHTTPTransport([
      .json(body: #"{"status":"\#(status)","steps":[\#(step)]}"#)
    ])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(id: "test")
    let session = LanguageModelSession(model: model, tools: [ReceiptLookupTool()])
    do {
      try await session.respond(to: "Extract", generating: StructuredReceipt.self)
      Issue.record("Expected a pattern violation")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.debugDescription.contains(toolCall ? "$.id" : "$.merchant"))
      #expect(error.debugDescription.contains("pattern"))
    }
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("HTTP 400 schema rejection propagates immediately in 1 request without automatic fallback")
  func failsImmediatelyOnHTTP400WithoutAutomaticFallback() async throws {
    let schemaErrorJSON =
      #"{"error":{"code":"invalid_request","message":"Unsupported schema keyword: minimum is not supported in response_format"}}"#
    let transport = StubHTTPTransport([
      StubHTTPResponse.json(statusCode: 400, body: schemaErrorJSON),
      try StubHTTPResponse.sseFixture(named: "gemini-structured-output.sse", chunking: .whole),
    ])
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(execution: .init(retryPolicy: .disabled)) },
    )
    let session = LanguageModelSession(model: model)

    do {
      try await session.respond(to: Prompt("Extract"), generating: StructuredReceipt.self)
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
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen"
    )
    let session = LanguageModelSession(model: model)

    do {
      try await session.respond(to: Prompt("Extract"), generating: StructuredReceipt.self)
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
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: {
        $0.tokenUsageObserver = { usage in
          observedUsage.withLock { $0.append(usage) }
        }
      },
    )
    let session = LanguageModelSession(model: model)

    await #expect(throws: GeneratedContent.ParsingError.self) {
      try await session.respond(to: Prompt("Extract"), generating: StructuredReceipt.self)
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
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen"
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
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: {
        $0.tokenUsageObserver = { usage in
          observedUsage.withLock { $0.append(usage) }
        }
      },
    )
    let session = LanguageModelSession(model: model)
    do {
      try await session.respond(to: Prompt("Extract"), generating: StructuredReceipt.self)
      Issue.record("Expected GeneratedContent.ParsingError")
    } catch is GeneratedContent.ParsingError {
      // expected
    }
    let recorded = observedUsage.withLock { $0 }
    #expect(
      recorded == [RemoteTokenUsage(inputTokens: 150, outputTokens: 42, cachedInputTokens: 30, reasoningTokens: 14)])
  }
}
