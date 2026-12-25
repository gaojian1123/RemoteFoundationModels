import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

@Generable
private struct DiagnosticScore {
  var score: Int
}

@Suite("Endpoint authentication and execution policies")
struct AuthenticationTests {
  @Test("Protocol keys, custom headers and unauthenticated access use the endpoint's credentials")
  func resolvesAuthentication() async throws {
    let cases: [(RemoteAuthentication, [String: String])] = [
      (.apiKey("openai"), ["Authorization": "Bearer openai"]),
      (.headers(["api-key": "azure"]), ["api-key": "azure"]),
      (.headers { ["X-Tenant": "acme", "X-Token": "proxy"] }, ["X-Tenant": "acme", "X-Token": "proxy"]),
      (.none, [:]),
    ]
    for (authentication, credentials) in cases {
      let transport = StubHTTPTransport([.json(body: #"{"data":[{"id":"example"}]}"#)])
      let endpoint = RemoteEndpoint.openAI(
        authentication: authentication,
        extraHeaders: ["X-Trace": "sample"], transport: transport,
      )
      _ = try await endpoint.listModels()
      let request = try #require(transport.recordedRequests.first)
      var expected = credentials
      expected["X-Trace"] = "sample"
      expected["Accept"] = "application/json"
      #expect(request.headers == expected)
      #expect(request.sensitiveHeaderNames == Set(credentials.keys.map { $0.lowercased() }))
    }
  }

  @Test("Blank and conflicting credentials fail before dispatch for static and lazy inputs")
  func rejectsInvalidCredentials() async throws {
    let transport = StubHTTPTransport()
    let invalid: [RemoteAuthentication] = [
      .apiKey(" \n\t "), .apiKey { "   " },
      .headers(["api-key": " "]), .headers { [" ": "key"] }, .headers { ["api-key": "\n "] },
      .headers(["X-Token": "a", "x-token": "b"]), .headers { ["X-Token": "a", "x-token": "b"] },
    ]
    for authentication in invalid {
      let endpoint = RemoteEndpoint.openAI(authentication: authentication, transport: transport)
      do {
        _ = try await endpoint.listModels()
        Issue.record("Expected missing credentials")
      } catch let error as RemoteModelError {
        guard case .missingCredentials = error else { throw error }
        #expect(!error.isRetryable)
      }
    }
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("Only discovery exposes credential provider errors; inference preserves cancellation")
  func credentialProviderFailures() async throws {
    struct LookupError: LocalizedError, Equatable {
      let errorDescription: String?
    }
    let failure = LookupError(errorDescription: "Failed to load private-account")
    let transport = StubHTTPTransport()
    let openAI = RemoteEndpoint.openAI(authentication: .apiKey { throw failure }, transport: transport)
    let gemini = RemoteEndpoint.gemini(authentication: .headers { throw failure }, transport: transport)
    await #expect(throws: failure) { try await openAI.listModels() }
    await #expect(throws: failure) { try await gemini.listModels() }

    let sessions = [
      LanguageModelSession(model: OpenAIChatCompletionsModel(id: "test", endpoint: openAI)),
      LanguageModelSession(model: OpenAIResponsesModel(id: "test", endpoint: openAI)),
      LanguageModelSession(model: GeminiInteractionsModel(id: "test", endpoint: gemini)),
    ]
    for session in sessions {
      do {
        try await session.respond(to: "Hi")
        Issue.record("Expected missing credentials")
      } catch let error as RemoteModelError {
        guard case .missingCredentials(let message) = error else { throw error }
        #expect(!message.contains("private-account"))
        #expect(!error.localizedDescription.contains("private-account"))
      }
    }
    let cancelled = RemoteEndpoint.openAI(authentication: .apiKey { throw CancellationError() }, transport: transport)
    let model = OpenAIResponsesModel(id: "test", endpoint: cancelled)
    await #expect(throws: CancellationError.self) { try await LanguageModelSession(model: model).respond(to: "Hi") }
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("Credential provider or task cancellation stops inference before dispatch", arguments: [true, false])
  func credentialProviderCancellation(cancelTask: Bool) async throws {
    struct LookupFailure: Error {}
    let transport = StubHTTPTransport()
    let lookups = Mutex(0)
    let auth = RemoteAuthentication.apiKey {
      lookups.withLock { $0 += 1 }
      if cancelTask {
        withUnsafeCurrentTask { $0?.cancel() }
        throw LookupFailure()
      }
      throw URLError(.cancelled)
    }
    let model = OpenAIResponsesModel(id: "test", endpoint: .openAI(authentication: auth, transport: transport))
    let executor = try OpenAIResponsesModel.Executor(configuration: model.executorConfiguration)
    let request = LanguageModelExecutorGenerationRequest(
      id: UUID(), transcript: Transcript(entries: [.prompt(.init(segments: [.text(.init(content: "Hi"))]))]),
      enabledTools: [], schema: nil, generationOptions: .init(), contextOptions: .init(), metadata: [:],
    )
    // Cancel only the inference task, after it has entered the credential provider.
    let inference = Task {
      try await executor.respond(to: request, model: model, streamingInto: .init())
    }
    await #expect(throws: CancellationError.self) { try await inference.value }
    #expect(inference.isCancelled == cancelTask)
    #expect(lookups.withLock { $0 } == 1)
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("Discovery and inference share authentication, nonsecret headers, and transport but not timeouts")
  func sharedEndpoint() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"selected"}]}"#),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
    ])
    let endpoint = RemoteEndpoint.openAI(
      authentication: .headers { ["X-Token": "current"] },
      extraHeaders: ["X-Tenant": "tenant", "x-token": "stale"], transport: transport,
    )
    let models = try await endpoint.listModels(requestTimeout: .seconds(7))
    let model = OpenAIResponsesModel(
      id: try #require(models.first?.id), endpoint: endpoint,
      options: .init(execution: .init(requestTimeout: .seconds(90))),
    )
    try await LanguageModelSession(model: model).respond(to: "Hi")
    let requests = transport.recordedRequests
    #expect(requests.map(\.url.path) == ["/v1/models", "/v1/responses"])
    #expect(requests.map(\.timeout) == [.seconds(7), .seconds(90)])
    for request in requests {
      #expect(request.headers["X-Tenant"] == "tenant")
      #expect(request.headers["X-Token"] == "current")
      #expect(request.headers["x-token"] == nil)
      #expect(request.sensitiveHeaderNames == ["x-token"])
    }
  }

