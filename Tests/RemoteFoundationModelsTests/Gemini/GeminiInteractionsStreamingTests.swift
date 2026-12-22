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

    let model = GeminiInteractionsModel(
      id: "gemini-4-hydrogen",
      endpoint: .gemini(authentication: .apiKey("gm-test-secret"), transport: transport),
      options: .init(functionCallArguments: .streamingPreview),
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

  @Test("Gemini keeps citations on their original answer blocks", arguments: [true, false])
  func answerAnnotations(streaming: Bool) async throws {
    let first = "https://example.test/a?part=A%2BB#section"
    let second = "https://example.test/b?page=2"
    let blocks = """
      [{"type":"text","text":"One","annotations":[{"type":"url_citation","url":"\(first)"}]},{"type":"text","text":"Two"}]
      """
    let events = """
      data: {"event_type":"step.start","index":0,"step":{"type":"model_output","content":\(blocks)}}

      data: {"event_type":"step.delta","index":0,"delta":{"type":"text","text":"!"}}

      data: {"event_type":"step.delta","index":0,"delta":{"type":"text_annotation_delta","annotations":[{"type":"url_citation","url":"\(second)"}]}}

      data: {"event_type":"step.stop","index":0}

      data: {"event_type":"interaction.completed","interaction":{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"OneTwo!","annotations":[{"type":"url_citation","url":"\(second)"}]}]}]}}

      """
    let unary = #"{"status":"completed","steps":[{"type":"model_output","content":\#(blocks)}]}"#
    let reply: StubHTTPResponse = streaming ? .stream(chunks: [Data(events.utf8)]) : .json(body: unary)
    let transport = StubHTTPTransport([reply, try .sseFixture(named: "gemini-text-streaming.sse")])
    let model = GeminiInteractionsModel(id: "test", endpoint: .gemini(authentication: .none, transport: transport))
    let session = LanguageModelSession(model: model)
    let answer = try await session.respond(to: "Cite sources")
    #expect(answer.content == (streaming ? "OneTwo!" : "OneTwo"))
    try await session.respond(to: "Continue")
    let body = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let steps = try #require(body["input"]?.arrayValue?.filter { $0["type"] == .string("model_output") })
    try #require(steps.count == 1)
    let parts = try #require(steps[0]["content"]?.arrayValue)
    #expect(parts.compactMap { $0["text"]?.stringValue } == ["One", streaming ? "Two!" : "Two"])
    #expect(parts.map { $0["annotations"]?[0]?["url"]?.stringValue } == [first, streaming ? second : nil])
  }

  @Test("Gemini completion adds metadata only to matching steps", arguments: [true, false], [true, false])
  func terminalReplayMetadata(matching: Bool, signed: Bool) async throws {
    let url = "https://example.test/source?part=A%2BB#section"
    let streamed = "https://example.test/first?page=1"
    let repeated = "https://example.test/second#fees"
    let terminal = matching ? "Answer" : "Different"
    let signature = signed && !matching ? "other" : "signed"
    let thought =
      signed
      ? #"""
      data: {"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","text":"Reason"}}

      data: {"event_type":"step.delta","index":0,"delta":{"type":"thought_signature","signature":"\#(signature)"}}
      """#
      : """
      data: {"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","text":"Re"}}

      data: {"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","text":"ason"}}
      """
    let events = """
      \(thought)

      data: {"event_type":"step.stop","index":0}

      data: {"event_type":"step.delta","index":1,"delta":{"type":"text","text":"Answer"}}

      data: {"event_type":"step.delta","index":1,"delta":{"type":"text_annotation_delta","annotations":[{"type":"url_citation","url":"\(streamed)"},{"type":"url_citation","url":"\(repeated)"}]}}

      data: {"event_type":"interaction.completed","interaction":{"status":"completed","steps":[{"type":"thought","signature":"signed","summary":[{"type":"text","text":"Reason"},{"type":"image","uri":"\(url)"}]},{"type":"model_output","content":[{"type":"text","text":"\(terminal)","annotations":[{"type":"url_citation","url":"\(repeated)"},{"type":"url_citation","url":"\(url)"}]}]}]}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(events.utf8)]), try .sseFixture(named: "gemini-text-streaming.sse"),
    ])
    let model = GeminiInteractionsModel(id: "test", endpoint: .gemini(authentication: .none, transport: transport))
    let session = LanguageModelSession(model: model)
    let answer = try await session.respond(to: "Cite")
    #expect(answer.content == "Answer")
    try await session.respond(to: "Next")
    let body = try TestJSON.parse(try #require(transport.recordedRequests.last?.body))
    let steps = try #require(body["input"]?.arrayValue)
    #expect(steps.compactMap { $0["type"]?.stringValue } == ["user_input", "thought", "model_output", "user_input"])
    let replayed = try #require(steps.first { $0["type"] == .string("thought") })
    #expect(replayed["signature"] == .string(signature))
    #expect(replayed["summary"]?[1]?["uri"]?.stringValue == (signed && !matching ? nil : url))
    let output = try #require(steps.first { $0["type"] == .string("model_output") })
    #expect(output["content"]?[0]?["text"] == .string("Answer"))
    let citations = try #require(output["content"]?[0]?["annotations"]?.arrayValue)
    #expect(
      citations.compactMap { $0["url"]?.stringValue } == (matching ? [streamed, repeated, url] : [streamed, repeated]))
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
    let model = GeminiInteractionsModel(id: "gemini-2.5-flash", endpoint: endpoint)
    for options in [
      GenerationOptions(temperature: 0),
      GenerationOptions(samplingMode: .greedy),
      GenerationOptions(samplingMode: .random(top: 32, seed: 42)),
      GenerationOptions(samplingMode: .random(probabilityThreshold: 0.9)),
    ] {
      do {
        try await LanguageModelSession(model: model).respond(to: "Hi", options: options)
        Issue.record("Expected an incompatible endpoint error for explicit sampling")
      } catch let error as RemoteModelError {
        guard case .incompatibleEndpoint(nil, _, let message) = error else { throw error }
        #expect(message.contains(options.temperature == nil ? "samplingMode" : "temperature"))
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

    let model = GeminiInteractionsModel(
      id: "gemini-4-hydrogen",
      endpoint: .gemini(apiVersion: .v1, authentication: .apiKey("gm-key"), transport: transport),
      options: .init(cacheWrites: .off, thinkingSummaries: .none),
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
    let model = GeminiInteractionsModel(
      id: "gemini-4-hydrogen",
      endpoint: .gemini(authentication: .apiKey("gm-key"), transport: transport),
    )
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(to: Prompt("Hello"))
    #expect(response.content == "Unary reply")
    #expect(response.usage.input.totalTokenCount == 20)
    #expect(response.usage.input.cachedTokenCount == 5)
    #expect(response.usage.output.totalTokenCount == 18)
    #expect(response.usage.output.reasoningTokenCount == 8)
  }

  @Test("Throws RemoteModelError.streamInterrupted when stream ends before interaction.completed")
  func throwsStreamInterruptedOnPrematureEOF() async throws {
    let prematureSSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_cut","status":"in_progress"}}

      event: step.start
      data: {"event_type":"step.start","index":0,"step":{"type":"model_output"}}

      event: step.delta
      data: {"event_type":"step.delta","index":0,"delta":{"type":"text","text":"Partial"}}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
        chunks: [Data(prematureSSE.utf8)],
      )
    ])
    let model = GeminiInteractionsModel(
      id: "gemini-4-hydrogen",
      endpoint: .gemini(authentication: .apiKey("gm-key"), transport: transport),
      options: .init(execution: .init(retryPolicy: .disabled)),
    )
    let session = LanguageModelSession(model: model)

    do {
      try await session.respond(to: Prompt("Hi"))
      Issue.record("Expected RemoteModelError.streamInterrupted")
    } catch let error as RemoteModelError {
      if case .streamInterrupted = error {
        // expected
      } else {
        Issue.record("Expected streamInterrupted, got \(error)")
      }
    } catch {
      Issue.record("Expected RemoteModelError.streamInterrupted, got \(error)")
    }
  }
}
