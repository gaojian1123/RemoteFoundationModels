import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

@Suite("OpenAIChatCompletionsModel Core")
struct OpenAIChatCompletionsTests {
  @Test("Executor.Configuration includes model options but not endpoint credentials, headers or transport")
  func configurationIsKeylessPureValue() throws {
    let baseURL = RemoteEndpoint.openAIBaseURL
    #expect(baseURL.absoluteString == "https://api.openai.com/v1")
    let defaultOptions = OpenAIChatCompletionsModel.Options.default
    #expect(defaultOptions.structuredOutput == .default)
    #expect(defaultOptions.tools.schema.strict)
    #expect(defaultOptions.tools.parallelToolCalls == nil)
    #expect(defaultOptions.imageEncoding == .default)
    #expect(defaultOptions.audio == nil)
    #expect(defaultOptions.audioReplay == .default)
    #expect(defaultOptions.webSearch == nil)

    let endpointA = try RemoteEndpoint.openAI(baseURL: baseURL, authentication: .apiKey("sk-secret-A"))
    let modelA = endpointA.chatModel(id: "gpt-5.2")
    let modelB = try RemoteEndpoint.openAI(
      baseURL: baseURL,
      authentication: .apiKey("sk-secret-B"),
      extraHeaders: ["X-Trace-ID": "chat"],
      transport: StubHTTPTransport(),
    ).chatModel(
      id: "gpt-5.2",
      configure: {
        $0.options = .init()
        $0.tokenUsageObserver = { _ in }
      },
    )
    let differentModel = endpointA.chatModel(id: "gpt-4.1")
    #expect(modelA.baseURL == baseURL)
    #expect(modelA.id == "gpt-5.2")
    #expect(modelA.options == .default)
    #expect(modelA.capabilities.contains(.vision))
    #expect(modelA.capabilities.contains(.guidedGeneration))
    #expect(modelA.capabilities.contains(.reasoning))
    #expect(modelA.capabilities.contains(.toolCalling))
    #expect(modelA.executorConfiguration == modelB.executorConfiguration)
    #expect(modelA.executorConfiguration.hashValue == modelB.executorConfiguration.hashValue)
    #expect(modelA.executorConfiguration != differentModel.executorConfiguration)

    let disabledWatchdog = endpointA.chatModel(id: modelA.id) {
      $0.execution.sseIdleTimeout = nil
    }
    #expect(disabledWatchdog.options.execution.sseIdleTimeout == nil)
    #expect(disabledWatchdog.executorConfiguration != modelA.executorConfiguration)
  }

