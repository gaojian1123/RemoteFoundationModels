import Foundation
import FoundationModels
import Synchronization
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

@Suite("RemoteAuthentication, Policies, and OutboundRequestObserver")
struct AuthenticationAndObserverTests {
  @Test("Resolves all RemoteAuthentication strategies across OpenAI-compatible and Gemini native discovery")
  func resolvesAllAuthModes() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"gpt-5"}]}"#),
      .json(body: #"{"models":[{"name":"models/gemini-3-pro"}]}"#),
      .json(body: #"{"data":[{"id":"azure-gpt"}]}"#),
      .json(body: #"{"data":[{"id":"proxy-model"}]}"#),
      .json(body: #"{"data":[{"id":"local-llama"}]}"#),
    ])
    let client = ModelDiscoveryClient(transport: transport, retryPolicy: .disabled)
    let openAIBaseURL = try #require(URL(string: "https://api.example.com/v1"))
    let geminiBaseURL = try #require(URL(string: "https://generativelanguage.googleapis.com"))

    let openAIModels = try await client.listModels(
      baseURL: openAIBaseURL,
      protocol: .openAICompatible,
      authentication: .apiKey("sk-test-123"),
    )
    #expect(openAIModels.map(\.id) == ["gpt-5"])

    let geminiModels = try await client.listModels(
      baseURL: geminiBaseURL,
      protocol: .geminiNative(),
      authentication: .apiKey { "AIza-secret" },
    )
    #expect(geminiModels.map(\.id) == ["gemini-3-pro"])

    let customHeaderModels = try await client.listModels(
      baseURL: openAIBaseURL,
      protocol: .openAICompatible,
      authentication: .header(name: "api-key") { "azure-key" },
    )
    #expect(customHeaderModels.map(\.id) == ["azure-gpt"])

    let multiHeaderModels = try await client.listModels(
      baseURL: openAIBaseURL,
      protocol: .openAICompatible,
      authentication: .headers {
        ["X-Tenant": "acme", "X-Proxy-Token": "tok-99"]
      },
    )
    #expect(multiHeaderModels.map(\.id) == ["proxy-model"])

    let noAuthModels = try await client.listModels(
      baseURL: openAIBaseURL,
      protocol: .openAICompatible,
      authentication: .none,
    )
    #expect(noAuthModels.map(\.id) == ["local-llama"])

    let requests = transport.recordedRequests
    #expect(requests.count == 5)

    // 1. .apiKey(_:) with .openAICompatible -> Authorization: Bearer
    #expect(requests[0].headers["Authorization"] == "Bearer sk-test-123")
    #expect(requests[0].headers["x-goog-api-key"] == nil)
    #expect(requests[0].sensitiveHeaderNames.contains("authorization"))

    // 2. .apiKey(provider:) with .geminiNative -> x-goog-api-key
    #expect(requests[1].headers["x-goog-api-key"] == "AIza-secret")
    #expect(requests[1].headers["Authorization"] == nil)
    #expect(requests[1].sensitiveHeaderNames.contains("x-goog-api-key"))

    // 3. .header(name:valueProvider:) -> custom single auth header
    #expect(requests[2].headers["api-key"] == "azure-key")
    #expect(requests[2].headers["Authorization"] == nil)
    #expect(requests[2].sensitiveHeaderNames.contains("api-key"))

    // 4. .headers(provider:) -> custom multi-header auth
    #expect(requests[3].headers["X-Tenant"] == "acme")
    #expect(requests[3].headers["X-Proxy-Token"] == "tok-99")
    #expect(requests[3].headers["Authorization"] == nil)
    #expect(requests[3].sensitiveHeaderNames.contains("x-tenant"))
    #expect(requests[3].sensitiveHeaderNames.contains("x-proxy-token"))

    // 5. .none -> no auth headers
    #expect(requests[4].headers["Authorization"] == nil)
    #expect(requests[4].headers["x-goog-api-key"] == nil)
    #expect(requests[4].sensitiveHeaderNames.isEmpty)
  }

  @Test("Rejects empty or whitespace-only credentials with RemoteModelError.missingCredentials")
  func rejectsEmptyCredentials() async throws {
    let observed = Mutex<[OutboundRequestSnapshot]>([])
    let transport = StubHTTPTransport()
    let client = ModelDiscoveryClient(
      transport: transport,
      retryPolicy: .disabled,
      outboundRequestObserver: { snapshot in
        observed.withLock { $0.append(snapshot) }
      },
    )
    let baseURL = try #require(URL(string: "https://api.example.com/v1"))

    let invalidCases: [(ModelDiscoveryProtocol, RemoteAuthentication)] = [
      (.openAICompatible, .apiKey("   \n\t ")),
      (.geminiNative(), .apiKey { "   " }),
      (.openAICompatible, .header(name: "  ") { "azure-key" }),
      (.openAICompatible, .header(name: "api-key") { "\t\n " }),
    ]

    for (discoveryProtocol, authentication) in invalidCases {
      do {
        _ = try await client.listModels(
          baseURL: baseURL,
          protocol: discoveryProtocol,
          authentication: authentication,
        )
        Issue.record("Expected missingCredentials error")
      } catch let error as RemoteModelError {
        if case .missingCredentials = error {
          #expect(error.isRetryable == false)
        } else {
          Issue.record("Expected missingCredentials, got \(error)")
        }
      } catch {
        Issue.record("Unexpected error: \(error)")
      }
    }

    #expect(transport.recordedRequests.isEmpty)
    #expect(observed.withLock { $0.isEmpty })
  }

  @Test(
    "OutboundRequestObserver strips standard and custom authentication headers while preserving non-sensitive metadata")
  func outboundObserverStripsAuthHeaders() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[]}"#),
      .json(body: #"{"models":[]}"#),
      .json(body: #"{"data":[]}"#),
      .json(body: #"{"data":[]}"#),
    ])
    let observed = Mutex<[OutboundRequestSnapshot]>([])
    let client = ModelDiscoveryClient(
      transport: transport,
      retryPolicy: .disabled,
      outboundRequestObserver: { snapshot in
        observed.withLock { $0.append(snapshot) }
      },
    )
    let openAIBaseURL = try #require(URL(string: "https://api.example.com/v1"))
    let geminiBaseURL = try #require(URL(string: "https://generativelanguage.googleapis.com"))

    _ = try await client.listModels(
      baseURL: openAIBaseURL,
      protocol: .openAICompatible,
      authentication: .apiKey("sk-secret"),
      extraHeaders: ["X-Trace-ID": "trace-openai", "Cookie": "session=secret"],
    )
    _ = try await client.listModels(
      baseURL: geminiBaseURL,
      protocol: .geminiNative(),
      authentication: .apiKey { "AIza-secret" },
      extraHeaders: ["X-Trace-ID": "trace-gemini"],
    )
    _ = try await client.listModels(
      baseURL: openAIBaseURL,
      protocol: .openAICompatible,
      authentication: .header(name: "X-Custom-Auth") { "custom-secret" },
      extraHeaders: ["X-Trace-ID": "trace-custom"],
    )
    _ = try await client.listModels(
      baseURL: openAIBaseURL,
      protocol: .openAICompatible,
      authentication: .headers {
        ["X-Tenant": "acme", "X-Proxy-Token": "tok-99"]
      },
      extraHeaders: ["X-Trace-ID": "trace-multi"],
    )

    let requests = transport.recordedRequests
    let snapshots = observed.withLock { $0 }
    #expect(requests.count == 4)
    #expect(snapshots.count == 4)

    // Wire requests still carry actual credentials while observed snapshots strip all auth headers.
    #expect(requests[0].headers["Authorization"] == "Bearer sk-secret")
    #expect(requests[0].headers["Cookie"] == "session=secret")
    #expect(snapshots[0].url == ModelDiscoveryClient.resolveOpenAIModelsURL(from: openAIBaseURL))
    #expect(snapshots[0].method == "GET")
    #expect(snapshots[0].hasImageAttachments == false)
    #expect(snapshots[0].hasPDFAttachments == false)
    #expect(snapshots[0].bodyData == nil)
    #expect(snapshots[0].headers["Accept"] == "application/json")
    #expect(snapshots[0].headers["X-Trace-ID"] == "trace-openai")
    #expect(snapshots[0].headers["Authorization"] == nil)
    #expect(snapshots[0].headers["Cookie"] == nil)

    #expect(requests[1].headers["x-goog-api-key"] == "AIza-secret")
    #expect(snapshots[1].url == ModelDiscoveryClient.resolveGeminiModelsURL(from: geminiBaseURL))
    #expect(snapshots[1].headers["Accept"] == "application/json")
    #expect(snapshots[1].headers["X-Trace-ID"] == "trace-gemini")
    #expect(snapshots[1].headers["x-goog-api-key"] == nil)

    #expect(requests[2].headers["X-Custom-Auth"] == "custom-secret")
    #expect(snapshots[2].headers["Accept"] == "application/json")
    #expect(snapshots[2].headers["X-Trace-ID"] == "trace-custom")
    #expect(snapshots[2].headers["X-Custom-Auth"] == nil)

    #expect(requests[3].headers["X-Tenant"] == "acme")
    #expect(requests[3].headers["X-Proxy-Token"] == "tok-99")
    #expect(snapshots[3].headers["Accept"] == "application/json")
    #expect(snapshots[3].headers["X-Trace-ID"] == "trace-multi")
    #expect(snapshots[3].headers["X-Tenant"] == nil)
    #expect(snapshots[3].headers["X-Proxy-Token"] == nil)
  }

  @Test("Policy defaults, value clamping across mutation/Codable, and static header factory")
  func policyDefaults() throws {
    #expect(ServerStoragePolicy.default == .notStored)
    #expect(ImplicitCacheControl.default == .providerDefault)
    #expect(GeminiAPIVersion.default == .v1beta)
    #expect(ImageEncoding.MetadataPolicy.default == .stripAll)
    #expect(ModelDiscoveryAuthStyle.default == .bearer)
    #expect(PDFAttachmentOptions.default.maxTotalBytes == 10 * 1024 * 1024)

    // RetryPolicy clamps negative counts/durations and out-of-range/non-finite jitter across init, didSet, and Codable.
    var retry = RetryPolicy(
      maxRetries: -2,
      initialDelay: .seconds(-1),
      maxDelay: .seconds(-2),
      longestServerWait: .seconds(-3),
      jitterFactor: .nan,
    )
    #expect(retry.maxRetries == 0)
    #expect(retry.initialDelay == .zero)
    #expect(retry.maxDelay == .zero)
    #expect(retry.longestServerWait == .zero)
    #expect(retry.jitterFactor == 0.25)

    retry.maxRetries = -5
    retry.initialDelay = .milliseconds(-10)
    retry.maxDelay = .milliseconds(-20)
    retry.longestServerWait = .milliseconds(-30)
    retry.jitterFactor = 2.5
    #expect(retry.maxRetries == 0)
    #expect(retry.initialDelay == .zero)
    #expect(retry.maxDelay == .zero)
    #expect(retry.longestServerWait == .zero)
    #expect(retry.jitterFactor == 1.0)
    retry.jitterFactor = -.infinity
    #expect(retry.jitterFactor == 0.25)

    var retryJSON = try JSONObject.parse(try JSONEncoder().encode(RetryPolicy.default))
    retryJSON["maxRetries"] = .integer(-3)
    retryJSON["initialDelay"] = try JSONValue.parse(try JSONEncoder().encode(Duration.seconds(-1)))
    retryJSON["maxDelay"] = try JSONValue.parse(try JSONEncoder().encode(Duration.seconds(-2)))
    retryJSON["longestServerWait"] = try JSONValue.parse(try JSONEncoder().encode(Duration.seconds(-3)))
    retryJSON["jitterFactor"] = .double(1.8)
    let decodedRetry = try JSONDecoder().decode(RetryPolicy.self, from: retryJSON.encodedData())
    #expect(decodedRetry.maxRetries == 0)
    #expect(decodedRetry.initialDelay == .zero)
    #expect(decodedRetry.maxDelay == .zero)
    #expect(decodedRetry.longestServerWait == .zero)
    #expect(decodedRetry.jitterFactor == 1.0)

    // HTTPRequest clamps negative timeout across init and didSet.
    var httpReq = HTTPRequest(url: try #require(URL(string: "https://api.example.com")), timeout: .seconds(-5))
    #expect(httpReq.timeout == .zero)
    httpReq.timeout = .milliseconds(-1)
    #expect(httpReq.timeout == .zero)

    // PDFAttachmentOptions clamps maxTotalBytes >= 1 across init, didSet, and Codable.
    var pdf = PDFAttachmentOptions(maxTotalBytes: 0)
    #expect(pdf.maxTotalBytes == 1)
    pdf.maxTotalBytes = -42
    #expect(pdf.maxTotalBytes == 1)
    let decodedPDF = try JSONDecoder().decode(PDFAttachmentOptions.self, from: Data(#"{"maxTotalBytes":-9}"#.utf8))
    #expect(decodedPDF.maxTotalBytes == 1)

    // RemoteTokenUsage clamps negative counts >= 0 across init, didSet, and Codable.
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

    // ModelDiscoveryClient clamps negative requestTimeout and non-positive maxPages.
    let discoveryClient = ModelDiscoveryClient(requestTimeout: .seconds(-5), maxPages: 0)
    #expect(discoveryClient.requestTimeout == .zero)
    #expect(discoveryClient.maxPages == 1)

    // ModelDiscoveryProtocol, ModelDiscoveryAuthStyle, and ModelDiscoveryPage round-trip through Codable and Hashable.
    let proto: ModelDiscoveryProtocol = .geminiNative(apiVersion: .custom("v2beta"))
    let encodedProto = try JSONEncoder().encode(proto)
    let roundTrippedProto = try JSONDecoder().decode(ModelDiscoveryProtocol.self, from: encodedProto)
    #expect(roundTrippedProto == proto)
    for style in [ModelDiscoveryAuthStyle.bearer, .googleAPIKey] {
      let encodedStyle = try JSONEncoder().encode(style)
      let decodedStyle = try JSONDecoder().decode(ModelDiscoveryAuthStyle.self, from: encodedStyle)
      #expect(decodedStyle == style)
    }
    let page = ModelDiscoveryPage(models: [DiscoveredModel(id: "m1")], nextPageToken: "tok")
    let encodedPage = try JSONEncoder().encode(page)
    let roundTrippedPage = try JSONDecoder().decode(ModelDiscoveryPage.self, from: encodedPage)
    #expect(Set([page, roundTrippedPage]).count == 1)
  }

  @Test("All three Executors honor their own configuration over model.executorConfiguration during direct respond")
  func executorsUseOwnConfigurationOverModelConfiguration() async throws {
    let request = LanguageModelExecutorGenerationRequest(
      id: UUID(),
      transcript: Transcript(entries: [.prompt(.init(segments: [.text(.init(content: "Hi"))]))]),
      enabledTools: [],
      schema: nil,
      generationOptions: GenerationOptions(),
      contextOptions: ContextOptions(),
      metadata: [:],
    )
    let modelURL = try #require(URL(string: "https://model-host.example.com/v1"))
    let executorURL = try #require(URL(string: "https://executor-host.example.com/v1"))

    // 1. OpenAIChatCompletionsModel.Executor
    let chatTransport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-basic-stream.sse", chunking: .whole)
    ])
    let chatModel = OpenAIChatCompletionsModel(
      baseURL: modelURL,
      modelID: "model-chat",
      authentication: .apiKey("sk-chat"),
      options: .init(extraHeaders: ["X-Source": "model"]),
      transport: chatTransport,
    )
    let chatConfigSource = OpenAIChatCompletionsModel(
      baseURL: executorURL,
      modelID: "executor-chat",
      authentication: .none,
      options: .init(extraHeaders: ["X-Source": "executor"]),
    )
    let chatExecutor = try OpenAIChatCompletionsModel.Executor(
      configuration: chatConfigSource.executorConfiguration
    )
    let chatChannel = LanguageModelExecutorGenerationChannel()
    let chatDrain = Task { for try await _ in chatChannel {} }
    defer { chatDrain.cancel() }
    try await chatExecutor.respond(to: request, model: chatModel, streamingInto: chatChannel)
    chatDrain.cancel()

    let chatReq = try #require(chatTransport.recordedRequests.first)
    #expect(chatReq.url.absoluteString == "https://executor-host.example.com/v1/chat/completions")
    #expect(chatReq.headers["X-Source"] == "executor")
    #expect(try JSONObject.parse(try #require(chatReq.body))["model"] == .string("executor-chat"))

    // 2. OpenAIResponsesModel.Executor
    let respTransport = StubHTTPTransport([
      try .sseFixture(named: "openai-responses-basic-stream.sse", chunking: .whole)
    ])
    let respModel = OpenAIResponsesModel(
      baseURL: modelURL,
      modelID: "model-resp",
      authentication: .apiKey("sk-resp"),
      options: .init(extraHeaders: ["X-Source": "model"]),
      transport: respTransport,
    )
    let respConfigSource = OpenAIResponsesModel(
      baseURL: executorURL,
      modelID: "executor-resp",
      authentication: .none,
      options: .init(extraHeaders: ["X-Source": "executor"]),
    )
    let respExecutor = try OpenAIResponsesModel.Executor(
      configuration: respConfigSource.executorConfiguration
    )
    let respChannel = LanguageModelExecutorGenerationChannel()
    let respDrain = Task { for try await _ in respChannel {} }
    defer { respDrain.cancel() }
    try await respExecutor.respond(to: request, model: respModel, streamingInto: respChannel)
    respDrain.cancel()

    let respReq = try #require(respTransport.recordedRequests.first)
    #expect(respReq.url.absoluteString == "https://executor-host.example.com/v1/responses")
    #expect(respReq.headers["X-Source"] == "executor")
    #expect(try JSONObject.parse(try #require(respReq.body))["model"] == .string("executor-resp"))

    // 3. GeminiInteractionsModel.Executor
    let geminiModelURL = try #require(URL(string: "https://model-gemini.example.com"))
    let geminiExecutorURL = try #require(URL(string: "https://executor-gemini.example.com"))
    let geminiTransport = StubHTTPTransport([
      try .sseFixture(named: "gemini-text-streaming.sse", chunking: .whole)
    ])
    let geminiModel = GeminiInteractionsModel(
      baseURL: geminiModelURL,
      modelID: "model-gemini",
      authentication: .apiKey("AIza-test"),
      options: .init(apiVersion: .v1alpha, extraHeaders: ["X-Source": "model"]),
      transport: geminiTransport,
    )
    let geminiConfigSource = GeminiInteractionsModel(
      baseURL: geminiExecutorURL,
      modelID: "executor-gemini",
      authentication: .none,
      options: .init(apiVersion: .v1, extraHeaders: ["X-Source": "executor"]),
    )
    let geminiExecutor = try GeminiInteractionsModel.Executor(
      configuration: geminiConfigSource.executorConfiguration
    )
    let geminiChannel = LanguageModelExecutorGenerationChannel()
    let geminiDrain = Task { for try await _ in geminiChannel {} }
    defer { geminiDrain.cancel() }
    try await geminiExecutor.respond(to: request, model: geminiModel, streamingInto: geminiChannel)
    geminiDrain.cancel()

    let geminiReq = try #require(geminiTransport.recordedRequests.first)
    #expect(geminiReq.url.absoluteString == "https://executor-gemini.example.com/v1/interactions")
    #expect(geminiReq.headers["X-Source"] == "executor")
    #expect(try JSONObject.parse(try #require(geminiReq.body))["model"] == .string("executor-gemini"))
  }

  @Test("Static RemoteAuthentication.header(name:value:) resolves sensitive header and rejects blank inputs")
  func staticHeaderConvenienceFactory() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"azure-static"}]}"#)
    ])
    let client = ModelDiscoveryClient(transport: transport, retryPolicy: .disabled)
    let baseURL = try #require(URL(string: "https://api.example.com/v1"))

    let models = try await client.listModels(
      baseURL: baseURL,
      protocol: .openAICompatible,
      authentication: .header(name: "api-key", value: "azure-static-secret"),
    )
    #expect(models.map(\.id) == ["azure-static"])
    let req = try #require(transport.recordedRequests.first)
    #expect(req.headers["api-key"] == "azure-static-secret")
    #expect(req.sensitiveHeaderNames.contains("api-key"))

    do {
      _ = try await client.listModels(
        baseURL: baseURL,
        protocol: .openAICompatible,
        authentication: .header(name: "api-key", value: "   "),
      )
      Issue.record("Expected missingCredentials for blank static header value")
    } catch let error as RemoteModelError {
      if case .missingCredentials = error {
        // expected
      } else {
        Issue.record("Expected missingCredentials, got \(error)")
      }
    }
  }

  @Test("Static RemoteAuthentication.headers(_:) resolves sensitive headers, strips in observer, and rejects conflicts")
  func staticHeadersFactory() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"proxy-static"}]}"#)
    ])
    let observed = Mutex<[OutboundRequestSnapshot]>([])
    let client = ModelDiscoveryClient(
      transport: transport,
      retryPolicy: .disabled,
      outboundRequestObserver: { snapshot in
        observed.withLock { $0.append(snapshot) }
      },
    )
    let baseURL = try #require(URL(string: "https://api.example.com/v1"))

    let models = try await client.listModels(
      baseURL: baseURL,
      protocol: .openAICompatible,
      authentication: .headers(["X-Tenant": "acme", "X-Gateway-Token": "static-tok"]),
      extraHeaders: ["X-Trace-ID": "trace-static"],
    )
    #expect(models.map(\.id) == ["proxy-static"])

    let req = try #require(transport.recordedRequests.first)
    #expect(req.headers["X-Tenant"] == "acme")
    #expect(req.headers["X-Gateway-Token"] == "static-tok")
    #expect(req.sensitiveHeaderNames.contains("x-tenant"))
    #expect(req.sensitiveHeaderNames.contains("x-gateway-token"))

    let snapshot = try #require(observed.withLock { $0.first })
    #expect(snapshot.headers["X-Tenant"] == nil)
    #expect(snapshot.headers["X-Gateway-Token"] == nil)
    #expect(snapshot.headers["X-Trace-ID"] == "trace-static")

    do {
      _ = try await client.listModels(
        baseURL: baseURL,
        protocol: .openAICompatible,
        authentication: .headers(["X-Gateway-Token": "tok-a", "x-gateway-token": "tok-b"]),
      )
      Issue.record("Expected RemoteModelError.missingCredentials for conflicting static auth headers")
    } catch let error as RemoteModelError {
      if case .missingCredentials = error {
        // expected
      } else {
        Issue.record("Expected missingCredentials, got \(error)")
      }
    }
    #expect(transport.recordedRequests.count == 1)
  }

  @Test("Rejects conflicting case-insensitive header values returned by headers(provider:)")
  func rejectsConflictingHeadersProviderEntries() async throws {
    let transport = StubHTTPTransport()
    let client = ModelDiscoveryClient(transport: transport, retryPolicy: .disabled)
    let baseURL = try #require(URL(string: "https://api.example.com/v1"))

    do {
      _ = try await client.listModels(
        baseURL: baseURL,
        protocol: .openAICompatible,
        authentication: .headers {
          ["X-Gateway-Token": "tok-a", "x-gateway-token": "tok-b"]
        },
      )
      Issue.record("Expected RemoteModelError.missingCredentials for conflicting auth headers")
    } catch let error as RemoteModelError {
      if case .missingCredentials = error {
        // expected
      } else {
        Issue.record("Expected missingCredentials, got \(error)")
      }
    }
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("Inference adapters merge extraHeaders and resolved authentication case-insensitively with unified precedence")
  func inferenceAdaptersMergeHeadersCaseInsensitively() async throws {
    let chatTransport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-basic-stream.sse", chunking: .whole)
    ])
    let chatModel = OpenAIChatCompletionsModel(
      baseURL: OpenAIChatCompletionsModel.defaultBaseURL,
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-chat-fresh"),
      options: .init(
        extraHeaders: [
          "authorization": "Bearer sk-stale",
          "content-type": "text/plain",
          "accept": "application/json",
          "X-Trace": "c1",
        ]
      ),
      transport: chatTransport,
    )
    _ = try await LanguageModelSession(model: chatModel).respond(to: "Hi")
    let chatReq = try #require(chatTransport.recordedRequests.first)
    #expect(chatReq.headers.filter { $0.key.lowercased() == "authorization" }.count == 1)
    #expect(chatReq.headers["Authorization"] == "Bearer sk-chat-fresh")
    #expect(chatReq.headers.filter { $0.key.lowercased() == "content-type" }.count == 1)
    #expect(chatReq.headers["Content-Type"] == "application/json")
    #expect(chatReq.headers.filter { $0.key.lowercased() == "accept" }.count == 1)
    #expect(chatReq.headers["accept"] == "application/json")
    #expect(chatReq.headers["X-Trace"] == "c1")

    let responsesTransport = StubHTTPTransport([
      try .sseFixture(named: "openai-responses-basic-stream.sse", chunking: .whole)
    ])
    let responsesModel = OpenAIResponsesModel(
      baseURL: OpenAIResponsesModel.defaultBaseURL,
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-resp-fresh"),
      options: .init(
        extraHeaders: [
          "AUTHORIZATION": "Bearer sk-stale",
          "content-type": "text/plain",
          "accept": "application/json",
          "X-Trace": "r1",
        ]
      ),
      transport: responsesTransport,
    )
    _ = try await LanguageModelSession(model: responsesModel).respond(to: "Hi")
    let respReq = try #require(responsesTransport.recordedRequests.first)
    #expect(respReq.headers.filter { $0.key.lowercased() == "authorization" }.count == 1)
    #expect(respReq.headers["Authorization"] == "Bearer sk-resp-fresh")
    #expect(respReq.headers.filter { $0.key.lowercased() == "content-type" }.count == 1)
    #expect(respReq.headers["Content-Type"] == "application/json")
    #expect(respReq.headers.filter { $0.key.lowercased() == "accept" }.count == 1)
    #expect(respReq.headers["accept"] == "application/json")
    #expect(respReq.headers["X-Trace"] == "r1")

    let geminiTransport = StubHTTPTransport([
      try .sseFixture(named: "gemini-text-streaming.sse", chunking: .whole)
    ])
    let geminiModel = GeminiInteractionsModel(
      baseURL: GeminiInteractionsModel.defaultBaseURL,
      modelID: "gemini-2.5-flash",
      authentication: .apiKey("AIza-fresh"),
      options: .init(
        extraHeaders: [
          "X-Goog-Api-Key": "AIza-stale",
          "content-type": "text/plain",
          "accept": "application/json",
          "X-Trace": "g1",
        ]
      ),
      transport: geminiTransport,
    )
    _ = try await LanguageModelSession(model: geminiModel).respond(to: "Hi")
    let geminiReq = try #require(geminiTransport.recordedRequests.first)
    #expect(geminiReq.headers.filter { $0.key.lowercased() == "x-goog-api-key" }.count == 1)
    #expect(geminiReq.headers["x-goog-api-key"] == "AIza-fresh")
    #expect(geminiReq.headers.filter { $0.key.lowercased() == "content-type" }.count == 1)
    #expect(geminiReq.headers["Content-Type"] == "application/json")
    #expect(geminiReq.headers.filter { $0.key.lowercased() == "accept" }.count == 1)
    #expect(geminiReq.headers["accept"] == "application/json")
    #expect(geminiReq.headers["X-Trace"] == "g1")
  }
}
