import Foundation
import FoundationModels
import Synchronization
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

@Suite("RemoteAuthentication, Policies, and OutboundRequestObserver")
struct AuthenticationAndObserverTests {
  @Test("Resolves all five RemoteAuthentication modes across OpenAI-compatible and Gemini native discovery")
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
      authentication: .apiKeyProvider { "AIza-secret" },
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
      authentication: .headersProvider {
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

    // 1. .apiKey with .openAICompatible -> Authorization: Bearer
    #expect(requests[0].headers["Authorization"] == "Bearer sk-test-123")
    #expect(requests[0].headers["x-goog-api-key"] == nil)
    #expect(requests[0].sensitiveHeaderNames.contains("authorization"))

    // 2. .apiKeyProvider with .geminiNative -> x-goog-api-key
    #expect(requests[1].headers["x-goog-api-key"] == "AIza-secret")
    #expect(requests[1].headers["Authorization"] == nil)
    #expect(requests[1].sensitiveHeaderNames.contains("x-goog-api-key"))

    // 3. .header -> custom single auth header
    #expect(requests[2].headers["api-key"] == "azure-key")
    #expect(requests[2].headers["Authorization"] == nil)
    #expect(requests[2].sensitiveHeaderNames.contains("api-key"))

    // 4. .headersProvider -> custom multi-header auth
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
      (.geminiNative(), .apiKeyProvider { "   " }),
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
      authentication: .apiKeyProvider { "AIza-secret" },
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
      authentication: .headersProvider {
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

  @Test("Policy defaults enforce privacy-first notStored and providerDefault cache control")
  func policyDefaults() {
    #expect(ServerStoragePolicy.default == .notStored)
    #expect(ImplicitCacheControl.default == .providerDefault)
    #expect(PDFAttachmentOptions.default.maxTotalBytes == 10 * 1024 * 1024)
  }

  @Test("Rejects conflicting case-insensitive header values returned by headersProvider")
  func rejectsConflictingHeadersProviderEntries() async throws {
    let transport = StubHTTPTransport()
    let client = ModelDiscoveryClient(transport: transport, retryPolicy: .disabled)
    let baseURL = try #require(URL(string: "https://api.example.com/v1"))

    do {
      _ = try await client.listModels(
        baseURL: baseURL,
        protocol: .openAICompatible,
        authentication: .headersProvider {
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

  @Test("Inference adapters merge extraHeaders and resolved authentication case-insensitively with auth precedence")
  func inferenceAdaptersMergeHeadersCaseInsensitively() async throws {
    let chatTransport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-basic-stream.sse", chunking: .whole)
    ])
    let chatModel = OpenAIChatCompletionsModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-chat-fresh"),
      options: .init(extraHeaders: ["authorization": "Bearer sk-stale", "X-Trace": "c1"]),
      transport: chatTransport,
    )
    _ = try await LanguageModelSession(model: chatModel).respond(to: "Hi")
    let chatReq = try #require(chatTransport.recordedRequests.first)
    #expect(chatReq.headers.filter { $0.key.lowercased() == "authorization" }.count == 1)
    #expect(chatReq.headers["Authorization"] == "Bearer sk-chat-fresh")
    #expect(chatReq.headers["X-Trace"] == "c1")

    let responsesTransport = StubHTTPTransport([
      try .sseFixture(named: "openai-responses-basic-stream.sse", chunking: .whole)
    ])
    let responsesModel = OpenAIResponsesModel(
      baseURL: try #require(URL(string: "https://api.openai.com/v1")),
      modelID: "gpt-5.2",
      authentication: .apiKey("sk-resp-fresh"),
      options: .init(extraHeaders: ["AUTHORIZATION": "Bearer sk-stale", "accept": "application/json"]),
      transport: responsesTransport,
    )
    _ = try await LanguageModelSession(model: responsesModel).respond(to: "Hi")
    let respReq = try #require(responsesTransport.recordedRequests.first)
    #expect(respReq.headers.filter { $0.key.lowercased() == "authorization" }.count == 1)
    #expect(respReq.headers["Authorization"] == "Bearer sk-resp-fresh")
    #expect(respReq.headers.filter { $0.key.lowercased() == "accept" }.count == 1)
    #expect(respReq.headers["accept"] == "application/json")

    let geminiTransport = StubHTTPTransport([
      try .sseFixture(named: "gemini-text-streaming.sse", chunking: .whole)
    ])
    let geminiModel = GeminiInteractionsModel(
      modelID: "gemini-2.5-flash",
      authentication: .apiKey("AIza-fresh"),
      transport: geminiTransport,
      extraHeaders: [
        "X-Goog-Api-Key": "AIza-stale",
        "content-type": "text/plain",
        "accept": "application/xml",
        "X-Trace": "g1",
      ],
    )
    _ = try await LanguageModelSession(model: geminiModel).respond(to: "Hi")
    let geminiReq = try #require(geminiTransport.recordedRequests.first)
    #expect(geminiReq.headers.filter { $0.key.lowercased() == "x-goog-api-key" }.count == 1)
    #expect(geminiReq.headers["x-goog-api-key"] == "AIza-fresh")
    #expect(geminiReq.headers.filter { $0.key.lowercased() == "content-type" }.count == 1)
    #expect(geminiReq.headers["Content-Type"] == "application/json")
    #expect(geminiReq.headers.filter { $0.key.lowercased() == "accept" }.count == 1)
    #expect(geminiReq.headers["Accept"] == "text/event-stream")
    #expect(geminiReq.headers["X-Trace"] == "g1")
  }
}