  @Test("Streams Chat Completions with endpoint headers and reports usage through LanguageModelSession")
  func streamsBasicResponseAndReportsUsage() async throws {
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-basic-stream.sse", chunking: .splitUTF8AndCRLF)
    ])

    let model = RemoteEndpoint.openAI(
      authentication: .apiKey("sk-secret-key-123"),
      extraHeaders: ["X-Trace-ID": "chat", "authorization": "ignored", "content-type": "text/plain"],
      transport: transport,
    ).chatModel(
      id: "gpt-5.2"
    )

    let session = LanguageModelSession(model: model, instructions: "Be brief.")
    var streamedSnapshots: [String] = []
    for try await partial in session.streamResponse(to: "Greet me") {
      streamedSnapshots.append(partial.content)
    }
    let finalText = streamedSnapshots.last ?? ""
    #expect(finalText == "Hello world! 你好")
    #expect(streamedSnapshots.count >= 2)
    #expect(session.usage.input.totalTokenCount == 20)
    #expect(session.usage.input.cachedTokenCount == 5)
    #expect(session.usage.output.totalTokenCount == 12)
    #expect(session.usage.output.reasoningTokenCount == 4)

    let recorded = transport.recordedRequests
    #expect(recorded.count == 1)
    #expect(recorded[0].url.absoluteString == "https://api.openai.com/v1/chat/completions")
    #expect(recorded[0].headers["Authorization"] == "Bearer sk-secret-key-123")
    #expect(recorded[0].headers["X-Trace-ID"] == "chat")
    #expect(recorded[0].headers["Content-Type"] == "application/json")
    #expect(recorded[0].sensitiveHeaderNames.contains("authorization"))

    let body = try TestJSON.parse(try #require(recorded[0].body))
    #expect(body["model"] == .string("gpt-5.2"))
    #expect(body["stream"] == .bool(true))
    #expect(body["stream_options"]?["include_usage"] == .bool(true))
  }

  @Test("Official Chat Completions ignores non-official reasoning fields and leaves <think> tags literal")
  func officialChatIgnoresThirdPartyReasoningDialects() async throws {
    let firstSSE = """
      data: {"choices":[{"index":0,"delta":{"reasoning_content":"hidden","reasoning":"hidden2","reasoning_details":[{"type":"reasoning.text","text":"hidden3","signature":"sig"}],"extra_content":{"google":{"thought_signature":"sig-g"}},"content":"<think>literal</think> answer"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let secondSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Follow-up"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(firstSSE.utf8)]),
      .stream(chunks: [Data(secondSSE.utf8)]),
    ])
    let model = RemoteEndpoint.openAI(authentication: .apiKey("sk-test"), transport: transport).chatModel(
      id: "gpt-5.2"
    )
    let session = LanguageModelSession(model: model)
    let first = try await session.respond(to: "First", options: GenerationOptions(maximumResponseTokens: 128))
    #expect(first.content == "<think>literal</think> answer")

    let reasoningEntries = session.transcript.filter {
      if case .reasoning = $0 { return true }
      return false
    }
    #expect(reasoningEntries.isEmpty)

    _ = try await session.respond(to: "Second")
    try #require(transport.recordedRequests.count == 2)
    let req1 = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(req1["max_completion_tokens"] == .integer(128))
    #expect(req1["max_tokens"] == nil)
    #expect(req1["stream_options"]?["include_usage"] == .bool(true))

    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    let assistant = try #require(req2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(assistant["content"] == .string("<think>literal</think> answer"))
    #expect(assistant["reasoning_content"] == nil)
    #expect(assistant["reasoning"] == nil)
    #expect(assistant["reasoning_details"] == nil)
    #expect(assistant["extra_content"] == nil)
  }

  @Test("Counts unlisted reasoning tokens when total_tokens exceeds prompt + completion tokens")
  func countsUnlistedReasoningTokens() async throws {
    let sse = """
      data: {"choices":[{"index":0,"delta":{"content":"42"},"finish_reason":"stop"}]}

      data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":25}}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(sse.utf8)])
    ])
    let model = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://api.example.com/v1")),
      authentication: .none,
      transport: transport,
    ).chatModel(
      id: "gemini-compat-model"
    )
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(to: "Answer")
    #expect(response.content == "42")
    #expect(response.usage.input.totalTokenCount == 10)
    #expect(response.usage.output.reasoningTokenCount == 10)
    #expect(response.usage.output.totalTokenCount == 15)
  }

  @Test("Throws RemoteModelError.responseInterrupted on premature EOF without [DONE] or finish_reason")
  func prematureEOFThrowsResponseInterrupted() async throws {
    let truncated = """
      data: {"choices":[{"index":0,"delta":{"content":"Partial"},"finish_reason":null}]}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(truncated.utf8)])
    ])
    let model = RemoteEndpoint.openAI(authentication: .apiKey("sk-test"), transport: transport).chatModel(
      id: "gpt-5.2",
      configure: { $0.options = .init(execution: .init(retryPolicy: .disabled)) },
    )
    let session = LanguageModelSession(model: model)
    do {
      try await session.respond(to: "Hello")
      Issue.record("Expected RemoteModelError.responseInterrupted")
    } catch let error as RemoteModelError {
      if case .responseInterrupted = error {
        // expected
      } else {
        Issue.record("Expected responseInterrupted, got \(error)")
      }
    }
  }

  @Test("Retries transient 503 pre-first-byte under RetryPolicy, never retries after visible output")
  func retriesPreFirstByteOnly() async throws {
    let okSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Recovered"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .json(statusCode: 503, body: #"{"error":{"message":"Temporarily overloaded"}}"#),
      .stream(chunks: [Data(okSSE.utf8)]),
    ])
    let model = RemoteEndpoint.openAI(authentication: .apiKey("sk-test"), transport: transport).chatModel(
      id: "gpt-5.2",
      configure: { $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2))) },
    )
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(to: "Hi")
    #expect(response.content == "Recovered")
    #expect(transport.recordedRequests.count == 2)

    // Post-first-byte error must NOT be retried even when maxRetries > 0
    let postOutputTransport = StubHTTPTransport([
      .stream(
        chunks: [
          Data(
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Started\"},\"finish_reason\":null}]}\n\n".utf8)
        ],
        trailingError: URLError(.networkConnectionLost),
      ),
      .stream(chunks: [Data(okSSE.utf8)]),
    ])
    let postModel = RemoteEndpoint.openAI(
      authentication: .apiKey("sk-test"),
      transport: postOutputTransport,
    ).chatModel(
      id: "gpt-5.2",
      configure: { $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2))) },
    )
    let postSession = LanguageModelSession(model: postModel)
    do {
      try await postSession.respond(to: "Hi again")
      Issue.record("Expected failure without retry after visible output")
    } catch is RemoteModelError {
      #expect(postOutputTransport.recordedRequests.count == 1)
    }
  }

  @Test("Handles non-streaming application/json response gracefully even when stream: true was requested")
  func handlesNonStreamingJSONFallback() async throws {
    let jsonBody = """
      {
        "id": "chatcmpl-json",
        "choices": [
          {
            "index": 0,
            "message": { "role": "assistant", "content": "Unary reply" },
            "finish_reason": "stop"
          }
        ],
        "usage": { "prompt_tokens": 8, "completion_tokens": 4, "total_tokens": 12 }
      }
      """
    let transport = StubHTTPTransport([
      .json(statusCode: 200, body: jsonBody)
    ])
    let model = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://proxy.example.com/compatible-mode")),
      authentication: .apiKey("sk-test"),
      transport: transport,
    ).chatModel(
      id: "qwen-test"
    )
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(to: "Ping")
    #expect(response.content == "Unary reply")
    #expect(
      transport.recordedRequests[0].url.absoluteString == "https://proxy.example.com/compatible-mode/chat/completions")
  }

  @Test("Exposes resolved public endpointURL (including v1.0 and classic Azure with query) and validates Executor init")
  func exposesPublicEndpointURLAndValidatesConfiguration() throws {
    let bare = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://api.openai.com")), authentication: .none,
    ).chatModel(
      id: "gpt-5.2"
    )
    #expect(bare.endpointURL.absoluteString == "https://api.openai.com/chat/completions")

    let v10 = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://api.example.com/v1.0")), authentication: .none,
    ).chatModel(
      id: "gpt-5.2"
    )
    #expect(v10.endpointURL.absoluteString == "https://api.example.com/v1.0/chat/completions")

    let azureClassic = try RemoteEndpoint.openAI(
      baseURL: try #require(
        URL(
          string:
            "https://my-resource.openai.azure.com/openai/deployments/gpt-4o?api-version=2024-10-21#section"
        )
      ),
      authentication: .none,
    ).chatModel(
      id: "gpt-4o"
    )
    #expect(
      azureClassic.endpointURL.absoluteString
        == "https://my-resource.openai.azure.com/openai/deployments/gpt-4o/chat/completions?api-version=2024-10-21")

    // Blank modelID rejected
    do {
      let blankModel = RemoteEndpoint.openAI(authentication: .none).chatModel(
        id: "  "
      )
      _ = try OpenAIChatCompletionsModel.Executor(configuration: blankModel.executorConfiguration)
      Issue.record("Expected invalidConfiguration for blank modelID")
    } catch let error as RemoteModelError {
      if case .invalidConfiguration = error {
        // expected
      } else {
        Issue.record("Expected invalidConfiguration, got \(error)")
      }
    }
  }

  @Test("Chat rejects blank custom reasoning effort and preserves nonblank values")
  func customReasoningLevel() async throws {
    let okSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"OK"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([.stream(chunks: [Data(okSSE.utf8)])])
    let model = RemoteEndpoint.openAI(authentication: .apiKey("sk-test"), transport: transport).chatModel(
      id: "gpt-5.2"
    )
    let session = LanguageModelSession(model: model)
    await #expect {
      _ = try await session.respond(to: "Blank effort", contextOptions: ContextOptions(reasoningLevel: .custom("  ")))
    } throws: { error in
      guard case RemoteModelError.invalidRequest = error else { return false }
      return true
    }
    try #require(transport.recordedRequests.isEmpty)
    try await session.respond(
      to: "Custom effort",
      contextOptions: ContextOptions(reasoningLevel: .custom("  high  ")),
    )

    let request = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
    #expect(request["reasoning_effort"] == .string("  high  "))
  }

  @Test("Ignores explicit null error field on successful streaming and unary Chat Completions payloads")
  func ignoresNullErrorFieldOnValidResponses() async throws {
    let sseWithNullError = """
      data: {"choices":[{"index":0,"delta":{"content":"Stream OK"},"finish_reason":"stop"}],"error":null}

      data: [DONE]

      """
    let unaryWithNullError = """
      {"choices":[{"index":0,"message":{"role":"assistant","content":"Unary OK"},"finish_reason":"stop"}],"error":null}
      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(sseWithNullError.utf8)]),
      .json(statusCode: 200, body: unaryWithNullError),
    ])
    let model = RemoteEndpoint.openAI(authentication: .apiKey("sk-test"), transport: transport).chatModel(
      id: "gpt-5.2"
    )
    let session = LanguageModelSession(model: model)
    let streamed = try await session.respond(to: "First")
    #expect(streamed.content == "Stream OK")
    let unary = try await session.respond(to: "Second")
    #expect(unary.content == "Unary OK")
  }

  @Test(
    "Failed or cancelled Chat choices emit neither text nor usage",
    arguments: [("failed", "stop"), ("cancelled", "stop"), ("failed", "cancelled")], [true, false],
  )
  func unsuccessfulChatChoices(_ markers: (String, String), streaming: Bool) async throws {
    let field = streaming ? "delta" : "message"
    let (status, reason) = markers
    let cancelled = status == "cancelled" || reason == "cancelled"
    let payload =
      #"{"status":"\#(status)","error":null,"code":503,"message":"Busy","choices":[{"index":0,"\#(field)":{"content":"ignore"},"finish_reason":"\#(reason)"}],"usage":{"prompt_tokens":20,"completion_tokens":5}}"#
    let reply: StubHTTPResponse =
      streaming ? .stream(chunks: [Data("data: \(payload)\n\ndata: [DONE]\n\n".utf8)]) : .json(body: payload)
    let transport = StubHTTPTransport([reply])
    let usage = Mutex<[RemoteTokenUsage]>([])
    let model = RemoteEndpoint.openAI(authentication: .none, transport: transport).chatModel(
      id: "test",
      configure: {
        $0.options = .init(execution: .init(retryPolicy: .disabled))
        $0.tokenUsageObserver = { value in usage.withLock { $0.append(value) } }
      },
    )
    let session = LanguageModelSession(model: model)
    do {
      for try await partial in session.streamResponse(to: "Hi") {
        #expect(partial.content.isEmpty)
      }
      Issue.record("Expected \(status) to fail the turn")
    } catch is CancellationError {
      #expect(cancelled)
    } catch let error as RemoteModelError {
      #expect(!cancelled)
      #expect(error.statusCode == 503)
    }
    #expect(usage.withLock { $0.isEmpty })
  }

  @Test("Propagates embedded Chat Completions SSE errors immediately on stalled or dropped streams")
  func propagatesEmbeddedSSEErrorsImmediatelyOnStalledOrDroppedStreams() async throws {
    let overloadedSSE = #"data: {"error":{"code":"overloaded","message":"Backend busy"}}"# + "\n\n"
    let rateLimitedSSE =
      "event: error\n"
      + #"data: {"error":{"code":"rate_limit_exceeded","message":"Slow down"}}"#
      + "\n\n"

    // 1. Stalled SSE stream after embedded error honors x-should-retry: false and cancels immediately.
    let stalledController = StubHTTPStreamController()
    stalledController.yield(overloadedSSE)
    let stalledTransport = StubHTTPTransport([
      .controlledStream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream", "x-should-retry": "false"]),
        controller: stalledController,
      ),
      try .sseFixture(named: "openai-chat-basic-stream.sse", chunking: .whole),
    ])
    let stalledModel = RemoteEndpoint.openAI(
      authentication: .apiKey("sk-test"),
      transport: stalledTransport,
    ).chatModel(
      id: "gpt-5.2",
      configure: {
        $0.options = .init(execution: .init(sseIdleTimeout: .seconds(2), retryPolicy: .init(maxRetries: 2)))
      },
    )
    do {
      try await LanguageModelSession(model: stalledModel).respond(to: "Hello")
      Issue.record("Expected RemoteModelError.serverError without retry")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, _) = error {
        #expect(statusCode == nil)
        #expect(providerCode == "overloaded")
      } else {
        Issue.record("Expected serverError(nil), got \(error)")
      }
    }
    #expect(stalledController.isCancelled == true)
    #expect(stalledTransport.recordedRequests.count == 1)

    // 2. Dropped SSE stream after embedded error honors Retry-After without retrying the trailing URLError.
    let droppedTransport = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream", "Retry-After": "120"]),
        chunks: [Data(rateLimitedSSE.utf8)],
        trailingError: URLError(.networkConnectionLost),
      ),
      try .sseFixture(named: "openai-chat-basic-stream.sse", chunking: .whole),
    ])
    let droppedModel = RemoteEndpoint.openAI(
      authentication: .apiKey("sk-test"),
      transport: droppedTransport,
    ).chatModel(
      id: "gpt-5.2",
      configure: {
        $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2, longestServerWait: .seconds(5))))
      },
    )
    do {
      try await LanguageModelSession(model: droppedModel).respond(to: "Hello")
      Issue.record("Expected LanguageModelError.rateLimited without retrying trailing network error")
    } catch LanguageModelError.rateLimited(let details) {
      #expect(details.resetDate != nil)
    }
    #expect(droppedTransport.recordedRequests.count == 1)

    // 3. Untagged flat SSE frame `data: {"type":"error","code":"overloaded"}` surfaces immediately on a stalled stream
    //    and honors x-should-retry: false instead of waiting for the idle watchdog.
    let flatSSEController = StubHTTPStreamController()
    flatSSEController.yield(#"data: {"type":"error","code":"overloaded"}"# + "\n\n")
    let flatSSETransport = StubHTTPTransport([
      .controlledStream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream", "x-should-retry": "false"]),
        controller: flatSSEController,
      ),
      try .sseFixture(named: "openai-chat-basic-stream.sse", chunking: .whole),
    ])
    let flatSSEModel = RemoteEndpoint.openAI(
      authentication: .apiKey("sk-test"),
      transport: flatSSETransport,
    ).chatModel(
      id: "gpt-5.2",
      configure: {
        $0.options = .init(execution: .init(sseIdleTimeout: .seconds(2), retryPolicy: .init(maxRetries: 2)))
      },
    )
    do {
      try await LanguageModelSession(model: flatSSEModel).respond(to: "Hello")
      Issue.record("Expected RemoteModelError.serverError(nil) for flat untagged SSE error")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, _) = error {
        #expect(statusCode == nil)
        #expect(providerCode == "overloaded")
      } else {
        Issue.record("Expected serverError(nil), got \(error)")
      }
    }
    #expect(flatSSEController.isCancelled == true)
    #expect(flatSSETransport.recordedRequests.count == 1)
  }

  @Test("An explicit error event cannot be mistaken for a usage-only frame")
  func rejectErrorWithUsage() async throws {
    let frame =
      #"data: {"type":"error","code":503,"message":"Busy","usage":{"prompt_tokens":20}}"# + "\n\ndata: [DONE]\n\n"
    let transport = StubHTTPTransport([.stream(chunks: [Data(frame.utf8)])])
    let model = RemoteEndpoint.openAI(authentication: .none, transport: transport).chatModel(
      id: "test",
      configure: {
        $0.options = .init(execution: .init(retryPolicy: .disabled))
        $0.tokenUsageObserver = { _ in Issue.record("An error frame must not report usage") }
      },
    )
    do {
      try await LanguageModelSession(model: model).respond(to: "Hi")
      Issue.record("Expected remote error")
    } catch let error as RemoteModelError {
      #expect(error.statusCode == 503)
    }
  }

  @Test("Unary HTTP 200 JSON embedded errors honor retry limits and suppression in Chat Completions")
  func unaryJSONEmbeddedErrorsHonorRetryLimitsAndSuppression() async throws {
    let baseURL = RemoteEndpoint.openAIBaseURL
    let okJSON = #"{"choices":[{"index":0,"message":{"role":"assistant","content":"OK"},"finish_reason":"stop"}]}"#
    let overloadedJSON = #"{"error":{"code":"overloaded","message":"Backend busy"}}"#
    let rateLimitedJSON = #"{"error":{"code":"rate_limit_exceeded","message":"Slow down"}}"#
    let invalidRequestJSON = #"{"error":{"code":"invalid_request","message":"Bad input"}}"#

    // 1. x-should-retry: false suppresses retries on a retryable embedded error.
    let noRetryTransport = StubHTTPTransport([
      .json(statusCode: 200, headers: ["x-should-retry": "false"], body: overloadedJSON),
      .json(statusCode: 200, body: okJSON),
    ])
    let noRetryModel = try RemoteEndpoint.openAI(
      baseURL: baseURL, authentication: .apiKey("sk-test"), transport: noRetryTransport,
    ).chatModel(
      id: "gpt-5.2",
      configure: { $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2))) },
    )
    do {
      try await LanguageModelSession(model: noRetryModel).respond(to: "Hello")
      Issue.record("Expected RemoteModelError.serverError without retry")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, _) = error {
        #expect(statusCode == nil)
        #expect(providerCode == "overloaded")
      } else {
        Issue.record("Expected serverError(nil), got \(error)")
      }
    }
    #expect(noRetryTransport.recordedRequests.count == 1)

    // 2. Retry-After exceeding longestServerWait fails fast with zero retries.
    let retryAfterTransport = StubHTTPTransport([
      .json(statusCode: 200, headers: ["Retry-After": "120"], body: rateLimitedJSON),
      .json(statusCode: 200, body: okJSON),
    ])
    let retryAfterModel = try RemoteEndpoint.openAI(
      baseURL: baseURL, authentication: .apiKey("sk-test"), transport: retryAfterTransport,
    ).chatModel(
      id: "gpt-5.2",
      configure: {
        $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2, longestServerWait: .seconds(5))))
      },
    )
    do {
      try await LanguageModelSession(model: retryAfterModel).respond(to: "Hello")
      Issue.record("Expected LanguageModelError.rateLimited without retry")
    } catch LanguageModelError.rateLimited(let details) {
      #expect(details.resetDate != nil)
    }
    #expect(retryAfterTransport.recordedRequests.count == 1)

    // 3. HTTP 200 x-should-retry: true does NOT force retry on a non-retryable embedded error.
    let guardTransport = StubHTTPTransport([
      .json(statusCode: 200, headers: ["x-should-retry": "true"], body: invalidRequestJSON),
      .json(statusCode: 200, body: okJSON),
    ])
    let guardModel = try RemoteEndpoint.openAI(
      baseURL: baseURL, authentication: .apiKey("sk-test"), transport: guardTransport,
    ).chatModel(
      id: "gpt-5.2",
      configure: { $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2))) },
    )
    do {
      try await LanguageModelSession(model: guardModel).respond(to: "Hello")
      Issue.record("Expected RemoteModelError.providerError without retry")
    } catch let error as RemoteModelError {
      if case .providerError(let code, let message) = error {
        #expect(code == "invalid_request")
        #expect(error.providerCode == "invalid_request")
        #expect(!message.isEmpty)
      } else {
        Issue.record("Expected providerError, got \(error)")
      }
    }
    #expect(guardTransport.recordedRequests.count == 1)

    // 3b. HTTP 200 `type: "api_error"` / `code: "unsupported_parameter"` parameter rejections map to
    //     non-retryable .providerError without fabricating HTTP 500 or overloading .responseInterrupted.
    for (body, expectedCode, expectedMessage) in [
      (
        #"{"type":"api_error","message":"Unsupported parameter: stream_options"}"#,
        "api_error",
        "Unsupported parameter: stream_options",
      ),
      (
        #"{"error":{"type":"api_error","code":"unsupported_parameter","message":"Unsupported parameter: reasoning"}}"#,
        "unsupported_parameter",
        "Unsupported parameter: reasoning",
      ),
    ] {
      let apiErrorTransport = StubHTTPTransport([
        .json(statusCode: 200, body: body),
        .json(statusCode: 200, body: okJSON),
      ])
      let apiErrorModel = try RemoteEndpoint.openAI(
        baseURL: baseURL, authentication: .apiKey("sk-test"), transport: apiErrorTransport,
      ).chatModel(
        id: "gpt-5.2",
        configure: { $0.execution.retryPolicy = .init(maxRetries: 2) },
      )
      do {
        try await LanguageModelSession(model: apiErrorModel).respond(to: "Hello")
        Issue.record("Expected RemoteModelError.providerError without retry for HTTP 200 \(expectedCode)")
      } catch let error as RemoteModelError {
        if case .providerError(let code, let message) = error {
          #expect(code == expectedCode)
          #expect(error.providerCode == expectedCode)
          #expect(error.statusCode == nil)
          #expect(!error.isRetryable)
          #expect(error.description == "Provider error")
          #expect(message == expectedMessage)
        } else {
          Issue.record("Expected providerError, got \(error)")
        }
      }
      #expect(apiErrorTransport.recordedRequests.count == 1)
    }

    // 4. Retryable embedded error stops once maxRetries is exhausted (1 initial + 1 retry = 2 requests).
    let maxRetriesTransport = StubHTTPTransport([
      .json(statusCode: 200, body: overloadedJSON),
      .json(statusCode: 200, body: overloadedJSON),
      .json(statusCode: 200, body: okJSON),
    ])
    let maxRetriesModel = try RemoteEndpoint.openAI(
      baseURL: baseURL, authentication: .apiKey("sk-test"), transport: maxRetriesTransport,
    ).chatModel(
      id: "gpt-5.2",
      configure: { $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 1))) },
    )
    do {
      try await LanguageModelSession(model: maxRetriesModel).respond(to: "Hello")
      Issue.record("Expected RemoteModelError.serverError after exhausting maxRetries")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, _) = error {
        #expect(statusCode == nil)
        #expect(providerCode == "overloaded")
      } else {
        Issue.record("Expected serverError(nil), got \(error)")
      }
    }
    #expect(maxRetriesTransport.recordedRequests.count == 2)

    // 5. Payload-less flat `{"detail": ...}` HTTP 200 JSON envelope is not silently accepted as empty output.
    let flatDetailTransport = StubHTTPTransport([
      .json(
        statusCode: 200,
        headers: ["x-should-retry": "false"],
        body: #"{"code":"overloaded","detail":"Gateway overloaded"}"#,
      ),
      .json(statusCode: 200, body: okJSON),
    ])
    let flatDetailModel = try RemoteEndpoint.openAI(
      baseURL: baseURL, authentication: .apiKey("sk-test"), transport: flatDetailTransport,
    ).chatModel(
      id: "gpt-5.2",
      configure: { $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2))) },
    )
    do {
      try await LanguageModelSession(model: flatDetailModel).respond(to: "Hello")
      Issue.record("Expected RemoteModelError.serverError for flat detail HTTP 200 envelope")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, let msg) = error {
        #expect(statusCode == nil)
        #expect(providerCode == "overloaded")
        #expect(msg == "Gateway overloaded")
      } else {
        Issue.record("Expected serverError(nil), got \(error)")
      }
    }
    #expect(flatDetailTransport.recordedRequests.count == 1)

    // 6. Choice-level `choices[0].error` and message-less `{"type":"error","code":"overloaded"}` are rejected.
    let choiceErrorTransport = StubHTTPTransport([
      .json(
        statusCode: 200,
        headers: ["x-should-retry": "false"],
        body:
          #"{"choices":[{"index":0,"message":{"role":"assistant","content":""},"finish_reason":"error","error":{"code":502,"message":"Upstream failed"}}]}"#,
      ),
      .json(
        statusCode: 200,
        headers: ["x-should-retry": "false"],
        body: #"{"type":"error","code":"overloaded"}"#,
      ),
    ])
    let choiceErrorModel = try RemoteEndpoint.openAI(
      baseURL: baseURL, authentication: .apiKey("sk-test"), transport: choiceErrorTransport,
    ).chatModel(
      id: "gpt-5.2",
      configure: { $0.options = .init(execution: .init(retryPolicy: .init(maxRetries: 2))) },
    )
    do {
      try await LanguageModelSession(model: choiceErrorModel).respond(to: "Hello")
      Issue.record("Expected serverError(502) for choice-level error")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, _, _, let msg) = error {
        #expect(statusCode == 502)
        #expect(msg == "Upstream failed")
      } else {
        Issue.record("Expected serverError(502), got \(error)")
      }
    }
    do {
      try await LanguageModelSession(model: choiceErrorModel).respond(to: "Hello")
      Issue.record("Expected serverError(nil) for message-less type=error envelope")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, _) = error {
        #expect(statusCode == nil)
        #expect(providerCode == "overloaded")
      } else {
        Issue.record("Expected serverError(nil), got \(error)")
      }
    }
    #expect(choiceErrorTransport.recordedRequests.count == 2)
  }
}
