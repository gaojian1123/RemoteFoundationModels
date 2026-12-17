import Foundation
import FoundationModels
import Synchronization
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

@Suite("OpenAIChatCompletionsModel Core")
struct OpenAIChatCompletionsTests {
  @Test(
    "Executor.Configuration is an opaque keyless Hashable & Sendable value with Codable options and model accessors")
  func configurationIsKeylessPureValue() throws {
    let baseURL = OpenAIChatCompletionsModel.defaultBaseURL
    #expect(baseURL.absoluteString == "https://api.openai.com/v1")
    #expect(OpenAIChatCompletionsModel.defaultCapabilities.contains(.vision))
    #expect(OpenAIChatCompletionsModel.defaultCapabilities.contains(.guidedGeneration))
    #expect(OpenAIChatCompletionsModel.defaultCapabilities.contains(.reasoning))
    #expect(OpenAIChatCompletionsModel.defaultCapabilities.contains(.toolCalling))

    let defaultOptions = OpenAIChatCompletionsOptions.default
    #expect(defaultOptions.schemaEncoding == .strict)
    #expect(defaultOptions.usesStrictToolSchemas == true)
    #expect(defaultOptions.usesLegacyMaxTokens == false)
    #expect(defaultOptions.includesStreamUsage == true)
    #expect(defaultOptions.replaysPriorTurnReasoning == false)
    #expect(defaultOptions.extractsTaggedReasoning == true)
    #expect(defaultOptions.reasoningDialect == .auto)

    let modelA = OpenAIChatCompletionsModel(
      baseURL: baseURL,
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-secret-A"),
    )
    let modelB = OpenAIChatCompletionsModel(
      baseURL: baseURL,
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-secret-B"),
      options: OpenAIChatCompletionsOptions(),
    )
    let differentModel = OpenAIChatCompletionsModel(
      baseURL: baseURL,
      modelID: "gpt-4.1",
      authentication: .apiKey("sk-secret-A"),
    )
    #expect(modelA.baseURL == baseURL)
    #expect(modelA.modelID == "gpt-5.2")
    #expect(modelA.options == .default)
    #expect(modelA.capabilities.contains(.vision))
    #expect(modelA.capabilities.contains(.guidedGeneration))
    #expect(modelA.capabilities.contains(.reasoning))
    #expect(modelA.capabilities.contains(.toolCalling))
    #expect(modelA.executorConfiguration == modelB.executorConfiguration)
    #expect(modelA.executorConfiguration.hashValue == modelB.executorConfiguration.hashValue)
    #expect(modelA.executorConfiguration != differentModel.executorConfiguration)

    let encodedOptions = try JSONEncoder().encode(modelA.options)
    let decodedDefault = try JSONDecoder().decode(OpenAIChatCompletionsOptions.self, from: encodedOptions)
    #expect(decodedDefault == modelA.options)

    var clamped = OpenAIChatCompletionsOptions(requestTimeout: .seconds(-2), sseIdleTimeout: .zero)
    #expect(clamped.requestTimeout == .zero)
    #expect(clamped.sseIdleTimeout == nil)
    clamped.requestTimeout = .milliseconds(-5)
    clamped.sseIdleTimeout = .seconds(-1)
    #expect(clamped.requestTimeout == .zero)
    #expect(clamped.sseIdleTimeout == nil)

    var optionsJSON = try JSONObject.parse(try JSONEncoder().encode(OpenAIChatCompletionsOptions.default))
    optionsJSON["requestTimeout"] = try JSONValue.parse(try JSONEncoder().encode(Duration.seconds(-3)))
    optionsJSON["sseIdleTimeout"] = try JSONValue.parse(try JSONEncoder().encode(Duration.zero))
    let decodedOptions = try JSONDecoder().decode(OpenAIChatCompletionsOptions.self, from: optionsJSON.encodedData())
    #expect(decodedOptions.requestTimeout == .zero)
    #expect(decodedOptions.sseIdleTimeout == nil)

    // Round-trip nil sseIdleTimeout (omitted key) and explicit JSON null.
    let nilIdleEncoded = try JSONEncoder().encode(OpenAIChatCompletionsOptions(sseIdleTimeout: nil))
    #expect(try JSONDecoder().decode(OpenAIChatCompletionsOptions.self, from: nilIdleEncoded).sseIdleTimeout == nil)
    optionsJSON["sseIdleTimeout"] = .null
    #expect(
      try JSONDecoder().decode(OpenAIChatCompletionsOptions.self, from: optionsJSON.encodedData()).sseIdleTimeout == nil
    )
  }

  @Test("Streams Chat Completions response via LanguageModelSession with sanitized outbound observation and usage")
  func streamsBasicResponseAndSanitizesObserver() async throws {
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-basic-stream.sse", chunking: .splitUTF8AndCRLF)
    ])
    let observed = Mutex<[OutboundRequestSnapshot]>([])

    let model = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-secret-key-123"),
      transport: transport,
      outboundRequestObserver: { snapshot in
        observed.withLock { $0.append(snapshot) }
      },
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

    let snapshots = observed.withLock { $0 }
    #expect(snapshots.count == 1)
    #expect(snapshots[0].headers["Authorization"] == nil)
    #expect(snapshots[0].hasImageAttachments == false)
    let body = try JSONObject.parse(try #require(snapshots[0].bodyData))
    #expect(body["model"] == .string("gpt-5.2"))
    #expect(body["stream"] == .bool(true))
    #expect(body["stream_options"]?["include_usage"] == .bool(true))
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
    let model = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.example.com/v1")),
      modelID: "gemini-compat-model",
      authentication: .none,
      transport: transport,
    )
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(to: "Answer")
    #expect(response.content == "42")
    #expect(response.usage.input.totalTokenCount == 10)
    #expect(response.usage.output.reasoningTokenCount == 10)
    #expect(response.usage.output.totalTokenCount == 15)
  }

  @Test("Throws RemoteModelError.streamInterrupted on premature EOF without [DONE] or finish_reason")
  func prematureEOFThrowsStreamInterrupted() async throws {
    let truncated = """
      data: {"choices":[{"index":0,"delta":{"content":"Partial"},"finish_reason":null}]}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(truncated.utf8)])
    ])
    let model = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      options: .init(retryPolicy: .disabled),
      transport: transport,
    )
    let session = LanguageModelSession(model: model)
    do {
      _ = try await session.respond(to: "Hello")
      Issue.record("Expected RemoteModelError.streamInterrupted")
    } catch let error as RemoteModelError {
      if case .streamInterrupted = error {
        // expected
      } else {
        Issue.record("Expected streamInterrupted, got \(error)")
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
    let model = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      options: .init(retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: .zero, maxDelay: .zero, jitterFactor: 0)),
      transport: transport,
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
    let postModel = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      options: .init(retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: .zero, maxDelay: .zero, jitterFactor: 0)),
      transport: postOutputTransport,
    )
    let postSession = LanguageModelSession(model: postModel)
    do {
      _ = try await postSession.respond(to: "Hi again")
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
    let model = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://proxy.example.com/compatible-mode")),
      modelID: "qwen-test",
      authentication: .apiKey("sk-test"),
      transport: transport,
    )
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(to: "Ping")
    #expect(response.content == "Unary reply")
    #expect(
      transport.recordedRequests[0].url.absoluteString == "https://proxy.example.com/compatible-mode/chat/completions")
  }

  @Test("Exposes resolved public endpointURL (including v1.0 and classic Azure with query) and validates Executor init")
  func exposesPublicEndpointURLAndValidatesConfiguration() throws {
    let bare = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com")),
      modelID: "gpt-5.2",
      authentication: .none,
    )
    #expect(bare.endpointURL.absoluteString == "https://api.openai.com/v1/chat/completions")

    let v10 = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.example.com/v1.0")),
      modelID: "gpt-5.2",
      authentication: .none,
    )
    #expect(v10.endpointURL.absoluteString == "https://api.example.com/v1.0/chat/completions")

    let azureClassic = OpenAIChatCompletionsModel(
      baseURL: try #require(
        URL(
          string:
            "https://my-resource.openai.azure.com/openai/deployments/gpt-4o/chat/completions?api-version=2024-10-21#section"
        )
      ),
      modelID: "gpt-4o",
      authentication: .none,
    )
    #expect(
      azureClassic.endpointURL.absoluteString
        == "https://my-resource.openai.azure.com/openai/deployments/gpt-4o/chat/completions?api-version=2024-10-21")

    // Invalid URL scheme rejected
    do {
      let invalidModel = OpenAIChatCompletionsModel(
        baseURL: try #require(URL(string: "file:///tmp/openai")),
        modelID: "gpt-5.2",
        authentication: .none,
      )
      _ = try OpenAIChatCompletionsModel.Executor(configuration: invalidModel.executorConfiguration)
      Issue.record("Expected incompatibleEndpoint for non-http(s) scheme")
    } catch let error as RemoteModelError {
      if case .incompatibleEndpoint = error {
        // expected
      } else {
        Issue.record("Expected incompatibleEndpoint, got \(error)")
      }
    }

    // Blank modelID rejected
    do {
      let blankModel = OpenAIChatCompletionsModel(
        baseURL: OpenAIChatCompletionsModel.defaultBaseURL,
        modelID: "  ",
        authentication: .none,
      )
      _ = try OpenAIChatCompletionsModel.Executor(configuration: blankModel.executorConfiguration)
      Issue.record("Expected incompatibleEndpoint for blank modelID")
    } catch let error as RemoteModelError {
      if case .incompatibleEndpoint = error {
        // expected
      } else {
        Issue.record("Expected incompatibleEndpoint, got \(error)")
      }
    }
  }

  @Test("Trims whitespace-only custom reasoningLevel and omits reasoning_effort from request body")
  func trimsCustomReasoningLevelWhitespace() async throws {
    let okSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"OK"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(okSSE.utf8)]),
      .stream(chunks: [Data(okSSE.utf8)]),
    ])
    let model = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      transport: transport,
    )
    let session = LanguageModelSession(model: model)
    _ = try await session.respond(to: "Blank effort", contextOptions: ContextOptions(reasoningLevel: .custom("  ")))
    _ = try await session.respond(
      to: "Trimmed effort",
      contextOptions: ContextOptions(reasoningLevel: .custom("  high  ")),
    )

    let req1 = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    let req2 = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
    #expect(req1["reasoning_effort"] == nil)
    #expect(req2["reasoning_effort"] == .string("high"))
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
    let model = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      transport: transport,
    )
    let session = LanguageModelSession(model: model)
    let streamed = try await session.respond(to: "First")
    #expect(streamed.content == "Stream OK")
    let unary = try await session.respond(to: "Second")
    #expect(unary.content == "Unary OK")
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
    let stalledModel = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      options: .init(
        sseIdleTimeout: .milliseconds(50),
        retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: .zero, maxDelay: .zero, jitterFactor: 0),
      ),
      transport: stalledTransport,
    )
    do {
      _ = try await LanguageModelSession(model: stalledModel).respond(to: "Hello")
      Issue.record("Expected RemoteModelError.serverError without retry")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, _) = error {
        #expect(statusCode == 503)
        #expect(providerCode == "overloaded")
      } else {
        Issue.record("Expected serverError(503), got \(error)")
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
    let droppedModel = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      options: .init(
        retryPolicy: RetryPolicy(
          maxRetries: 2,
          initialDelay: .zero,
          maxDelay: .zero,
          longestServerWait: .seconds(5),
          jitterFactor: 0,
        )
      ),
      transport: droppedTransport,
    )
    do {
      _ = try await LanguageModelSession(model: droppedModel).respond(to: "Hello")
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
    let flatSSEModel = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      options: .init(
        sseIdleTimeout: .milliseconds(50),
        retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: .zero, maxDelay: .zero, jitterFactor: 0),
      ),
      transport: flatSSETransport,
    )
    do {
      _ = try await LanguageModelSession(model: flatSSEModel).respond(to: "Hello")
      Issue.record("Expected RemoteModelError.serverError(503) for flat untagged SSE error")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, _) = error {
        #expect(statusCode == 503)
        #expect(providerCode == "overloaded")
      } else {
        Issue.record("Expected serverError(503), got \(error)")
      }
    }
    #expect(flatSSEController.isCancelled == true)
    #expect(flatSSETransport.recordedRequests.count == 1)
  }

  @Test("Unary HTTP 200 JSON embedded errors honor retry limits and suppression in Chat Completions")
  func unaryJSONEmbeddedErrorsHonorRetryLimitsAndSuppression() async throws {
    let baseURL = try #require(URL(string: "https://api.openai.com/v1"))
    let okJSON = #"{"choices":[{"index":0,"message":{"role":"assistant","content":"OK"},"finish_reason":"stop"}]}"#
    let overloadedJSON = #"{"error":{"code":"overloaded","message":"Backend busy"}}"#
    let rateLimitedJSON = #"{"error":{"code":"rate_limit_exceeded","message":"Slow down"}}"#
    let invalidRequestJSON = #"{"error":{"code":"invalid_request","message":"Bad input"}}"#

    // 1. x-should-retry: false suppresses retries on a retryable embedded error.
    let noRetryTransport = StubHTTPTransport([
      .json(statusCode: 200, headers: ["x-should-retry": "false"], body: overloadedJSON),
      .json(statusCode: 200, body: okJSON),
    ])
    let noRetryModel = OpenAIChatCompletionsModel(
      baseURL: baseURL,
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      options: .init(retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: .zero, maxDelay: .zero, jitterFactor: 0)),
      transport: noRetryTransport,
    )
    do {
      _ = try await LanguageModelSession(model: noRetryModel).respond(to: "Hello")
      Issue.record("Expected RemoteModelError.serverError without retry")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, _) = error {
        #expect(statusCode == 503)
        #expect(providerCode == "overloaded")
      } else {
        Issue.record("Expected serverError(503), got \(error)")
      }
    }
    #expect(noRetryTransport.recordedRequests.count == 1)

    // 2. Retry-After exceeding longestServerWait fails fast with zero retries.
    let retryAfterTransport = StubHTTPTransport([
      .json(statusCode: 200, headers: ["Retry-After": "120"], body: rateLimitedJSON),
      .json(statusCode: 200, body: okJSON),
    ])
    let retryAfterModel = OpenAIChatCompletionsModel(
      baseURL: baseURL,
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      options: .init(
        retryPolicy: RetryPolicy(
          maxRetries: 2,
          initialDelay: .zero,
          maxDelay: .zero,
          longestServerWait: .seconds(5),
          jitterFactor: 0,
        )
      ),
      transport: retryAfterTransport,
    )
    do {
      _ = try await LanguageModelSession(model: retryAfterModel).respond(to: "Hello")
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
    let guardModel = OpenAIChatCompletionsModel(
      baseURL: baseURL,
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      options: .init(retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: .zero, maxDelay: .zero, jitterFactor: 0)),
      transport: guardTransport,
    )
    do {
      _ = try await LanguageModelSession(model: guardModel).respond(to: "Hello")
      Issue.record("Expected RemoteModelError.streamInterrupted without retry")
    } catch let error as RemoteModelError {
      if case .streamInterrupted(let message) = error {
        #expect(message.contains("[invalid_request]"))
      } else {
        Issue.record("Expected streamInterrupted, got \(error)")
      }
    }
    #expect(guardTransport.recordedRequests.count == 1)

    // 4. Retryable embedded error stops once maxRetries is exhausted (1 initial + 1 retry = 2 requests).
    let maxRetriesTransport = StubHTTPTransport([
      .json(statusCode: 200, body: overloadedJSON),
      .json(statusCode: 200, body: overloadedJSON),
      .json(statusCode: 200, body: okJSON),
    ])
    let maxRetriesModel = OpenAIChatCompletionsModel(
      baseURL: baseURL,
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      options: .init(retryPolicy: RetryPolicy(maxRetries: 1, initialDelay: .zero, maxDelay: .zero, jitterFactor: 0)),
      transport: maxRetriesTransport,
    )
    do {
      _ = try await LanguageModelSession(model: maxRetriesModel).respond(to: "Hello")
      Issue.record("Expected RemoteModelError.serverError after exhausting maxRetries")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, _) = error {
        #expect(statusCode == 503)
        #expect(providerCode == "overloaded")
      } else {
        Issue.record("Expected serverError(503), got \(error)")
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
    let flatDetailModel = OpenAIChatCompletionsModel(
      baseURL: baseURL,
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      options: .init(retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: .zero, maxDelay: .zero, jitterFactor: 0)),
      transport: flatDetailTransport,
    )
    do {
      _ = try await LanguageModelSession(model: flatDetailModel).respond(to: "Hello")
      Issue.record("Expected RemoteModelError.serverError for flat detail HTTP 200 envelope")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, let msg) = error {
        #expect(statusCode == 503)
        #expect(providerCode == "overloaded")
        #expect(msg == "Gateway overloaded")
      } else {
        Issue.record("Expected serverError(503), got \(error)")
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
    let choiceErrorModel = OpenAIChatCompletionsModel(
      baseURL: baseURL,
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-test"),
      options: .init(retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: .zero, maxDelay: .zero, jitterFactor: 0)),
      transport: choiceErrorTransport,
    )
    do {
      _ = try await LanguageModelSession(model: choiceErrorModel).respond(to: "Hello")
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
      _ = try await LanguageModelSession(model: choiceErrorModel).respond(to: "Hello")
      Issue.record("Expected serverError(503) for message-less type=error envelope")
    } catch let error as RemoteModelError {
      if case .serverError(let statusCode, let providerCode, _, _) = error {
        #expect(statusCode == 503)
        #expect(providerCode == "overloaded")
      } else {
        Issue.record("Expected serverError(503), got \(error)")
      }
    }
    #expect(choiceErrorTransport.recordedRequests.count == 2)
  }
}
