import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

@Suite("GeminiInteractions Streaming & Wire Request Contract")
struct GeminiInteractionsStreamingTests {
  @Test("Streams SSE text across byte boundaries with native authentication and accounts for thought tokens")
  func streamsTextAndAccountsUsage() async throws {
    let transport = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(
        named: "gemini-text-streaming.sse",
        chunking: .splitUTF8AndCRLF,
      )
    ])

    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-test-secret"), transport: transport)
      .interactionsModel(
        id: "gemini-4-hydrogen",
        configure: { $0.options = .init(functionCallArguments: .streaming) },
      )

    let initialTranscript = Transcript(entries: [
      .instructions(.init(segments: [.text(.init(content: "First rule."))], toolDefinitions: [])),
      .instructions(.init(segments: [.text(.init(content: "Second rule."))], toolDefinitions: [])),
    ])
    let session = LanguageModelSession(model: model, transcript: initialTranscript)

    let stream = session.streamResponse(
      to: Prompt("Say hello"),
      options: GenerationOptions(maximumResponseTokens: 1024),
      contextOptions: ContextOptions(reasoningLevel: .moderate),
    )

    var partialOutputs: [String] = []
    for try await snapshot in stream {
      partialOutputs.append(snapshot.content)
    }
    let finalResponse = try await stream.collect()

    // Verify incremental streaming snapshots arrived and assembled step.start + step.delta text.
    #expect(partialOutputs.count >= 2)
    #expect(finalResponse.content == "你好，世界！")

    // Verify usage math: output.total = total_output_tokens (15) + total_thought_tokens (35) = 50.
    #expect(finalResponse.usage.input.totalTokenCount == 120)
    #expect(finalResponse.usage.input.cachedTokenCount == 40)
    #expect(finalResponse.usage.output.totalTokenCount == 50)
    #expect(finalResponse.usage.output.reasoningTokenCount == 35)

    // Verify wire HTTP request & headers
    let recorded = transport.recordedRequests
    #expect(recorded.count == 1)
    let req = recorded[0]
    #expect(req.method == "POST")
    #expect(req.url.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
    #expect(req.headers["x-goog-api-key"] == "gm-test-secret")
    #expect(req.headers["Authorization"] == nil)
    #expect(req.headers["Accept"] == "text/event-stream")
    #expect(req.headers["Content-Type"] == "application/json")

    #expect(req.sensitiveHeaderNames == ["x-goog-api-key"])

    // Verify wire JSON body
    let body = try TestJSON.parse(try #require(req.body))
    #expect(body["model"] == .string("gemini-4-hydrogen"))
    #expect(body["store"] == .bool(false))
    #expect(body["stream"] == .bool(true))
    #expect(body["previous_interaction_id"] == nil)
    #expect(body["background"] == nil)
    #expect(body["cache_control"] == nil)
    #expect(body["system_instruction"] == .string("First rule.\n\nSecond rule."))

    let genConfig = try #require(body["generation_config"]?.objectValue)
    #expect(genConfig["thinking_level"] == .string("medium"))
    #expect(genConfig["thinking_summaries"] == .string("auto"))
    #expect(genConfig["max_output_tokens"] == .integer(1024))
    #expect(genConfig["temperature"] == nil)
    #expect(genConfig["top_p"] == nil)
    #expect(genConfig["top_k"] == nil)
    #expect(genConfig["stream_function_call_arguments"] == nil)
    #expect(body["tools"] == nil)
    #expect(genConfig["tool_choice"] == nil)
  }

  @Test("Gemini replays provider citation URLs without editing them", arguments: [true, false])
  func answerAnnotations(streaming: Bool) async throws {
    let citation =
      #"{"type":"url_citation","url":"https://example.test/a?part=A%2BB#section","start_index":0,"end_index":3}"#
    let events = """
      data: {"event_type":"step.start","index":0,"step":{"type":"model_output"}}

      data: {"event_type":"step.delta","index":0,"delta":{"type":"text","text":"One"}}

      data: {"event_type":"step.delta","index":0,"delta":{"type":"text_annotation_delta","annotations":[\(citation)]}}

      data: {"event_type":"step.stop","index":0}

      data: {"event_type":"interaction.completed","interaction":{"id":"example","status":"completed"}}

      """
    let unary =
      #"{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"One","annotations":[\#(citation)]},{"type":"text","text":"Two"}]}]}"#
    let reply: StubHTTPResponse = streaming ? .stream(chunks: [Data(events.utf8)]) : .json(body: unary)
    let transport = StubHTTPTransport([reply, try .sseFixture(named: "gemini-text-streaming.sse")])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(id: "test")
    let session = LanguageModelSession(model: model)
    let answer = try await session.respond(to: "Cite sources")
    #expect(answer.content == (streaming ? "One" : "OneTwo"))
    try await session.respond(to: "Continue")
    let body = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let steps = try #require(body["input"]?.arrayValue?.filter { $0["type"] == .string("model_output") })
    try #require(steps.count == 1)
    let parts = try #require(steps[0]["content"]?.arrayValue)
    #expect(parts.compactMap { $0["text"]?.stringValue } == (streaming ? ["One"] : ["One", "Two"]))
    #expect(try parts.first?["annotations"]?[0] == TestJSON.parse(Data(citation.utf8)))
  }

  @Test("Explicit sampling is rejected before authentication, even for older model IDs")
  func rejectsExplicitSampling() async throws {
    let lookups = Mutex(0)
    let transport = StubHTTPTransport()
    let endpoint = RemoteEndpoint.gemini(
      authentication: .apiKey {
        lookups.withLock { $0 += 1 }
        return "unused"
      },
      transport: transport,
    )
    let model = endpoint.interactionsModel(id: "gemini-2.5-flash")
    for options in [
      GenerationOptions(temperature: 0),
      GenerationOptions(samplingMode: .greedy),
      GenerationOptions(samplingMode: .random(top: 32, seed: 42)),
      GenerationOptions(samplingMode: .random(probabilityThreshold: 0.9)),
    ] {
      do {
        try await LanguageModelSession(model: model).respond(to: "Hi", options: options)
        Issue.record("Expected an invalidRequest error for explicit sampling")
      } catch let error as RemoteModelError {
        guard case .invalidRequest(let message) = error else { throw error }
        #expect(message.contains(options.temperature == nil ? "samplingMode" : "temperature"))
        #expect(error.statusCode == nil)
        #expect(!error.isRetryable)
      }
    }
    #expect(lookups.withLock { $0 } == 0)
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("Cache writes, thinking summaries and reasoning level are independent on v1")
  func respectsCacheWritesAndThinking() async throws {
    let transport = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
    ])

    let model = RemoteEndpoint.gemini(apiVersion: .v1, authentication: .apiKey("gm-key"), transport: transport)
      .interactionsModel(
        id: "gemini-4-hydrogen",
        configure: { $0.options = .init(cacheWrites: .off, thinkingSummaries: .none) },
      )

    let session = LanguageModelSession(model: model)
    // Omit thinking_level unless the request specifies a reasoning level.
    try await session.respond(to: Prompt("First"))
    try await session.respond(
      to: Prompt("Second"),
      contextOptions: ContextOptions(reasoningLevel: .deep),
    )

    #expect(transport.recordedRequests.count == 2)
    let req1 = transport.recordedRequests[0]
    #expect(req1.url.absoluteString == "https://generativelanguage.googleapis.com/v1/interactions")
    let body1 = try TestJSON.parse(try #require(req1.body))
    #expect(body1["cache_control"] == .string("off"))
    #expect(body1["store"] == .bool(false))
    let gc1 = try #require(body1["generation_config"]?.objectValue)
    #expect(gc1["thinking_level"] == nil)
    #expect(gc1["thinking_summaries"] == .string("none"))

    let body2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let gc2 = try #require(body2["generation_config"]?.objectValue)
    #expect(gc2["thinking_level"] == .string("high"))
    #expect(gc2["thinking_summaries"] == .string("none"))
    #expect(body2["cache_control"] == .string("off"))
  }

  @Test("Handles unary application/json responses gracefully")
  func handlesUnaryJSONResponse() async throws {
    let unaryBody = """
      {
        "id": "int_unary_1",
        "model": "gemini-4-hydrogen",
        "status": "completed",
        "steps": [
          {
            "type": "thought",
            "signature": "SIG_UNARY",
            "summary": [{"type": "text", "text": "Brief thought."}]
          },
          {
            "type": "model_output",
            "content": [{"type": "text", "text": "Unary reply"}]
          }
        ],
        "usage": {
          "total_input_tokens": 20,
          "total_cached_tokens": 5,
          "total_output_tokens": 10,
          "total_thought_tokens": 8
        }
      }
      """
    let transport = StubHTTPTransport([
      StubHTTPResponse.json(statusCode: 200, body: unaryBody)
    ])
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen"
    )
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(to: Prompt("Hello"))
    #expect(response.content == "Unary reply")
    #expect(response.usage.input.totalTokenCount == 20)
    #expect(response.usage.input.cachedTokenCount == 5)
    #expect(response.usage.output.totalTokenCount == 18)
    #expect(response.usage.output.reasoningTokenCount == 8)
  }

  @Test(
    "Premature EOF takes precedence over deferred Gemini media validation",
    arguments: [
      #"{"type":"text","text":"Partial"}"#, #"{"type":"audio","mime_type":"audio/alaw","data":"AQIDBA=="}"#,
      #"{"type":"image","data":"AQ!ID"}"#, #"{"type":"audio","data":"AQIDB"}"#,
    ],
  )
  func throwsResponseInterruptedOnPrematureEOF(delta: String) async throws {
    let prematureSSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_cut","status":"in_progress"}}

      event: step.start
      data: {"event_type":"step.start","index":0,"step":{"type":"model_output"}}

      event: step.delta
      data: {"event_type":"step.delta","index":0,"delta":\(delta)}

      data: {"event_type":"step.stop","index":0}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
        chunks: [Data(prematureSSE.utf8)],
      )
    ])
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(execution: .init(retryPolicy: .disabled)) },
    )
    let session = LanguageModelSession(model: model)

    do {
      try await session.respond(to: Prompt("Hi"))
      Issue.record("Expected RemoteModelError.responseInterrupted")
    } catch let error as RemoteModelError {
      if case .responseInterrupted = error {
        // expected
      } else {
        Issue.record("Expected responseInterrupted, got \(error)")
      }
    } catch {
      Issue.record("Expected RemoteModelError.responseInterrupted, got \(error)")
    }
  }
}