  @Test("Credentials refresh per lookup or turn, not per page, retry, or continuation hop")
  func credentialLifetime() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"models":[],"nextPageToken":"next"}"#),
      .json(body: #"{"models":[{"name":"models/selected"}]}"#),
      .json(statusCode: 503, headers: ["Retry-After": "0"], body: #"{"error":{"message":"Busy"}}"#),
      try .sseFixture(named: "gemini-continuation-hop1.sse"),
      try .sseFixture(named: "gemini-continuation-hop2.sse"),
      try .sseFixture(named: "gemini-text-streaming.sse"),
    ])
    let lookups = Mutex(0)
    let endpoint = RemoteEndpoint.gemini(
      authentication: .headers {
        lookups.withLock { count in
          count += 1
          return ["X-Token": "token-\(count)"]
        }
      },
      extraHeaders: ["x-token": "stale", "X-Tenant": "sample"], transport: transport,
    )
    let models = try await endpoint.listModels()
    let model = GeminiInteractionsModel(id: try #require(models.first?.id), endpoint: endpoint)
    let session = LanguageModelSession(model: model)
    try await session.respond(to: "Continue")
    try await session.respond(to: "Hello")

    let requests = transport.recordedRequests
    #expect(lookups.withLock { $0 } == 3)
    #expect(
      requests.map { $0.headers["X-Token"] } == ["token-1", "token-1", "token-2", "token-2", "token-2", "token-3"])
    #expect(requests.allSatisfy { $0.sensitiveHeaderNames == ["x-token"] })
  }

  @Test("Independent settings clamp invalid values on mutation and decoding")
  func policyValues() throws {
    var retry = RetryPolicy()
    retry.maxRetries = -5
    retry.longestServerWait = .milliseconds(-30)
    #expect(retry.maxRetries == 0)
    #expect(retry.longestServerWait == .zero)
    struct Budget: Encodable {
      let maxRetries = -3
      let longestServerWait = Duration.seconds(-1)
    }
    let decoded = try JSONDecoder().decode(RetryPolicy.self, from: JSONEncoder().encode(Budget()))
    #expect(decoded == retry)
    var request = HTTPRequest(url: RemoteEndpoint.openAIBaseURL, timeout: .seconds(-5))
    #expect(request.timeout == .zero)
    request.timeout = .milliseconds(-1)
    #expect(request.timeout == .zero)
    var usage = RemoteTokenUsage(inputTokens: -1, outputTokens: -2, cachedInputTokens: -3, reasoningTokens: -4)
    #expect(usage.isZero)
    usage.inputTokens = -10
    usage.outputTokens = -20
    usage.cachedInputTokens = -30
    usage.reasoningTokens = -40
    #expect(usage.isZero)
    let decodedUsage = try JSONDecoder().decode(
      RemoteTokenUsage.self,
      from: Data(#"{"inputTokens":-1,"outputTokens":-2,"cachedInputTokens":-3,"reasoningTokens":-4}"#.utf8),
    )
    #expect(decodedUsage == .zero)
    var execution = ExecutionPolicy(requestTimeout: .seconds(-2), sseIdleTimeout: .zero)
    #expect(execution.requestTimeout == .zero)
    #expect(execution.sseIdleTimeout == nil)
    execution.requestTimeout = .milliseconds(-5)
    execution.sseIdleTimeout = .seconds(-1)
    #expect(execution.requestTimeout == .zero)
    #expect(execution.sseIdleTimeout == nil)
  }

  @Test("Executors use their own address and model ID, but runtime headers come from the supplied model")
  func executorConfigurationAndAccess() async throws {
    let request = LanguageModelExecutorGenerationRequest(
      id: UUID(), transcript: Transcript(entries: [.prompt(.init(segments: [.text(.init(content: "Hi"))]))]),
      enabledTools: [], schema: nil, generationOptions: GenerationOptions(), contextOptions: ContextOptions(),
      metadata: [:],
    )
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-basic-stream.sse"),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
      try .sseFixture(named: "gemini-text-streaming.sse"),
    ])
    let access = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://example.com/model")), authentication: .none,
      extraHeaders: ["X-Source": "model"], transport: transport,
    )
    let config = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://example.com/executor")), authentication: .none,
      extraHeaders: ["X-Source": "executor"],
    )
    let chat = OpenAIChatCompletionsModel(id: "chat", endpoint: config)
    let responses = OpenAIResponsesModel(id: "responses", endpoint: config)
    let gemini = GeminiInteractionsModel(
      id: "gemini", endpoint: try .gemini(baseURL: config.baseURL, apiVersion: .v1, authentication: .none),
    )
    let geminiAccess = try RemoteEndpoint.gemini(
      baseURL: access.baseURL, authentication: .none, extraHeaders: ["X-Source": "model"], transport: transport,
    )
    let channel = LanguageModelExecutorGenerationChannel()
    let drain = Task { for try await _ in channel {} }
    defer { drain.cancel() }
    try await OpenAIChatCompletionsModel.Executor(configuration: chat.executorConfiguration)
      .respond(to: request, model: .init(id: "other", endpoint: access), streamingInto: channel)
    try await OpenAIResponsesModel.Executor(configuration: responses.executorConfiguration)
      .respond(to: request, model: .init(id: "other", endpoint: access), streamingInto: channel)
    try await GeminiInteractionsModel.Executor(configuration: gemini.executorConfiguration)
      .respond(to: request, model: .init(id: "other", endpoint: geminiAccess), streamingInto: channel)
    let requests = transport.recordedRequests
    #expect(
      requests.map(\.url.path) == [
        "/executor/chat/completions", "/executor/responses", "/executor/v1/interactions",
      ])
    for (request, id) in zip(requests, ["chat", "responses", "gemini"]) {
      #expect(request.headers["X-Source"] == "model")
      #expect(try TestJSON.parse(try #require(request.body))["model"] == .string(id))
    }
  }

  @Test("A mismatched executor origin is rejected before resolving credentials or sending a request")
  func rejectMismatchedOrigin() async throws {
    let request = LanguageModelExecutorGenerationRequest(
      id: UUID(), transcript: Transcript(entries: [.prompt(.init(segments: [.text(.init(content: "Hi"))]))]),
      enabledTools: [], schema: nil, generationOptions: GenerationOptions(), contextOptions: ContextOptions(),
      metadata: [:],
    )
    let transport = StubHTTPTransport(Array(repeating: .error(CancellationError()), count: 3))
    let lookups = Mutex(0)
    let auth = RemoteAuthentication.apiKey {
      lookups.withLock { $0 += 1 }
      return "test"
    }
    let endpoint = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://example.com/v1")),
      authentication: auth,
      extraHeaders: ["X-Tenant": "sample"],
      transport: transport,
    )
    let native = try RemoteEndpoint.gemini(
      baseURL: #require(URL(string: "https://example.com")), authentication: auth, transport: transport,
    )
    let otherHost = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://other.example/v1")), authentication: .none,
    )
    let otherPort = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://example.com:8443/v1")), authentication: .none,
    )
    let otherScheme = try RemoteEndpoint.gemini(
      baseURL: #require(URL(string: "http://example.com")), authentication: .none,
    )
    let chat = OpenAIChatCompletionsModel(id: "chat", endpoint: otherHost)
    let responses = OpenAIResponsesModel(id: "responses", endpoint: otherPort)
    let gemini = GeminiInteractionsModel(id: "gemini", endpoint: otherScheme)
    do {
      try await OpenAIChatCompletionsModel.Executor(configuration: chat.executorConfiguration)
        .respond(to: request, model: .init(id: chat.id, endpoint: endpoint), streamingInto: .init())
      Issue.record("Expected invalidConfiguration for mismatched Chat origin")
    } catch RemoteModelError.invalidConfiguration {
      // expected
    }
    do {
      try await OpenAIResponsesModel.Executor(configuration: responses.executorConfiguration)
        .respond(to: request, model: .init(id: responses.id, endpoint: endpoint), streamingInto: .init())
      Issue.record("Expected invalidConfiguration for mismatched Responses origin")
    } catch RemoteModelError.invalidConfiguration {
      // expected
    }
    do {
      try await GeminiInteractionsModel.Executor(configuration: gemini.executorConfiguration)
        .respond(to: request, model: .init(id: gemini.id, endpoint: native), streamingInto: .init())
      Issue.record("Expected invalidConfiguration for mismatched Gemini origin")
    } catch RemoteModelError.invalidConfiguration {
      // expected
    }
    #expect(lookups.withLock { $0 } == 0)
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("Executor identity omits URL credentials without dropping routing parameters from requests")
  func keylessURL() async throws {
    let address = try #require(URL(string: "https://example.com/openai?api-version=2025-04-01"))
    var parts = try #require(URLComponents(url: address, resolvingAgainstBaseURL: true))
    parts.user = "fixture"
    parts.password = UUID().uuidString
    let transport = StubHTTPTransport([try .sseFixture(named: "openai-responses-basic-stream.sse")])
    let withUserInfo = try RemoteEndpoint.openAI(
      baseURL: #require(parts.url), authentication: .none, transport: transport,
    )
    let clean = try RemoteEndpoint.openAI(
      baseURL: #require(URL(string: "https://example.com/openai")), authentication: .none,
    )
    let responses = OpenAIResponsesModel(id: "test", endpoint: withUserInfo)
    #expect(responses.executorConfiguration == OpenAIResponsesModel(id: "test", endpoint: clean).executorConfiguration)
    #expect(
      OpenAIChatCompletionsModel(id: "test", endpoint: withUserInfo).executorConfiguration
        == OpenAIChatCompletionsModel(id: "test", endpoint: clean).executorConfiguration)
    let native = try RemoteEndpoint.gemini(baseURL: withUserInfo.baseURL, authentication: .none)
    let nativeClean = try RemoteEndpoint.gemini(baseURL: clean.baseURL, authentication: .none)
    #expect(
      GeminiInteractionsModel(id: "test", endpoint: native).executorConfiguration
        == GeminiInteractionsModel(id: "test", endpoint: nativeClean).executorConfiguration)
    try await LanguageModelSession(model: responses).respond(to: "Hi")
    let sent = try #require(transport.recordedRequests.first)
    #expect(sent.url.query == "api-version=2025-04-01")
  }

  @Test(
    "The runtime routing query is used only for equivalent operation paths",
    arguments: ["openai", "openai/responses", "acme%2feast"],
  )
  func equivalentOriginRouting(_ path: String) async throws {
    let transport = StubHTTPTransport([try .sseFixture(named: "openai-responses-basic-stream.sse")])
    let configuredPath = path.hasPrefix("acme") ? "acme%2Feast" : "openai"
    let configured = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://example.com:443/\(configuredPath)/")), authentication: .none,
    )
    let access = try RemoteEndpoint.openAI(
      baseURL: try #require(URL(string: "https://example.com/\(path)?api-version=2025-04-01")),
      authentication: .none, transport: transport,
    )
    let executor = try OpenAIResponsesModel.Executor(
      configuration: OpenAIResponsesModel(id: "model", endpoint: configured).executorConfiguration
    )
    let request = LanguageModelExecutorGenerationRequest(
      id: UUID(), transcript: Transcript(entries: [.prompt(.init(segments: [.text(.init(content: "Hello"))]))]),
      enabledTools: [], schema: nil, generationOptions: GenerationOptions(), contextOptions: ContextOptions(),
      metadata: [:],
    )
    let channel = LanguageModelExecutorGenerationChannel()
    let drain = Task { for try await _ in channel {} }
    defer { drain.cancel() }
    try await executor.respond(to: request, model: .init(id: "model", endpoint: access), streamingInto: channel)
    let sent = try #require(transport.recordedRequests.first?.url)
    #expect(sent.query == (path == "openai/responses" ? nil : "api-version=2025-04-01"))
    let sentPrefix = path.hasPrefix("acme") ? path : "openai"
    #expect(sent.path(percentEncoded: true) == "/\(sentPrefix)/responses")
  }

  @Test("Canonical origins omit only the scheme's default port")
  func defaultPortOrigin() async throws {
    for (address, expected) in [
      ("https://example.com:443", "https://example.com"),
      ("http://example.com:80", "http://example.com"),
      ("https://example.com:8443", "https://example.com:8443"),
    ] {
      let transport = StubHTTPTransport([try .sseFixture(named: "openai-responses-basic-stream.sse")])
      let endpoint = try RemoteEndpoint.openAI(
        baseURL: try #require(URL(string: address)), authentication: .none, transport: transport,
      )
      let session = LanguageModelSession(model: OpenAIResponsesModel(id: "sample", endpoint: endpoint))
      try await session.respond(to: "Hello")
      let origins = try session.transcript.compactMap { entry -> String? in
        guard case .response(let response) = entry else { return nil }
        return try response.metadata["rfm.origin"]?.value(String.self)
      }
      #expect(origins == ["\(expected)/responses|responses|sample"])
    }
  }

  @Test(
    "Inference preserves escaped prefixes and only normalizes escapes for origin comparison",
    arguments: ["v1", "%76%31", "v1/%72esponses"],
  )
  func escapedEndpointPath(_ route: String) async throws {
    let baseURL = try #require(URL(string: "https://example.test/acme%2Feast/\(route)"))
    let transport = StubHTTPTransport([try .sseFixture(named: "openai-responses-basic-stream.sse")])
    let model = OpenAIResponsesModel(
      id: "test", endpoint: try .openAI(baseURL: baseURL, authentication: .none, transport: transport),
    )
    let session = LanguageModelSession(model: model)
    try await session.respond(to: "Hello")
    let expected = "https://example.test/acme%2Feast/\(route)/responses"
    #expect(model.endpointURL.absoluteString == expected)
    #expect(transport.recordedRequests.first?.url.absoluteString == expected)
    let origins = try session.transcript.compactMap { entry -> String? in
      guard case .response(let response) = entry else { return nil }
      return try response.metadata["rfm.origin"]?.value(String.self)
    }
    let canonical = route == "v1/%72esponses" ? "v1/responses" : "v1"
    #expect(origins == ["https://example.test/acme%2Feast/\(canonical)/responses|responses|test"])
  }

  @Test("An exhausted stub only prints the safe parts of a URL")
  func stubDiagnostics() async throws {
    var address = try #require(URLComponents(string: "https://example.test/path?private-query#private-fragment"))
    address.user = "private-user"
    address.password = "private-" + UUID().uuidString
    let request = HTTPRequest(url: try #require(address.url))
    do {
      _ = try await StubHTTPTransport().send(request)
      Issue.record("Expected an exhausted stub")
    } catch let error as StubHTTPTransportError {
      for text in [error.localizedDescription, String(describing: error), String(reflecting: error)] {
        #expect(!text.contains("private-"))
      }
    }
  }

  @Test("Discovery and inference separate filtered error details from default diagnostics", arguments: [true, false])
  func protectedDiagnostics(discovery: Bool) async throws {
    let marker = UUID().uuidString
    let address = "https://example.test/path?private=\(marker)"
    let body =
      #"{"error":{"status_code":401,"code":"order_471_\#(marker)","message":"Incorrect API key provided: \#(marker)"}}"#
    let network = RemoteModelError.networkUnavailable(message: "Could not reach \(address)")
    let server = RemoteModelError.serverError(
      statusCode: 503, providerCode: address, retryAfter: .seconds(3), message: "Busy",
    )
    let embedded: StubHTTPResponse =
      discovery ? .json(body: body) : .stream(chunks: [Data("event: error\ndata: \(body)\n\n".utf8)])
    let cases: [(StubHTTPResponse, Int?, String)] = [
      (.error(network), nil, "Could not reach https://example.test/path"),
      (.error(server), 503, "Busy"),
      (.json(statusCode: 401, body: body), 401, "Incorrect API key provided"),
      (embedded, 401, "Incorrect API key provided"),
    ]
    for (reply, status, detail) in cases {
      let endpoint = RemoteEndpoint.openAI(
        authentication: discovery ? .headers { ["X-Token": marker] } : .apiKey { marker },
        transport: StubHTTPTransport([reply]),
      )
      do {
        if discovery {
          _ = try await endpoint.listModels(retryPolicy: .disabled)
        } else {
          let model = OpenAIResponsesModel(
            id: "test", endpoint: endpoint, options: .init(execution: .init(retryPolicy: .disabled)),
          )
          try await LanguageModelSession(model: model).respond(to: "Hi")
        }
        Issue.record("Expected an error")
      } catch let error as RemoteModelError {
        #expect(error.statusCode == status)
        let message: String
        switch error {
        case .networkUnavailable(let text), .serverError(_, _, _, let text), .unauthorized(_, _, let text):
          message = text
        default:
          throw error
        }
        #expect(message.contains(detail))
        #expect(!message.contains("private="))
        #expect(!message.contains(marker))
        #expect(error.providerCode?.contains(marker) != true)
        for summary in [error.localizedDescription, String(describing: error), String(reflecting: error)] {
          #expect(!summary.contains(detail))
          #expect(!summary.contains("order_471"))
          #expect(!summary.contains("example.test"))
          #expect(!summary.contains(marker))
          if let status { #expect(summary.contains("HTTP \(status)")) }
        }
        if status == 503 { #expect(error.retryAfter == .seconds(3)) }
      }
    }
  }

  @Test("Validation diagnostics omit private URLs without changing the raw generated content")
  func validationDiagnostics() async throws {
    let marker = UUID().uuidString
    let address = "https://example.test/path?key=\(marker)"
    let invalidResult = #"{"score":"\#(address)"}"#
    let encoded = String(decoding: try JSONEncoder().encode(invalidResult), as: UTF8.self)
    let transport = StubHTTPTransport([
      .json(body: #"{"choices":[{"message":{"content":\#(encoded)},"finish_reason":"stop"}]}"#),
      .json(
        body: #"{"status":"requires_action","steps":[{"type":"function_call","name":"\#(address)","arguments":[]}]}"#),
    ])
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let chat = LanguageModelSession(model: OpenAIChatCompletionsModel(id: "test", endpoint: endpoint))
    let native = RemoteEndpoint.gemini(authentication: .none, transport: transport)
    let gemini = LanguageModelSession(model: GeminiInteractionsModel(id: "test", endpoint: native))
    do {
      try await chat.respond(to: "Score", generating: DiagnosticScore.self)
      Issue.record("Expected invalid score")
    } catch let error as GeneratedContent.ParsingError {
      #expect(error.rawContent.contains(marker))
      #expect(error.debugDescription.contains("$.score"))
      #expect(!error.debugDescription.contains(marker))
    }
    do {
      try await gemini.respond(to: "Call")
      Issue.record("Expected malformed tool arguments")
    } catch let error as GeneratedContent.ParsingError {
      #expect(!error.debugDescription.contains(marker))
    }
  }

  @Test("Provider SSE errors do not publish private URL components or truncated JSON input", arguments: [true, false])
  func providerURLDiagnostics(malformed: Bool) async throws {
    let marker = UUID().uuidString
    let message =
      malformed
      ? #"{"detail":[{"input":"\#(marker)","msg":"partial"#
      : "Gateway error: https://\(marker)@api.example.test/path?key=\(marker)#\(marker)"
    let payload = Data("event: error\ndata: \(message)\n\n".utf8)
    let transport = StubHTTPTransport(Array(repeating: .stream(chunks: [payload]), count: 3))
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let native = RemoteEndpoint.gemini(authentication: .none, transport: transport)
    let sessions = [
      LanguageModelSession(model: OpenAIChatCompletionsModel(id: "test", endpoint: endpoint)),
      LanguageModelSession(model: OpenAIResponsesModel(id: "test", endpoint: endpoint)),
      LanguageModelSession(model: GeminiInteractionsModel(id: "test", endpoint: native)),
    ]
    for session in sessions {
      do {
        try await session.respond(to: "Hi")
        Issue.record("Expected provider failure")
      } catch let error as RemoteModelError {
        guard case .streamInterrupted(let detail) = error else { throw error }
        #expect(!detail.contains(marker))
        if !malformed { #expect(detail.contains("Gateway error")) }
        #expect(!error.localizedDescription.contains(marker))
        #expect(!error.localizedDescription.contains("Gateway error"))
      }
    }
  }

  @Test(
    "Null payload fields do not hide flat errors in either delivery mode", arguments: [true, false],
    ["null", #""UNAVAILABLE""#],
  )
  func nullPayloadErrors(streaming: Bool, status: String) async throws {
    let message =
      #"{"code":503,"message":"Busy","status":\#(status),"usage":null,"choices":null,"output":null,"output_text":null,"steps":null,"interaction":null}"#
    let reply: StubHTTPResponse =
      streaming ? .stream(chunks: [Data("data: \(message)\n\n".utf8)]) : .json(body: message)
    let transport = StubHTTPTransport(Array(repeating: reply, count: 3))
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    let native = RemoteEndpoint.gemini(authentication: .none, transport: transport)
    let execution = ExecutionPolicy(retryPolicy: .disabled)
    let sessions = [
      LanguageModelSession(
        model: OpenAIChatCompletionsModel(id: "test", endpoint: endpoint, options: .init(execution: execution))),
      LanguageModelSession(
        model: OpenAIResponsesModel(id: "test", endpoint: endpoint, options: .init(execution: execution))),
      LanguageModelSession(
        model: GeminiInteractionsModel(id: "test", endpoint: native, options: .init(execution: execution))),
    ]
    for session in sessions {
      do {
        try await session.respond(to: "Hi")
        Issue.record("Expected the provider's HTTP 503 error")
      } catch let error as RemoteModelError {
        #expect(error.statusCode == 503)
      }
    }
  }

  @Test("Authentication and required content type override differently cased endpoint headers on all adapters")
  func inferenceHeaders() async throws {
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-basic-stream.sse"),
      try .sseFixture(named: "openai-responses-basic-stream.sse"),
      try .sseFixture(named: "gemini-text-streaming.sse"),
    ])
    func headers(stale: String) -> [String: String] {
      [stale: "old", "content-type": "text/plain", "accept": "application/json", "X-Trace": "sample"]
    }
    let openAI = RemoteEndpoint.openAI(
      authentication: .apiKey("current"), extraHeaders: headers(stale: "authorization"), transport: transport,
    )
    let gemini = RemoteEndpoint.gemini(
      authentication: .apiKey("current"), extraHeaders: headers(stale: "X-Goog-Api-Key"), transport: transport,
    )
    try await LanguageModelSession(model: OpenAIChatCompletionsModel(id: "chat", endpoint: openAI)).respond(
      to: "Hi")
    try await LanguageModelSession(model: OpenAIResponsesModel(id: "responses", endpoint: openAI)).respond(to: "Hi")
    try await LanguageModelSession(model: GeminiInteractionsModel(id: "gemini", endpoint: gemini)).respond(to: "Hi")
    let requests = transport.recordedRequests
    try #require(requests.count == 3)
    for request in requests {
      let isGemini = request.url.host == gemini.baseURL.host
      let auth = isGemini ? "x-goog-api-key" : "Authorization"
      #expect(request.headers[auth] == (isGemini ? "current" : "Bearer current"))
      #expect(request.headers["Content-Type"] == "application/json")
      #expect(request.headers["accept"] == "application/json")
      #expect(request.headers["X-Trace"] == "sample")
      for name in [auth, "content-type", "accept"] {
        #expect(request.headers.keys.filter { $0.lowercased() == name.lowercased() }.count == 1)
      }
    }
  }
}
