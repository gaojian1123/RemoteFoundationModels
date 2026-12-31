import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

@Generable
private struct ContinuationPayload {
  var message: String
}

@Suite("GeminiInteractions Continuation, Errors, Retry & Cancellation")
struct GeminiInteractionsContinuationAndErrorsTests {
  @Test(
    "Follows requires_continuation with continuation_token while keeping store: false and summing usage across hops")
  func followsContinuationAndAccumulatesUsage() async throws {
    let transport = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(named: "gemini-continuation-hop1.sse", chunking: .splitUTF8AndCRLF),
      try StubHTTPResponse.sseFixture(named: "gemini-continuation-hop2.sse", chunking: .splitUTF8AndCRLF),
    ])

    let model = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      extraHeaders: ["X-Trace-ID": "both-hops", "X-Goog-API-Key": "ignored", "content-type": "text/plain"],
      transport: transport,
    ).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(maxContinuations: 4) },
    )
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(to: Prompt("Write a two-part sentence."))

    #expect(response.content == "Part one and part two.")
    #expect(transport.recordedRequests.count == 2)
    for request in transport.recordedRequests {
      #expect(request.headers["X-Trace-ID"] == "both-hops")
      #expect(request.headers["x-goog-api-key"] == "gm-key")
      #expect(request.headers["Content-Type"] == "application/json")
      #expect(request.sensitiveHeaderNames.contains("x-goog-api-key"))
    }

    let req1Body = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(req1Body["continuation_token"] == nil)
    #expect(req1Body["store"] == .bool(false))

    let req2Body = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    #expect(req2Body["continuation_token"] == .string("cont_tok_abc123"))
    #expect(req2Body["store"] == .bool(false))
    #expect(req2Body["previous_interaction_id"] == nil)

    // Accumulated across hop 1 + hop 2
    #expect(response.usage.input.totalTokenCount == 110)
    #expect(response.usage.input.cachedTokenCount == 30)
    #expect(response.usage.output.totalTokenCount == 30)
    #expect(response.usage.output.reasoningTokenCount == 15)
  }

  @Test("Structured JSON can span more than two continuation hops")
  func multipleStructuredFragments() async throws {
    let fragments = ["{\"message\":\"", "hello", "\"}"]
    let transport = StubHTTPTransport()
    for (index, text) in fragments.enumerated() {
      let encoded = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
      let status = index < 2 ? "requires_continuation" : "completed"
      transport.enqueue(
        .json(
          body:
            #"{"status":"\#(status)","continuation_token":"hop-\#(index)","steps":[{"type":"model_output","text":\#(encoded)}]}"#
        ))
    }
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test"
    )
    let response = try await LanguageModelSession(model: model).respond(
      to: Prompt("Greeting"), generating: ContinuationPayload.self,
    )
    #expect(response.content.message == "hello")
    #expect(transport.recordedRequests.count == 3)
  }

  @Test(
    "A parseable number can continue across hops without absorbing an empty-object placeholder",
    arguments: [("1", "2", 12.0), ("3", ".14", 3.14), ("3", "{}", 3.0), ("3", "{ }", 3.0)],
  )
  func structuredNumberContinuation(_ values: (String, String, Double)) async throws {
    let transport = StubHTTPTransport([
      .json(
        body:
          #"{"status":"requires_continuation","continuation_token":"next","steps":[{"type":"model_output","text":"\#(values.0)"}]}"#
      ),
      .json(body: #"{"status":"completed","steps":[{"type":"model_output","text":"\#(values.1)"}]}"#),
    ])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test"
    )
    let response = try await LanguageModelSession(model: model).respond(to: "Number", generating: Double.self)
    #expect(response.content == values.2)
  }

  @Test("A trailing empty step cannot replace a complete object from a prior hop", arguments: ["{}", "{ }"])
  func completeObjectContinuation(_ placeholder: String) async throws {
    let transport = StubHTTPTransport([
      .json(
        body:
          #"{"status":"requires_continuation","continuation_token":"next","steps":[{"type":"model_output","text":"{\"message\":\"hello\"}"}]}"#
      ),
      .json(body: #"{"status":"completed","steps":[{"type":"model_output","text":"\#(placeholder)"}]}"#),
    ])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test"
    )
    let result = try await LanguageModelSession(model: model).respond(
      to: "Greet", generating: ContinuationPayload.self,
    )
    #expect(result.content.message == "hello")
  }

  @Test("A failed interaction keeps the outer error code and inner message", arguments: [true, false])
  func outerFailureCode(streaming: Bool) async throws {
    let body = #"{"code":503,"interaction":{"status":"failed","message":"Busy"}}"#
    let reply: StubHTTPResponse =
      streaming ? .stream(chunks: [Data("event: interaction.completed\ndata: \(body)\n\n".utf8)]) : .json(body: body)
    let transport = StubHTTPTransport([reply])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test",
      configure: { $0.options = .init(execution: .init(retryPolicy: .disabled)) },
    )
    do {
      try await LanguageModelSession(model: model).respond(to: "Hi")
      Issue.record("Expected a server error")
    } catch let error as RemoteModelError {
      guard case .serverError(_, _, _, let message) = error else { throw error }
      #expect(error.statusCode == 503)
      #expect(error.isRetryable)
      #expect(message == "Busy")
      #expect(!error.localizedDescription.contains(message))
    }
  }

  @Test("Gemini error markers preserve the actual HTTP status or absence of one", arguments: [true, false])
  func flatErrorMarker(withStatus: Bool) async throws {
    let body = withStatus ? #"{"type":"error","status":402}"# : #"{"type":"error"}"#
    let transport = StubHTTPTransport([.json(body: body)])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test",
      configure: { $0.options = .init(execution: .init(retryPolicy: .disabled)) },
    )
    do {
      try await LanguageModelSession(model: model).respond(to: "Hello")
      Issue.record("Expected the provider error")
    } catch let error as RemoteModelError {
      #expect(error.statusCode == (withStatus ? 402 : nil))
      if case .quotaExceeded = error {
        #expect(withStatus)
      } else {
        #expect(!withStatus)
      }
      #expect(!error.isRetryable)
    }
  }

  @Test("A cancelled status update prevents a retry on disconnect")
  func cancellationStatusUpdate() async throws {
    let frame = #"data: {"event_type":"interaction.status_update","interaction":{"status":"cancelled"}}"# + "\n\n"
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(frame.utf8)], trailingError: URLError(.networkConnectionLost)),
      try .sseFixture(named: "gemini-text-streaming.sse"),
    ])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test"
    )
    await #expect(throws: CancellationError.self) {
      try await LanguageModelSession(model: model).respond(to: "Greet")
    }
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("A disconnect after the continuation token never replays or re-bills the initial hop")
  func terminalHopBeforeDisconnect() async throws {
    let first =
      #"data: {"event_type":"interaction.completed","interaction":{"status":"requires_continuation","continuation_token":"next","usage":{"total_input_tokens":100}}}"#
      + "\n\n"
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(first.utf8)], trailingError: URLError(.networkConnectionLost)),
      .json(
        body:
          #"{"status":"completed","steps":[{"type":"model_output","text":"Done"}],"usage":{"total_input_tokens":12}}"#),
    ])
    let totals = Mutex<[Int]>([])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test",
      configure: { $0.tokenUsageObserver = { value in totals.withLock { $0.append(value.inputTokens) } } },
    )
    let result = try await LanguageModelSession(model: model).respond(to: "Continue")
    #expect(result.content == "Done")
    #expect(totals.withLock { $0 } == [112])
    try #require(transport.recordedRequests.count == 2)
    let body = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    #expect(body["continuation_token"] == .string("next"))
  }

  @Test("Before output, a 503 retries only the continuation and reports completed usage once")
  func retriesUncommittedContinuation() async throws {
    let transport = StubHTTPTransport([
      .json(
        body:
          #"{"status":"requires_continuation","continuation_token":"next","usage":{"total_input_tokens":10,"total_thought_tokens":2}}"#
      ),
      .json(statusCode: 503, headers: ["Retry-After": "0"], body: #"{"error":{"message":"Busy"}}"#),
      .json(
        body:
          #"{"status":"completed","steps":[{"type":"model_output","text":"Done"}],"usage":{"total_input_tokens":4,"total_output_tokens":3}}"#
      ),
    ])
    let usage = Mutex<[RemoteTokenUsage]>([])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "test",
      configure: {
        $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 1)), maxContinuations: 1)
        $0.tokenUsageObserver = { value in usage.withLock { $0.append(value) } }
      },
    )

    let reply = try await LanguageModelSession(model: model).respond(to: "Continue")
    #expect(reply.content == "Done")
    #expect(reply.usage.input.totalTokenCount == 14)
    #expect(reply.usage.output.totalTokenCount == 5)
    #expect(usage.withLock { $0 } == [.init(inputTokens: 14, outputTokens: 5, reasoningTokens: 2)])
    let tokens = try transport.recordedRequests.map { try TestJSON.parse(try #require($0.body))["continuation_token"] }
    #expect(tokens == [nil, .string("next"), .string("next")])
  }

  @Test("Respects maxContinuations == 0: finishes free-text gracefully and throws ParsingError for structured output")
  func maxContinuationsDisabledBehavior() async throws {
    // Free-text finishes gracefully with accumulated partial text and 1 request
    let freeTextTransport = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(named: "gemini-continuation-hop1.sse", chunking: .whole)
    ])
    let freeTextModel = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      transport: freeTextTransport,
    ).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(maxContinuations: 0) },
    )
    let freeSession = LanguageModelSession(model: freeTextModel)
    let freeResponse = try await freeSession.respond(to: Prompt("Tell a story"))
    #expect(freeResponse.content == "Part one ")
    #expect(freeResponse.usage.input.totalTokenCount == 50)
    #expect(freeResponse.usage.output.totalTokenCount == 20)
    #expect(freeResponse.usage.output.reasoningTokenCount == 12)
    #expect(freeTextTransport.recordedRequests.count == 1)

    // Structured output throws GeneratedContent.ParsingError when continuations are disabled/exhausted
    let structTransport = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(named: "gemini-continuation-hop1.sse", chunking: .whole)
    ])
    let structModel = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      transport: structTransport,
    ).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(maxContinuations: 0) },
    )
    let structSession = LanguageModelSession(model: structModel)
    await #expect(throws: GeneratedContent.ParsingError.self) {
      try await structSession.respond(to: Prompt("Generate JSON"), generating: ContinuationPayload.self)
    }
    #expect(structTransport.recordedRequests.count == 1)
  }

  @Test("Classifies HTTP 402 resource_exhausted as non-retryable quotaExceeded before rate-limiting")
  func classifies402QuotaExceededWithoutRetry() async throws {
    let transport = StubHTTPTransport([
      StubHTTPResponse.json(
        statusCode: 402,
        body: #"{"error":{"code":"resource_exhausted","message":"Billing account quota exhausted."}}"#,
      ),
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
    ])

    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2))) },
    )
    let session = LanguageModelSession(model: model)

    do {
      try await session.respond(to: Prompt("Hello"))
      Issue.record("Expected RemoteModelError.quotaExceeded")
    } catch let error as RemoteModelError {
      guard case .quotaExceeded = error else {
        Issue.record("Expected RemoteModelError.quotaExceeded, got \(error)")
        return
      }
      #expect(error.isRetryable == false)
      #expect(error.statusCode == 402)
    } catch {
      Issue.record("Expected RemoteModelError.quotaExceeded, got \(error)")
    }
    // Must NEVER retry depleted quota
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("Maps Google RPC 1-element array API_KEY_INVALID on HTTP 400 to RemoteModelError.unauthorized")
  func mapsGoogleRPCInvalidAPIKeyToUnauthorized() async throws {
    let rpcArrayBody = """
      [
        {
          "error": {
            "code": 400,
            "message": "API key not valid. Please pass a valid API key.",
            "status": "INVALID_ARGUMENT",
            "details": [
              {
                "@type": "type.googleapis.com/google.rpc.ErrorInfo",
                "reason": "API_KEY_INVALID"
              }
            ]
          }
        }
      ]
      """
    let transport = StubHTTPTransport([
      StubHTTPResponse.json(statusCode: 400, body: rpcArrayBody)
    ])
    let model = RemoteEndpoint.gemini(authentication: .apiKey("bad-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(execution: .init(retryPolicy: .disabled)) },
    )
    let session = LanguageModelSession(model: model)

    do {
      try await session.respond(to: Prompt("Hello"))
      Issue.record("Expected RemoteModelError.unauthorized")
    } catch let error as RemoteModelError {
      if case .unauthorized(_, let code, _) = error {
        #expect(code == "API_KEY_INVALID")
      } else {
        Issue.record("Expected unauthorized, got \(error)")
      }
    } catch {
      Issue.record("Expected RemoteModelError.unauthorized, got \(error)")
    }
  }

  @Test("Maps mid-stream SSE safety error to LanguageModelError.guardrailViolation")
  func mapsMidStreamSSESafetyErrorToGuardrailViolation() async throws {
    let safetySSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_safe","status":"in_progress"}}

      event: error
      data: {"event_type":"error","error":{"code":"safety","message":"Response blocked by safety policy."}}

      """
    let transport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
        chunks: [Data(safetySSE.utf8)],
      )
    ])
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(execution: .init(retryPolicy: .disabled)) },
    )
    let session = LanguageModelSession(model: model)

    do {
      try await session.respond(to: Prompt("Unsafe"))
      Issue.record("Expected LanguageModelError.guardrailViolation")
    } catch let error as LanguageModelError {
      if case .guardrailViolation = error {
        // expected
      } else {
        Issue.record("Expected guardrailViolation, got \(error)")
      }
    } catch {
      Issue.record("Expected LanguageModelError.guardrailViolation, got \(error)")
    }
  }

  @Test("Retries transient 503 pre-first-byte, but never retries after first visible channel output")
  func retriesPreOutputOnly() async throws {
    // Pre-output 503 retries and succeeds
    let preOutputTransport = StubHTTPTransport([
      StubHTTPResponse.json(
        statusCode: 503,
        body: #"{"error":{"code":"service_unavailable","message":"Temporary overload"}}"#,
      ),
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
    ])
    let retryPolicy = RetryPolicy(maxRetries: 2)
    let modelA = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      transport: preOutputTransport,
    ).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(execution: .init(retryPolicy: retryPolicy)) },
    )
    let sessionA = LanguageModelSession(model: modelA)
    let responseA = try await sessionA.respond(to: Prompt("Hi"))
    #expect(responseA.content == "你好，世界！")
    #expect(preOutputTransport.recordedRequests.count == 2)

    // Post-output mid-stream 503 MUST NOT retry
    let postOutputErrorSSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_mid","status":"in_progress"}}

      event: step.start
      data: {"event_type":"step.start","index":0,"step":{"type":"model_output"}}

      event: step.delta
      data: {"event_type":"step.delta","index":0,"delta":{"type":"text","text":"Already emitted"}}

      event: error
      data: {"event_type":"error","error":{"code":"service_unavailable","message":"Dropped mid-stream"}}

      """
    let postOutputTransport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
        chunks: [Data(postOutputErrorSSE.utf8)],
      ),
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
    ])
    let modelB = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      transport: postOutputTransport,
    ).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(execution: .init(retryPolicy: retryPolicy)) },
    )
    let sessionB = LanguageModelSession(model: modelB)

    do {
      try await sessionB.respond(to: Prompt("Hi"))
      Issue.record("Expected RemoteModelError.serverError")
    } catch let error as RemoteModelError {
      guard case .serverError(let statusCode, let providerCode, _, _) = error else { throw error }
      #expect(statusCode == nil)
      #expect(providerCode == "service_unavailable")
      #expect(error.isRetryable)
    } catch {
      Issue.record("Expected RemoteModelError.serverError, got \(error)")
    }
    #expect(postOutputTransport.recordedRequests.count == 1)
  }

  @Test("Propagates CancellationError strictly without retrying and cancels underlying transport stream")
  func propagatesCancellationStrictly() async throws {
    let controller = StubHTTPStreamController()
    let transport = StubHTTPTransport([
      .controlledStream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
        controller: controller,
      )
    ])
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2))) },
    )
    let session = LanguageModelSession(model: model)

    let task = Task {
      try await session.respond(to: Prompt("Wait"))
    }
    try await controller.waitUntilAttached()
    controller.yield(
      "event: interaction.created\ndata: {\"event_type\":\"interaction.created\",\"interaction\":{\"id\":\"c\",\"status\":\"in_progress\"}}\n\n"
    )
    task.cancel()
    try await controller.waitUntilCancelled()

    do {
      _ = try await task.value
      Issue.record("Expected CancellationError")
    } catch is CancellationError {
      // expected
    } catch {
      Issue.record("Expected CancellationError, got \(error)")
    }
    #expect(transport.recordedRequests.count == 1)
    #expect(transport.streamCancelCount == 1)
  }

  @Test("Decodes statusless mid-stream errors without fabricating HTTP 500 or retrying and cancels stream")
  func decodesStatuslessMidStreamErrorWithoutFabricatingHTTP500() async throws {
    // 1. Mid-stream SSE `error` event with unknown code and no HTTP status on an open controlled stream
    let sseController = StubHTTPStreamController()
    let sseTransport = StubHTTPTransport([
      .controlledStream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
        controller: sseController,
      ),
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
    ])
    let retryPolicy = RetryPolicy(maxRetries: 2)
    let sseModel = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      transport: sseTransport,
    ).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(execution: .init(retryPolicy: retryPolicy)) },
    )
    let sseSession = LanguageModelSession(model: sseModel)

    let sseTask = Task {
      try await sseSession.respond(to: Prompt("Trigger statusless SSE error"))
    }
    try await sseController.waitUntilAttached()
    sseController.yield(
      "event: interaction.created\n"
        + "data: {\"event_type\":\"interaction.created\",\"interaction\":{\"id\":\"int_err\",\"status\":\"in_progress\"}}\n\n"
        + "event: error\n"
        + "data: {\"event_type\":\"error\",\"error\":{\"code\":\"unknown_stream_fault\",\"message\":\"Stream aborted without HTTP status\"}}\n\n"
    )
    try await sseController.waitUntilCancelled()

    do {
      _ = try await sseTask.value
      Issue.record("Expected RemoteModelError.providerError")
    } catch let error as RemoteModelError {
      if case .providerError(let code, let message) = error {
        #expect(error.statusCode == nil)
        #expect(code == "unknown_stream_fault")
        #expect(error.providerCode == "unknown_stream_fault")
        #expect(message.contains("Stream aborted without HTTP status"))
      } else {
        Issue.record("Expected providerError, got \(error)")
      }
    } catch {
      Issue.record("Expected RemoteModelError.providerError, got \(error)")
    }
    #expect(sseTransport.recordedRequests.count == 1)
    #expect(sseTransport.streamCancelCount == 1)

    // 2. `interaction.completed` with `status == "failed"` and statusless error code
    let failedSSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_fail","status":"in_progress"}}

      event: interaction.completed
      data: {"event_type":"interaction.completed","interaction":{"id":"int_fail","status":"failed","errors":[{"code":"custom_failure","message":"Interaction failed without HTTP status"}]}}

      """
    let failedTransport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
        chunks: [Data(failedSSE.utf8)],
      ),
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
    ])
    let failedModel = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      transport: failedTransport,
    ).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: { $0.options = .init(execution: .init(retryPolicy: retryPolicy)) },
    )
    let failedSession = LanguageModelSession(model: failedModel)

    do {
      try await failedSession.respond(to: Prompt("Trigger failed interaction"))
      Issue.record("Expected RemoteModelError.providerError")
    } catch let error as RemoteModelError {
      if case .providerError(let code, let message) = error {
        #expect(error.statusCode == nil)
        #expect(code == "custom_failure")
        #expect(error.providerCode == "custom_failure")
        #expect(message == "Interaction failed without HTTP status")
      } else {
        Issue.record("Expected providerError, got \(error)")
      }
    } catch {
      Issue.record("Expected RemoteModelError.providerError, got \(error)")
    }
    #expect(failedTransport.recordedRequests.count == 1)
    #expect(failedTransport.streamCancelCount == 1)
  }

  @Test("Falls back usage attachment to .reasoning when a turn emits only reasoning steps")
  func fallsBackUsageToReasoningEntry() async throws {
    let reasoningOnlySSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_r_only","status":"in_progress"}}

      event: step.start
      data: {"event_type":"step.start","index":0,"step":{"type":"thought","signature":"SIG_ONLY"}}

      event: step.delta
      data: {"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","content":{"type":"text","text":"Silent reasoning"}}}

      event: step.stop
      data: {"event_type":"step.stop","index":0}

      event: interaction.completed
      data: {"event_type":"interaction.completed","interaction":{"id":"int_r_only","status":"completed","usage":{"total_input_tokens":25,"total_cached_tokens":5,"total_output_tokens":0,"total_thought_tokens":40}}}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
        chunks: [Data(reasoningOnlySSE.utf8)],
      )
    ])
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen"
    )
    let session = LanguageModelSession(model: model)
    // LanguageModelSession expects a response entry when returning String, so it throws
    // an empty-response error, while still ingesting the usage attached to `.reasoning`.
    _ = try? await session.respond(to: Prompt("Think only"))

    #expect(session.usage.input.totalTokenCount == 25)
    #expect(session.usage.input.cachedTokenCount == 5)
    #expect(session.usage.output.totalTokenCount == 40)
    #expect(session.usage.output.reasoningTokenCount == 40)
  }

  @Test("Does not double-count token usage when a pre-commit retryable failed interaction carries usage")
  func doesNotDoubleCountUsageOnRetryableFailedInteraction() async throws {
    let failedRetryableSSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_fail_retry","status":"in_progress"}}

      event: interaction.completed
      data: {"event_type":"interaction.completed","interaction":{"id":"int_fail_retry","status":"failed","error":{"code":"service_unavailable","message":"Temporarily busy"},"usage":{"total_input_tokens":100,"total_output_tokens":50,"total_thought_tokens":10}}}

      data: [DONE]

      """
    let successSSE = """
      event: interaction.created
      data: {"event_type":"interaction.created","interaction":{"id":"int_ok_retry","status":"in_progress"}}

      event: step.start
      data: {"event_type":"step.start","index":0,"step":{"type":"model_output"}}

      event: step.delta
      data: {"event_type":"step.delta","index":0,"delta":{"type":"text","text":"Recovered cleanly."}}

      event: step.stop
      data: {"event_type":"step.stop","index":0}

      event: interaction.completed
      data: {"event_type":"interaction.completed","interaction":{"id":"int_ok_retry","status":"completed","usage":{"total_input_tokens":12,"total_output_tokens":5,"total_thought_tokens":3}}}

      data: [DONE]

      """
    let observedUsage = Mutex<[RemoteTokenUsage]>([])
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(failedRetryableSSE.utf8)]),
      .stream(chunks: [Data(successSSE.utf8)]),
    ])
    let model = RemoteEndpoint.gemini(authentication: .apiKey("gm-key"), transport: transport).interactionsModel(
      id: "gemini-4-hydrogen",
      configure: {
        $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 1)))
        $0.tokenUsageObserver = { usage in
          observedUsage.withLock { $0.append(usage) }
        }
      },
    )
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(to: Prompt("Retry test"))
    #expect(response.content == "Recovered cleanly.")
    #expect(transport.recordedRequests.count == 2)
    #expect(
      observedUsage.withLock { $0 } == [
        RemoteTokenUsage(inputTokens: 12, outputTokens: 8, cachedInputTokens: 0, reasoningTokens: 3)
      ])
    #expect(session.usage.input.totalTokenCount == 12)
    #expect(session.usage.output.totalTokenCount == 8)
    #expect(session.usage.output.reasoningTokenCount == 3)
  }

  @Test("Rejects HTTP 200 Gemini unary and untyped SSE error envelopes while honoring Retry-After and x-should-retry")
  func rejectsHTTP200ErrorEnvelopesHonoringRetryHeaders() async throws {
    let okSSE = try Fixtures.loadData(named: "gemini-text-streaming.sse")

    // 1. Bare unary HTTP 200 `{"error": ...}` with `x-should-retry: false` is never silently completed.
    let unaryErrorTransport = StubHTTPTransport([
      .json(
        statusCode: 200,
        headers: ["x-should-retry": "false"],
        body: #"{"error":{"code":503,"status":"UNAVAILABLE","message":"Gemini overloaded"}}"#,
      ),
      .stream(chunks: [okSSE]),
    ])
    let unaryErrorModel = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      transport: unaryErrorTransport,
    ).interactionsModel(
      id: "gemini-2.5-flash",
      configure: { $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2))) },
    )
    do {
      try await LanguageModelSession(model: unaryErrorModel).respond(to: Prompt("Hi"))
      Issue.record("Expected RemoteModelError.serverError without retry")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, _, _, let message) = error {
        #expect(statusCode == 503)
        #expect(message == "Gemini overloaded")
      } else {
        Issue.record("Expected serverError(503), got \(error)")
      }
    }
    #expect(unaryErrorTransport.recordedRequests.count == 1)

    // 2. Google RPC 1-element array error on HTTP 200 JSON honors Retry-After > longestServerWait.
    let rpcArrayTransport = StubHTTPTransport([
      .json(
        statusCode: 200,
        headers: ["Retry-After": "120"],
        body: #"[{"error":{"code":429,"status":"TOO_MANY_REQUESTS","message":"Rate limited"}}]"#,
      )
    ])
    let rpcArrayModel = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      transport: rpcArrayTransport,
    ).interactionsModel(
      id: "gemini-2.5-flash",
      configure: {
        $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2, longestServerWait: .seconds(5))))
      },
    )
    do {
      try await LanguageModelSession(model: rpcArrayModel).respond(to: Prompt("Hi"))
      Issue.record("Expected LanguageModelError.rateLimited without retry")
    } catch LanguageModelError.rateLimited(let details) {
      #expect(details.resetDate != nil)
    }
    #expect(rpcArrayTransport.recordedRequests.count == 1)

    // 3. Untyped SSE frame `data: {"error": ...}` cancels stalled stream immediately and honors x-should-retry: false.
    let bareSSEController = StubHTTPStreamController()
    bareSSEController.yield(#"data: {"error":{"code":"overloaded","message":"Untyped Gemini error"}}"# + "\n\n")
    let bareSSETransport = StubHTTPTransport([
      .controlledStream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream", "x-should-retry": "false"]),
        controller: bareSSEController,
      ),
      .stream(chunks: [okSSE]),
    ])
    let bareSSEModel = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      transport: bareSSETransport,
    ).interactionsModel(
      id: "gemini-2.5-flash",
      configure: {
        $0.options = .init(execution: .init(sseIdleTimeout: .seconds(2), retryPolicy: .init(maxRetries: 2)))
      },
    )
    do {
      try await LanguageModelSession(model: bareSSEModel).respond(to: Prompt("Hi"))
      Issue.record("Expected RemoteModelError.serverError for untyped SSE error")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, _) = error {
        #expect(statusCode == nil)
        #expect(providerCode == "overloaded")
      } else {
        Issue.record("Expected serverError(nil), got \(error)")
      }
    }
    #expect(bareSSEController.isCancelled == true)
    #expect(bareSSETransport.recordedRequests.count == 1)

    // 4. Unary JSON with explicit `"error": null` succeeds normally.
    let validUnaryJSON = """
      {
        "interaction": {
          "id": "int_ok",
          "status": "completed",
          "error": null,
          "steps": [
            {"type": "model_output", "content": [{"type": "text", "text": "Unary Gemini OK"}]}
          ]
        }
      }
      """
    let validUnaryTransport = StubHTTPTransport([.json(statusCode: 200, body: validUnaryJSON)])
    let validUnaryModel = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      transport: validUnaryTransport,
    ).interactionsModel(
      id: "gemini-2.5-flash"
    )
    let reply = try await LanguageModelSession(model: validUnaryModel).respond(to: Prompt("Hi"))
    #expect(reply.content == "Unary Gemini OK")

    // 5. Cancelled unary Gemini JSON carrying a transient error throws CancellationError with zero retries.
    let cancelledUnaryTransport = StubHTTPTransport([
      .json(
        statusCode: 200,
        body:
          #"{"interaction":{"id":"int_cancel","status":"cancelled","error":{"code":"service_unavailable","message":"Cancelled"}}}"#,
      ),
      .stream(chunks: [okSSE]),
    ])
    let cancelledUnaryModel = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      transport: cancelledUnaryTransport,
    ).interactionsModel(
      id: "gemini-2.5-flash",
      configure: { $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2))) },
    )
    await #expect(throws: CancellationError.self) {
      try await LanguageModelSession(model: cancelledUnaryModel).respond(to: Prompt("Hi"))
    }
    #expect(cancelledUnaryTransport.recordedRequests.count == 1)

    // 6. Unary `status: "failed"` carrying partial `steps` (without `error` key) MUST NOT commit
    //    partial output before failing, so pre-commit retry succeeds with clean output.
    let failedWithStepsJSON = """
      {
        "interaction": {
          "id": "int_fail_steps",
          "status": "failed",
          "steps": [
            {"type": "model_output", "content": [{"type": "text", "text": "LEAKED_PARTIAL"}]}
          ]
        }
      }
      """
    let retryCleanTransport = StubHTTPTransport([
      .json(statusCode: 200, body: failedWithStepsJSON),
      .stream(chunks: [okSSE]),
    ])
    let retryCleanModel = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      transport: retryCleanTransport,
    ).interactionsModel(
      id: "gemini-2.5-flash",
      configure: { $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 1))) },
    )
    let cleanReply = try await LanguageModelSession(model: retryCleanModel).respond(to: Prompt("Hi"))
    #expect(cleanReply.content == "你好，世界！")
    #expect(!cleanReply.content.contains("LEAKED_PARTIAL"))
    #expect(retryCleanTransport.recordedRequests.count == 2)

    // 7. Outer top-level `error` alongside an `interaction` object (both non-failed and failed)
    //    preserves the outer classification and Retry-After instead of falling back to synthetic server_error.
    let outerWithInteractionTransport = StubHTTPTransport([
      .json(
        statusCode: 200,
        headers: ["Retry-After": "120"],
        body:
          #"{"interaction":{"id":"int_outer","status":"failed"},"error":{"code":429,"message":"Outer rate limit"}}"#,
      ),
      .json(
        statusCode: 200,
        headers: ["x-should-retry": "false"],
        body:
          #"{"interaction":{"id":"int_outer_2","status":"completed"},"error":{"code":"overloaded","message":"Outer overload"}}"#,
      ),
    ])
    let outerWithInteractionModel = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      transport: outerWithInteractionTransport,
    ).interactionsModel(
      id: "gemini-2.5-flash",
      configure: {
        $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2, longestServerWait: .seconds(5))))
      },
    )
    do {
      try await LanguageModelSession(model: outerWithInteractionModel).respond(to: Prompt("Hi"))
      Issue.record("Expected LanguageModelError.rateLimited from outer error alongside failed interaction")
    } catch LanguageModelError.rateLimited(let details) {
      #expect(details.resetDate != nil)
    }
    do {
      try await LanguageModelSession(model: outerWithInteractionModel).respond(to: Prompt("Hi"))
      Issue.record("Expected RemoteModelError.serverError(nil) from outer error alongside completed interaction")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, let msg) = error {
        #expect(statusCode == nil)
        #expect(providerCode == "overloaded")
        #expect(msg == "Outer overload")
      } else {
        Issue.record("Expected serverError(nil), got \(error)")
      }
    }
    #expect(outerWithInteractionTransport.recordedRequests.count == 2)

    // 8. Flat failure with `status: "error"` preserves `code: 429` and `message` as rateLimited
    //    (both unary JSON and `interaction.completed` SSE) instead of synthesizing `server_error`.
    let flatStatusErrorSSE =
      "event: interaction.completed\n"
      + #"data: {"event_type":"interaction.completed","interaction":{"id":"int_flat_sse","status":"error","code":429,"message":"Flat SSE rate limit"}}"#
      + "\n\n"
    let flatStatusTransport = StubHTTPTransport([
      .json(
        statusCode: 200,
        headers: ["Retry-After": "120"],
        body: #"{"status":"error","code":429,"message":"Flat unary rate limit"}"#,
      ),
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream", "Retry-After": "120"]),
        chunks: [Data(flatStatusErrorSSE.utf8)],
      ),
    ])
    let flatStatusModel = RemoteEndpoint.gemini(
      authentication: .apiKey("gm-key"),
      transport: flatStatusTransport,
    ).interactionsModel(
      id: "gemini-2.5-flash",
      configure: {
        $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2, longestServerWait: .seconds(5))))
      },
    )
    for _ in 0..<2 {
      do {
        try await LanguageModelSession(model: flatStatusModel).respond(to: Prompt("Hi"))
        Issue.record("Expected LanguageModelError.rateLimited for flat status=error payload")
      } catch LanguageModelError.rateLimited(let details) {
        #expect(details.resetDate != nil)
      }
    }
    #expect(flatStatusTransport.recordedRequests.count == 2)
  }

  @Test(
    "Unary Gemini 2xx non-JSON or non-object payloads throw incompatibleEndpoint with the HTTP status",
    arguments: [(200, "not-json"), (201, "[1, 2]"), (200, "\"plain\"")],
  )
  func unaryMalformedJSONThrowsIncompatibleEndpoint(_ sample: (status: Int, body: String)) async throws {
    let transport = StubHTTPTransport([.json(statusCode: sample.status, body: sample.body)])
    let model = RemoteEndpoint.gemini(authentication: .none, transport: transport).interactionsModel(
      id: "gemini-2.5-flash",
      configure: { $0.options = .init(execution: .init(retryPolicy: .disabled)) },
    )
    do {
      try await LanguageModelSession(model: model).respond(to: Prompt("Hi"))
      Issue.record("Expected RemoteModelError.incompatibleEndpoint")
    } catch RemoteModelError.incompatibleEndpoint(let status, _, _) {
      #expect(status == sample.status)
    }
  }
}
