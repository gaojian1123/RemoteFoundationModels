import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

private struct PresetPriceTool: Tool {
  let name = "lookup_price"
  let description = "Look up item price."

  @Generable
  struct Arguments {
    @Guide(description: "Item name")
    var item: String
  }

  func call(arguments: Arguments) async throws -> String {
    "{\"item\":\"\(arguments.item)\",\"price\":5}"
  }
}

@Suite("OpenAICompatible Azure OpenAI, DeepSeek, Ollama, and vLLM presets")
struct OpenAICompatiblePresetsTests {
  @Test("Azure OpenAI classic endpoint routes Chat deployment, Responses, and paginated Discovery with api-version")
  func azureClassicRoutingAndDiscovery() async throws {
    let chatSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Azure classic chat"},"finish_reason":"stop"}],"usage":{"prompt_tokens":8,"completion_tokens":3,"total_tokens":11}}

      data: [DONE]

      """
    let responsesSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_az","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"Azure classic responses"}]}],"usage":{"input_tokens":6,"output_tokens":3,"total_tokens":9}}}

      """
    let transport = StubHTTPTransport([
      .json(
        body: #"""
          {"object":"list","data":[{"id":"gpt-4o","object":"model","created_at":1700000000}],"links":{"next":"?page=2"}}
          """#),
      .json(body: #"{"object":"list","data":[{"id":"gpt-4o-mini","object":"model","created_at":1700000001}]}"#),
      .stream(chunks: [Data(chatSSE.utf8)]),
      .stream(chunks: [Data(responsesSSE.utf8)]),
    ])

    let baseURL = try #require(URL(string: "https://my-resource.openai.azure.com?tenant=A%2BB&api-version=stale#frag"))
    let endpoint = try RemoteEndpoint.azureOpenAI(
      baseURL: baseURL,
      deployment: "gpt-4o-prod",
      apiVersion: "2024-10-21",
      authentication: .apiKey("az-secret-key"),
      extraHeaders: ["API-KEY": "ignored-extra", "X-Client": "rfm-test"],
      transport: transport,
    )

    let discovered = try await endpoint.listModels(retryPolicy: .disabled)
    #expect(discovered.map(\.id) == ["gpt-4o", "gpt-4o-mini"])

    let chatModel = OpenAIChatCompletionsModel.azureOpenAI(deployment: "gpt-4o-prod", endpoint: endpoint)
    let chatReply = try await LanguageModelSession(model: chatModel).respond(to: "Hi")
    #expect(chatReply.content == "Azure classic chat")
    #expect(chatModel.compatibleOptions == .default)

    let responsesModel = OpenAIResponsesModel.azureOpenAI(deployment: "gpt-4o-prod", endpoint: endpoint)
    let responsesReply = try await LanguageModelSession(model: responsesModel).respond(to: "Hi")
    #expect(responsesReply.content == "Azure classic responses")
    #expect(responsesModel.compatibleOptions == .default)

    try #require(transport.recordedRequests.count == 4)

    // Discovery hits /openai/models (not /deployments/.../models) and preserves api-version + %2B across links.next.
    let discoveryPage1 = transport.recordedRequests[0]
    #expect(
      discoveryPage1.url.absoluteString
        == "https://my-resource.openai.azure.com/openai/models?tenant=A%2BB&api-version=2024-10-21")
    #expect(discoveryPage1.headers["api-key"] == "az-secret-key")
    #expect(discoveryPage1.headers["API-KEY"] == nil)
    #expect(discoveryPage1.headers["Authorization"] == nil)
    #expect(discoveryPage1.headers["X-Client"] == "rfm-test")
    #expect(discoveryPage1.sensitiveHeaderNames == ["api-key"])

    let discoveryPage2 = transport.recordedRequests[1]
    #expect(discoveryPage2.url.path == "/openai/models")
    #expect(
      discoveryPage2.url.query(percentEncoded: true) == "tenant=A%2BB&api-version=2024-10-21&page=2")

    // Chat Completions hits /openai/deployments/{deployment}/chat/completions?api-version=...
    let chatRequest = transport.recordedRequests[2]
    #expect(
      chatRequest.url.absoluteString
        == "https://my-resource.openai.azure.com/openai/deployments/gpt-4o-prod/chat/completions?tenant=A%2BB&api-version=2024-10-21"
    )
    #expect(chatRequest.headers["api-key"] == "az-secret-key")
    #expect(chatRequest.headers["Authorization"] == nil)
    #expect(chatRequest.sensitiveHeaderNames == ["api-key"])
    let chatBody = try TestJSON.parse(try #require(chatRequest.body))
    #expect(chatBody["model"] == .string("gpt-4o-prod"))

    // Classic Responses hits /openai/responses?api-version=... with deployment in JSON model.
    let responsesRequest = transport.recordedRequests[3]
    #expect(
      responsesRequest.url.absoluteString
        == "https://my-resource.openai.azure.com/openai/responses?tenant=A%2BB&api-version=2024-10-21")
    #expect(responsesRequest.headers["api-key"] == "az-secret-key")
    let responsesBody = try TestJSON.parse(try #require(responsesRequest.body))
    #expect(responsesBody["model"] == .string("gpt-4o-prod"))
  }

  @Test("Azure OpenAI v1 endpoint and Entra ID Bearer authentication override extra headers cleanly")
  func azureV1AndEntraIDAuthentication() async throws {
    let chatSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Entra chat"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let responsesSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_v1","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"Entra responses"}]}]}}

      """
    let transport = StubHTTPTransport([
      .json(body: #"{"object":"list","data":[{"id":"gpt-4o"}]}"#),
      .stream(chunks: [Data(chatSSE.utf8)]),
      .stream(chunks: [Data(responsesSSE.utf8)]),
    ])

    let entraAuth = RemoteAuthentication.headers { ["Authorization": "Bearer entra-token-123"] }
    let endpoint = try RemoteEndpoint.azureOpenAI(
      baseURL: try #require(URL(string: "https://my-foundry.services.ai.azure.com")),
      authentication: entraAuth,
      extraHeaders: ["authorization": "Bearer stale", "X-Trace": "entra-trace"],
      transport: transport,
    )

    let models = try await endpoint.listModels(retryPolicy: .disabled)
    #expect(models.map(\.id) == ["gpt-4o"])

    let chatModel = OpenAIChatCompletionsModel.azureOpenAI(deployment: "gpt-4o", endpoint: endpoint)
    let chatReply = try await LanguageModelSession(model: chatModel).respond(to: "Hello")
    #expect(chatReply.content == "Entra chat")

    let responsesModel = OpenAIResponsesModel.azureOpenAI(deployment: "o3-mini", endpoint: endpoint)
    let responsesReply = try await LanguageModelSession(model: responsesModel).respond(to: "Hello")
    #expect(responsesReply.content == "Entra responses")

    try #require(transport.recordedRequests.count == 3)
    #expect(
      transport.recordedRequests[0].url.absoluteString == "https://my-foundry.services.ai.azure.com/openai/v1/models")
    #expect(
      transport.recordedRequests[1].url.absoluteString
        == "https://my-foundry.services.ai.azure.com/openai/v1/chat/completions")
    #expect(
      transport.recordedRequests[2].url.absoluteString == "https://my-foundry.services.ai.azure.com/openai/v1/responses"
    )
    for request in transport.recordedRequests {
      #expect(request.headers["Authorization"] == "Bearer entra-token-123")
      #expect(request.headers["api-key"] == nil)
      #expect(request.headers["X-Trace"] == "entra-trace")
      #expect(request.sensitiveHeaderNames == ["authorization"])
    }

    // Explicit v1 apiVersion (such as "preview") attaches ?api-version=preview across all routes.
    let previewEndpoint = try RemoteEndpoint.azureOpenAI(
      baseURL: try #require(URL(string: "https://my-foundry.services.ai.azure.com")),
      apiVersion: "preview",
      authentication: .apiKey("v1-key"),
    )
    #expect(
      OpenAIChatCompletionsModel.azureOpenAI(deployment: "gpt-4o", endpoint: previewEndpoint).endpointURL.absoluteString
        == "https://my-foundry.services.ai.azure.com/openai/v1/chat/completions?api-version=preview")
    #expect(
      OpenAIResponsesModel.azureOpenAI(deployment: "gpt-4o", endpoint: previewEndpoint).endpointURL.absoluteString
        == "https://my-foundry.services.ai.azure.com/openai/v1/responses?api-version=preview")
  }

  @Test("Azure OpenAI one-shot model factories build classic deployment endpoints and apply overrides")
  func azureOneShotModelFactories() async throws {
    let chatSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"One-shot chat"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let responsesSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_os","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"One-shot responses"}]}]}}

      """
    let transport = StubHTTPTransport([
      .stream(chunks: [Data(chatSSE.utf8)]),
      .stream(chunks: [Data(responsesSSE.utf8)]),
    ])
    let resourceURL = try #require(URL(string: "https://corp-proxy.example.test/azure-root"))

    let chat = try OpenAIChatCompletionsModel.azureOpenAI(
      deployment: "my_deploy.v2",
      baseURL: resourceURL,
      apiVersion: "2024-10-21",
      authentication: .apiKey("one-shot-key"),
      transport: transport,
      compatible: .init(usesLegacyMaxTokens: true),
    )
    let chatReply = try await LanguageModelSession(model: chat).respond(
      to: "Ping",
      options: GenerationOptions(maximumResponseTokens: 64),
    )
    #expect(chatReply.content == "One-shot chat")

    let responses = try OpenAIResponsesModel.azureOpenAI(
      deployment: "my_deploy.v2",
      baseURL: resourceURL,
      apiVersion: "preview",
      authentication: .apiKey("one-shot-key"),
      transport: transport,
      compatible: .init(requestsEncryptedReasoning: true),
    )
    let responsesReply = try await LanguageModelSession(model: responses).respond(to: "Ping")
    #expect(responsesReply.content == "One-shot responses")

    let defaultV1Responses = try OpenAIResponsesModel.azureOpenAI(
      deployment: "my_deploy.v2",
      baseURL: resourceURL,
      authentication: .apiKey("one-shot-key"),
    )
    #expect(
      defaultV1Responses.endpointURL.absoluteString
        == "https://corp-proxy.example.test/azure-root/openai/v1/responses")

    try #require(transport.recordedRequests.count == 2)
    #expect(
      transport.recordedRequests[0].url.absoluteString
        == "https://corp-proxy.example.test/azure-root/openai/deployments/my_deploy.v2/chat/completions?api-version=2024-10-21"
    )
    let chatBody = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(chatBody["max_tokens"] == .integer(64))
    #expect(chatBody["max_completion_tokens"] == nil)

    #expect(
      transport.recordedRequests[1].url.absoluteString
        == "https://corp-proxy.example.test/azure-root/openai/v1/responses?api-version=preview")
    let responsesBody = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    #expect(responsesBody["include"] == .array([.string("reasoning.encrypted_content")]))
  }

  @Test("Azure OpenAI rejects invalid static URLs, deployments, and api-versions before auth or HTTP")
  func azureInvalidStaticConfigurationFailsFastBeforeAuth() async throws {
    let authCalls = Mutex<Int>(0)
    let transport = StubHTTPTransport([])
    let auth = RemoteAuthentication.apiKey {
      authCalls.withLock { $0 += 1 }
      return "should-not-run"
    }
    let validBase = try #require(URL(string: "https://my-resource.openai.azure.com"))

    for badURLString in ["ftp://my-resource.openai.azure.com", "https:///openai", "relative/azure"] {
      let badURL = try #require(URL(string: badURLString))
      do {
        _ = try RemoteEndpoint.azureOpenAI(
          baseURL: badURL, deployment: "gpt-4o", authentication: auth, transport: transport,
        )
        Issue.record("Expected invalidConfiguration for classic baseURL \(badURLString)")
      } catch RemoteModelError.invalidConfiguration {}

      do {
        _ = try RemoteEndpoint.azureOpenAI(baseURL: badURL, authentication: auth, transport: transport)
        Issue.record("Expected invalidConfiguration for v1 baseURL \(badURLString)")
      } catch RemoteModelError.invalidConfiguration {}
    }

    for badDeployment in [
      "", "   \n\t ", " gpt-4o", "gpt 4o", "a/b", "a\\b", "../models", ".", "..", "dep?x=1", "dep#f",
    ] {
      do {
        _ = try RemoteEndpoint.azureOpenAI(
          baseURL: validBase, deployment: badDeployment, authentication: auth, transport: transport,
        )
        Issue.record("Expected invalidConfiguration for deployment '\(badDeployment)'")
      } catch RemoteModelError.invalidConfiguration {}

      do {
        _ = try OpenAIChatCompletionsModel.azureOpenAI(
          deployment: badDeployment, baseURL: validBase, authentication: auth, transport: transport,
        )
        Issue.record("Expected invalidConfiguration for Chat one-shot deployment '\(badDeployment)'")
      } catch RemoteModelError.invalidConfiguration {}

      do {
        _ = try OpenAIResponsesModel.azureOpenAI(
          deployment: badDeployment, baseURL: validBase, authentication: auth, transport: transport,
        )
        Issue.record("Expected invalidConfiguration for Responses one-shot deployment '\(badDeployment)'")
      } catch RemoteModelError.invalidConfiguration {}
    }

    for badVersion in ["", "   \t ", " 2024-10-21", "2024 10 21", "2024-10-21&x=1", "2024-10-21?x=1", "v1#frag", "a/b"]
    {
      do {
        _ = try RemoteEndpoint.azureOpenAI(
          baseURL: validBase, deployment: "gpt-4o", apiVersion: badVersion, authentication: auth, transport: transport,
        )
        Issue.record("Expected invalidConfiguration for classic apiVersion '\(badVersion)'")
      } catch RemoteModelError.invalidConfiguration {}

      do {
        _ = try RemoteEndpoint.azureOpenAI(
          baseURL: validBase, apiVersion: badVersion, authentication: auth, transport: transport,
        )
        Issue.record("Expected invalidConfiguration for v1 apiVersion '\(badVersion)'")
      } catch RemoteModelError.invalidConfiguration {}
    }

    // Blank deployment on endpoint-taking factory also fails fast with invalidConfiguration before auth/HTTP.
    let v1Endpoint = try RemoteEndpoint.azureOpenAI(baseURL: validBase, authentication: auth, transport: transport)
    for model in [
      LanguageModelSession(model: OpenAIChatCompletionsModel.azureOpenAI(deployment: "   ", endpoint: v1Endpoint)),
      LanguageModelSession(model: OpenAIResponsesModel.azureOpenAI(deployment: "   ", endpoint: v1Endpoint)),
    ] {
      do {
        _ = try await model.respond(to: "Hi")
        Issue.record("Expected invalidConfiguration for blank deployment on endpoint-taking factory")
      } catch RemoteModelError.invalidConfiguration {}
    }

    #expect(authCalls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("Azure OpenAI enforces per-turn invalidRequest before auth, propagates HTTP 400, and keeps identity keyless")
  func azureErrorTaxonomyAndKeylessIdentity() async throws {
    let authCalls = Mutex<Int>(0)
    let noDispatchTransport = StubHTTPTransport([])
    let guardedAuth = RemoteAuthentication.apiKey {
      authCalls.withLock { $0 += 1 }
      return "should-not-run"
    }
    let resourceURL = try #require(URL(string: "https://my-resource.openai.azure.com/"))
    let guardedEndpoint = try RemoteEndpoint.azureOpenAI(
      baseURL: resourceURL,
      deployment: "gpt-4o",
      apiVersion: "2024-10-21",
      authentication: guardedAuth,
      transport: noDispatchTransport,
    )

    // Trailing slash on baseURL does not create double slash.
    let chatGuarded = OpenAIChatCompletionsModel.azureOpenAI(deployment: "gpt-4o", endpoint: guardedEndpoint)
    #expect(
      chatGuarded.endpointURL.absoluteString
        == "https://my-resource.openai.azure.com/openai/deployments/gpt-4o/chat/completions?api-version=2024-10-21")

    // Per-turn top-K on Chat -> invalidRequest before auth/HTTP.
    do {
      _ = try await LanguageModelSession(model: chatGuarded).respond(
        to: "Hi",
        options: GenerationOptions(samplingMode: .random(top: 5)),
      )
      Issue.record("Expected invalidRequest for top-K on Azure Chat")
    } catch RemoteModelError.invalidRequest {}

    // Per-turn seed on Responses -> invalidRequest before auth/HTTP.
    let responsesGuarded = OpenAIResponsesModel.azureOpenAI(deployment: "gpt-4o", endpoint: guardedEndpoint)
    do {
      _ = try await LanguageModelSession(model: responsesGuarded).respond(
        to: "Hi",
        options: GenerationOptions(samplingMode: .random(probabilityThreshold: 0.8, seed: 7)),
      )
      Issue.record("Expected invalidRequest for seed on Azure Responses")
    } catch RemoteModelError.invalidRequest {}

    // Per-turn TurnControls conflict (disabling unauthorized hosted tool) -> invalidRequest before auth/HTTP.
    do {
      _ = try await LanguageModelSession(model: responsesGuarded).respond(
        to: "Hi",
        metadata: OpenAIResponsesModel.TurnControls(disabledHostedTools: [.webSearch]).requestMetadata,
      )
      Issue.record("Expected invalidRequest for unauthorized TurnControls hosted tool")
    } catch RemoteModelError.invalidRequest {}

    // Per-turn Chat TurnControls conflict (unknown function name) -> invalidRequest before auth/HTTP.
    do {
      _ = try await LanguageModelSession(model: chatGuarded).respond(
        to: "Hi",
        metadata: OpenAIChatCompletionsModel.TurnControls(toolChoice: .function("unknown")).requestMetadata,
      )
      Issue.record("Expected invalidRequest for unknown Chat TurnControls function")
    } catch RemoteModelError.invalidRequest {}

    // Classic Azure Chat Completions endpoint rejects mismatched deployment IDs before authentication,
    // while v1 endpoints and classic Responses endpoints continue to accept any deployment ID.
    let mismatchedClassicChat = OpenAIChatCompletionsModel.azureOpenAI(
      deployment: "other-deployment", endpoint: guardedEndpoint,
    )
    do {
      _ = try await LanguageModelSession(model: mismatchedClassicChat).respond(to: "Hi")
      Issue.record("Expected invalidConfiguration for mismatched Azure classic Chat deployment")
    } catch RemoteModelError.invalidConfiguration {}

    let v1NoDispatch = try RemoteEndpoint.azureOpenAI(
      baseURL: resourceURL,
      authentication: guardedAuth,
      transport: noDispatchTransport,
    )
    #expect(
      (try? OpenAIChatCompletionsModel.Executor(
        configuration: OpenAIChatCompletionsModel.azureOpenAI(
          deployment: "other-deployment", endpoint: v1NoDispatch,
        ).executorConfiguration
      )) != nil
    )
    #expect(
      (try? OpenAIResponsesModel.Executor(
        configuration: OpenAIResponsesModel.azureOpenAI(
          deployment: "other-deployment", endpoint: guardedEndpoint,
        ).executorConfiguration
      )) != nil
    )

    #expect(authCalls.withLock { $0 } == 0)
    #expect(noDispatchTransport.recordedRequests.isEmpty)

    // Conflicting extraHeaders fail with invalidConfiguration before HTTP dispatch.
    let conflictingHeadersEndpoint = try RemoteEndpoint.azureOpenAI(
      baseURL: resourceURL,
      deployment: "gpt-4o",
      authentication: .apiKey("valid-key"),
      extraHeaders: ["X-Tenant": "a", "x-tenant": "b"],
      transport: noDispatchTransport,
    )
    do {
      _ = try await conflictingHeadersEndpoint.listModels(retryPolicy: .disabled)
      Issue.record("Expected invalidConfiguration for conflicting Azure extraHeaders")
    } catch RemoteModelError.invalidConfiguration {}
    #expect(noDispatchTransport.recordedRequests.isEmpty)

    // Blank credentials fail with missingCredentials before HTTP dispatch.
    let blankKeyEndpoint = try RemoteEndpoint.azureOpenAI(
      baseURL: resourceURL,
      deployment: "gpt-4o",
      authentication: .apiKey("   "),
      transport: noDispatchTransport,
    )
    do {
      _ = try await blankKeyEndpoint.listModels(retryPolicy: .disabled)
      Issue.record("Expected missingCredentials for blank Azure api-key")
    } catch RemoteModelError.missingCredentials {}
    #expect(noDispatchTransport.recordedRequests.isEmpty)

    // CanonicalOrigin strips api-version & userinfo so same-deployment reasoning replays across api-version upgrades
    // while each turn sends its own runtime api-version query parameter.
    let replayTransport = StubHTTPTransport([
      .json(
        body:
          #"{"choices":[{"message":{"content":"Turn 1","reasoning_content":"Azure thought"},"finish_reason":"stop"}]}"#),
      .json(body: #"{"choices":[{"message":{"content":"Turn 2"},"finish_reason":"stop"}]}"#),
    ])
    let v1TurnModel = try OpenAIChatCompletionsModel.azureOpenAI(
      deployment: "deepseek-deploy",
      baseURL: try #require(URL(string: "https://user:secret@my-resource.openai.azure.com")),
      apiVersion: "2024-10-21",
      authentication: .apiKey("k1"),
      transport: replayTransport,
      compatible: .init(reasoningReplay: .replay(scope: .allTurns, dialect: .reasoningContent)),
    )
    let session1 = LanguageModelSession(model: v1TurnModel)
    _ = try await session1.respond(to: "First")

    let v2TurnModel = try OpenAIChatCompletionsModel.azureOpenAI(
      deployment: "deepseek-deploy",
      baseURL: try #require(URL(string: "https://my-resource.openai.azure.com")),
      apiVersion: "2025-01-01-preview",
      authentication: .apiKey("k2"),
      transport: replayTransport,
      compatible: .init(reasoningReplay: .replay(scope: .allTurns, dialect: .reasoningContent)),
    )
    let session2 = LanguageModelSession(model: v2TurnModel, transcript: session1.transcript)
    _ = try await session2.respond(to: "Second")
    try #require(replayTransport.recordedRequests.count == 2)
    #expect(
      replayTransport.recordedRequests[0].url.query(percentEncoded: true) == "api-version=2024-10-21")
    #expect(
      replayTransport.recordedRequests[1].url.query(percentEncoded: true) == "api-version=2025-01-01-preview")
    let turn2Body = try TestJSON.parse(try #require(replayTransport.recordedRequests[1].body))
    let turn2Assistant = try #require(turn2Body["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(turn2Assistant["reasoning_content"] == .string("Azure thought"))

    // HTTP 400 propagates directly with zero fallback probing (ADR 0003).
    let transport400 = StubHTTPTransport([
      .json(
        statusCode: 400,
        body: #"{"error":{"code":"UnsupportedParameter","message":"Unsupported parameter"}}"#,
      )
    ])
    let model400 = try OpenAIChatCompletionsModel.azureOpenAI(
      deployment: "gpt-4o",
      baseURL: resourceURL,
      apiVersion: "2024-10-21",
      authentication: .apiKey("key"),
      transport: transport400,
    )
    do {
      _ = try await LanguageModelSession(model: model400).respond(to: "Hi")
      Issue.record("Expected HTTP 400 error")
    } catch let error as RemoteModelError {
      guard case .httpError(let statusCode, let providerCode, _, _) = error else {
        Issue.record("Expected httpError(400), got \(error)")
        return
      }
      #expect(statusCode == 400)
      #expect(providerCode == "UnsupportedParameter")
    }
    #expect(transport400.recordedRequests.count == 1)

    // Keyless Executor.Configuration strips userinfo, query (api-version), credentials, headers, transport, observer;
    // distinguishes deployments, classic vs v1 paths, and compatible option overrides.
    let endpointWithUserAndQuery = try RemoteEndpoint.azureOpenAI(
      baseURL: try #require(URL(string: "https://user:pass@my-resource.openai.azure.com?tenant=a#frag")),
      deployment: "gpt-4o",
      apiVersion: "2024-10-21",
      authentication: .apiKey("secret-1"),
      extraHeaders: ["X-A": "1"],
    )
    let endpointCleanOtherVersion = try RemoteEndpoint.azureOpenAI(
      baseURL: try #require(URL(string: "https://my-resource.openai.azure.com")),
      deployment: "gpt-4o",
      apiVersion: "2025-01-01-preview",
      authentication: .headers(["Authorization": "Bearer entra-2"]),
      extraHeaders: ["X-A": "2"],
      transport: noDispatchTransport,
    )
    let endpointV1 = try RemoteEndpoint.azureOpenAI(
      baseURL: try #require(URL(string: "https://my-resource.openai.azure.com")),
      authentication: .apiKey("secret-1"),
    )
    let endpointOtherDeployment = try RemoteEndpoint.azureOpenAI(
      baseURL: try #require(URL(string: "https://my-resource.openai.azure.com")),
      deployment: "gpt-4o-mini",
      apiVersion: "2024-10-21",
      authentication: .apiKey("secret-1"),
    )

    let chatA = OpenAIChatCompletionsModel.azureOpenAI(
      deployment: "gpt-4o", endpoint: endpointWithUserAndQuery, tokenUsageObserver: { _ in },
    )
    let chatB = OpenAIChatCompletionsModel.azureOpenAI(deployment: "gpt-4o", endpoint: endpointCleanOtherVersion)
    let chatV1 = OpenAIChatCompletionsModel.azureOpenAI(deployment: "gpt-4o", endpoint: endpointV1)
    let chatOtherDep = OpenAIChatCompletionsModel.azureOpenAI(
      deployment: "gpt-4o-mini", endpoint: endpointOtherDeployment,
    )
    let chatOverride = OpenAIChatCompletionsModel.azureOpenAI(
      deployment: "gpt-4o", endpoint: endpointCleanOtherVersion, compatible: .init(usesLegacyMaxTokens: true),
    )
    let chatOfficial = OpenAIChatCompletionsModel(id: "gpt-4o", endpoint: endpointCleanOtherVersion)

    #expect(chatA.executorConfiguration == chatB.executorConfiguration)
    #expect(
      Set([
        chatA.executorConfiguration,
        chatB.executorConfiguration,
        chatV1.executorConfiguration,
        chatOtherDep.executorConfiguration,
        chatOverride.executorConfiguration,
        chatOfficial.executorConfiguration,
      ]).count == 5)
  }

  @Test("DeepSeek preset uses api.deepseek.com, max_tokens, and all-turn reasoning_content replay with full overrides")
  func deepSeekPresetAndOverrides() async throws {
    let toolRoundSSE = """
      data: {"choices":[{"index":0,"delta":{"reasoning_content":"Check menu price"},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_ds_1","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"espresso\\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let turn1FinalSSE = """
      data: {"choices":[{"index":0,"delta":{"reasoning_content":"Price is 5"},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"content":"Espresso is 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let turn2SSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Anything else?"},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"deepseek-reasoner","owned_by":"deepseek"}]}"#),
      .stream(chunks: [Data(toolRoundSSE.utf8)]),
      .stream(chunks: [Data(turn1FinalSSE.utf8)]),
      .stream(chunks: [Data(turn2SSE.utf8)]),
    ])

    let endpoint = RemoteEndpoint.deepSeek(authentication: .apiKey("sk-deepseek"), transport: transport)
    #expect(endpoint.baseURL == RemoteEndpoint.deepSeekBaseURL)
    #expect(endpoint.baseURL.absoluteString == "https://api.deepseek.com")

    let discovered = try await endpoint.listModels(retryPolicy: .disabled)
    #expect(discovered.map(\.id) == ["deepseek-reasoner"])

    let model = OpenAIChatCompletionsModel.deepSeek(id: "deepseek-reasoner", endpoint: endpoint)
    #expect(model.compatibleOptions == .deepSeek)
    #expect(model.compatibleOptions?.usesLegacyMaxTokens == true)
    #expect(model.compatibleOptions?.reasoningReplay == .replay(scope: .allTurns, dialect: .reasoningContent))

    let session = LanguageModelSession(model: model, tools: [PresetPriceTool()])
    let turn1 = try await session.respond(
      to: "How much is espresso?",
      options: GenerationOptions(maximumResponseTokens: 512),
    )
    #expect(turn1.content == "Espresso is 5.")

    let turn2 = try await session.respond(to: "Great, thanks!")
    #expect(turn2.content == "Anything else?")

    try #require(transport.recordedRequests.count == 4)
    #expect(transport.recordedRequests[0].url.absoluteString == "https://api.deepseek.com/models")
    #expect(transport.recordedRequests[0].headers["Authorization"] == "Bearer sk-deepseek")
    #expect(transport.recordedRequests[1].url.absoluteString == "https://api.deepseek.com/chat/completions")

    let req1Body = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    #expect(req1Body["max_tokens"] == .integer(512))
    #expect(req1Body["max_completion_tokens"] == nil)
    #expect(req1Body["stream_options"]?["include_usage"] == .bool(true))

    // Tool-loop sub-round replays reasoning_content.
    let req2Body = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
    let req2Assistant = try #require(req2Body["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(req2Assistant["reasoning_content"] == .string("Check menu price"))

    // Subsequent user turn ALSO replays prior-turn reasoning_content under DeepSeek's all-turns default.
    let req3Body = try TestJSON.parse(try #require(transport.recordedRequests[3].body))
    let req3Assistants = try #require(req3Body["messages"]?.arrayValue).filter { $0["role"] == .string("assistant") }
    #expect(req3Assistants.count == 2)
    #expect(req3Assistants[0]["reasoning_content"] == .string("Check menu price"))
    #expect(req3Assistants[1]["reasoning_content"] == .string("Price is 5"))

    // Callers can override both endpoint (e.g. /v1 proxy) and any CompatibleOptions field, and use Responses API.
    let overrideTransport = StubHTTPTransport([
      .stream(chunks: [Data(turn2SSE.utf8)]),
      .stream(
        chunks: [
          Data(
            """
            event: response.completed
            data: {"type":"response.completed","response":{"id":"resp_ds","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"DeepSeek responses"}]}]}}

            """.utf8)
        ]),
    ])
    let proxyEndpoint = try RemoteEndpoint.deepSeek(
      baseURL: try #require(URL(string: "https://proxy.example.test/deepseek/v1")),
      authentication: .apiKey("sk-proxy"),
      transport: overrideTransport,
    )
    let overriddenChat = OpenAIChatCompletionsModel.deepSeek(
      id: "deepseek-chat",
      endpoint: proxyEndpoint,
      compatible: .init(usesLegacyMaxTokens: false, includesStreamUsage: false, reasoningReplay: .disabled),
    )
    #expect(overriddenChat.compatibleOptions?.usesLegacyMaxTokens == false)
    #expect(overriddenChat.compatibleOptions?.reasoningReplay == .disabled)
    _ = try await LanguageModelSession(model: overriddenChat).respond(
      to: "Hello",
      options: GenerationOptions(maximumResponseTokens: 128),
    )
    let overrideBody = try TestJSON.parse(try #require(overrideTransport.recordedRequests[0].body))
    #expect(
      overrideTransport.recordedRequests[0].url.absoluteString
        == "https://proxy.example.test/deepseek/v1/chat/completions")
    #expect(overrideBody["max_completion_tokens"] == .integer(128))
    #expect(overrideBody["max_tokens"] == nil)
    #expect(overrideBody["stream_options"] == nil)

    let dsResponses = OpenAIResponsesModel.deepSeek(
      id: "deepseek-chat",
      authentication: .apiKey("sk-deepseek"),
      transport: overrideTransport,
    )
    #expect(dsResponses.endpointURL.absoluteString == "https://api.deepseek.com/responses")
    #expect(dsResponses.compatibleOptions == .deepSeek)
    #expect(dsResponses.options.reasoningScope == .allTurns)
    let dsResponsesReply = try await LanguageModelSession(model: dsResponses).respond(to: "Hello")
    #expect(dsResponsesReply.content == "DeepSeek responses")

    // DeepSeek Responses thinking mode: unsigned reasoning_text items replay across tool loops and turns.
    let dsRespToolRound1 = """
      event: response.reasoning_text.delta
      data: {"type":"response.reasoning_text.delta","output_index":0,"item_id":"rs_ds_1","delta":"Check "}

      event: response.reasoning_text.delta
      data: {"type":"response.reasoning_text.delta","output_index":0,"item_id":"rs_ds_1","delta":"latte price"}

      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_ds1","status":"completed","output":[{"type":"reasoning","id":"rs_ds_1","content":[{"type":"reasoning_text","text":"Check latte price"}]},{"type":"function_call","id":"fc_ds_1","call_id":"call_ds_r1","name":"lookup_price","arguments":"{\\"item\\":\\"latte\\"}"}],"usage":{"input_tokens":10,"output_tokens":6,"total_tokens":16}}}

      """
    let dsRespTurn1Answer = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"r_ds2","status":"completed","output":[{"type":"reasoning","id":"rs_ds_2","summary":[],"content":[{"type":"reasoning_text","text":"Format answer"}]},{"type":"message","id":"m_ds_2","role":"assistant","content":[{"type":"output_text","text":"Latte is 5."}]}],"usage":{"input_tokens":14,"output_tokens":5,"total_tokens":19}}}

      """
    let dsRespTurn2Answer =
      #"{"id":"r_ds3","status":"completed","output":[{"type":"message","id":"m_ds_3","role":"assistant","content":[{"type":"output_text","text":"You're welcome."}]}],"usage":{"input_tokens":18,"output_tokens":3,"total_tokens":21}}"#
    let dsRespTransport = StubHTTPTransport([
      .stream(chunks: [Data(dsRespToolRound1.utf8)]),
      .stream(chunks: [Data(dsRespTurn1Answer.utf8)]),
      .json(body: dsRespTurn2Answer),
    ])
    let dsRespModel = OpenAIResponsesModel.deepSeek(
      id: "deepseek-reasoner",
      authentication: .apiKey("ds-resp-key"),
      transport: dsRespTransport,
    )
    let dsRespSession = LanguageModelSession(model: dsRespModel, tools: [PresetPriceTool()])
    let dsTurn1 = try await dsRespSession.respond(to: "How much is a latte?")
    #expect(dsTurn1.content == "Latte is 5.")
    // Verify `"summary": []` fell back to `"content"` (`reasoning_text`) for visible transcript reasoning too.
    let visibleReasonings = dsRespSession.transcript.compactMap { entry -> String? in
      guard case .reasoning(let reasoning) = entry else { return nil }
      return reasoning.segments.compactMap { segment -> String? in
        if case .text(let part) = segment { return part.content }
        return nil
      }.joined()
    }
    #expect(visibleReasonings.contains("Format answer"))
    let dsTurn2 = try await dsRespSession.respond(to: "Thanks")
    #expect(dsTurn2.content == "You're welcome.")

    try #require(dsRespTransport.recordedRequests.count == 3)
    let dsRespReq2 = try TestJSON.parse(try #require(dsRespTransport.recordedRequests[1].body))
    let dsRespReq2Input = try #require(dsRespReq2["input"]?.arrayValue)
    let replayedRound1Reasoning = try #require(dsRespReq2Input.first { $0["type"] == .string("reasoning") })
    #expect(replayedRound1Reasoning["content"]?[0]?["type"] == .string("reasoning_text"))
    #expect(replayedRound1Reasoning["content"]?[0]?["text"] == .string("Check latte price"))
    #expect(replayedRound1Reasoning["encrypted_content"] == nil)
    #expect(replayedRound1Reasoning["summary"] == nil)

    let dsRespReq3 = try TestJSON.parse(try #require(dsRespTransport.recordedRequests[2].body))
    let dsRespReq3Input = try #require(dsRespReq3["input"]?.arrayValue)
    let replayedAllTurnReasonings = dsRespReq3Input.filter { $0["type"] == .string("reasoning") }
    try #require(replayedAllTurnReasonings.count == 2)
    #expect(replayedAllTurnReasonings[0]["content"]?[0]?["text"] == .string("Check latte price"))
    #expect(replayedAllTurnReasonings[1]["content"]?[0]?["text"] == .string("Format answer"))

    // Invalid custom DeepSeek URL fails fast before auth; keyless identity excludes secrets/observers.
    let authCalls = Mutex<Int>(0)
    do {
      _ = try RemoteEndpoint.deepSeek(
        baseURL: try #require(URL(string: "ftp://api.deepseek.com")),
        authentication: .apiKey {
          authCalls.withLock { $0 += 1 }
          return "unused"
        },
      )
      Issue.record("Expected invalidConfiguration for invalid DeepSeek baseURL")
    } catch RemoteModelError.invalidConfiguration {}
    #expect(authCalls.withLock { $0 } == 0)

    let dsA = OpenAIChatCompletionsModel.deepSeek(
      id: "deepseek-reasoner", authentication: .apiKey("k1"), tokenUsageObserver: { _ in },
    )
    let dsB = OpenAIChatCompletionsModel.deepSeek(
      id: "deepseek-reasoner", authentication: .apiKey("k2"), extraHeaders: ["X-Trace": "1"],
    )
    let dsCustom = OpenAIChatCompletionsModel.deepSeek(
      id: "deepseek-reasoner", endpoint: proxyEndpoint,
    )
    let dsDisabled = OpenAIChatCompletionsModel.deepSeek(
      id: "deepseek-reasoner", authentication: .apiKey("k1"), compatible: .init(reasoningReplay: .disabled),
    )
    #expect(dsA.executorConfiguration == dsB.executorConfiguration)
    #expect(
      Set([
        dsA.executorConfiguration,
        dsB.executorConfiguration,
        dsCustom.executorConfiguration,
        dsDisabled.executorConfiguration,
      ]).count == 3)
  }

  @Test("Ollama and vLLM presets use local defaults, legacy max_tokens, reasoning dialect replay, and full overrides")
  func ollamaAndVLLMPresetsAndOverrides() async throws {
    let toolRoundSSE = """
      data: {"choices":[{"index":0,"delta":{"reasoning":"Local thought step"},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_ol_1","type":"function","function":{"name":"lookup_price","arguments":"{\\"item\\":\\"matcha\\"}"}}]},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """
    let turn1AnswerSSE = """
      data: {"choices":[{"index":0,"delta":{"reasoning":"Wrap up"},"finish_reason":null}]}

      data: {"choices":[{"index":0,"delta":{"content":"Matcha is 5."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let turn2AnswerSSE = """
      data: {"choices":[{"index":0,"delta":{"content":"Follow-up."},"finish_reason":"stop"}]}

      data: [DONE]

      """
    let ollamaTransport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"qwen3:8b","owned_by":"ollama"}]}"#),
      .stream(chunks: [Data(toolRoundSSE.utf8)]),
      .stream(chunks: [Data(turn1AnswerSSE.utf8)]),
      .stream(chunks: [Data(turn2AnswerSSE.utf8)]),
    ])

    let ollamaEndpoint = RemoteEndpoint.ollama(transport: ollamaTransport)
    #expect(ollamaEndpoint.baseURL == RemoteEndpoint.ollamaBaseURL)
    #expect(ollamaEndpoint.baseURL.absoluteString == "http://localhost:11434/v1")

    let ollamaModels = try await ollamaEndpoint.listModels(retryPolicy: .disabled)
    #expect(ollamaModels.map(\.id) == ["qwen3:8b"])
    #expect(ollamaTransport.recordedRequests[0].url.absoluteString == "http://localhost:11434/v1/models")
    #expect(ollamaTransport.recordedRequests[0].headers["Authorization"] == nil)

    let defaultOllama = OpenAIChatCompletionsModel.ollama(id: "qwen3:8b")
    #expect(defaultOllama.endpointURL.absoluteString == "http://localhost:11434/v1/chat/completions")
    #expect(defaultOllama.compatibleOptions == .ollama)

    let ollamaChat = OpenAIChatCompletionsModel.ollama(id: "qwen3:8b", endpoint: ollamaEndpoint)
    let session = LanguageModelSession(model: ollamaChat, tools: [PresetPriceTool()])
    let turn1 = try await session.respond(
      to: "Price of matcha?",
      options: GenerationOptions(maximumResponseTokens: 200),
    )
    #expect(turn1.content == "Matcha is 5.")
    let turn2 = try await session.respond(to: "Thanks!")
    #expect(turn2.content == "Follow-up.")

    try #require(ollamaTransport.recordedRequests.count == 4)
    #expect(ollamaTransport.recordedRequests[1].url.absoluteString == "http://localhost:11434/v1/chat/completions")
    #expect(ollamaTransport.recordedRequests[1].headers["Authorization"] == nil)

    let req1Body = try TestJSON.parse(try #require(ollamaTransport.recordedRequests[1].body))
    #expect(req1Body["max_tokens"] == .integer(200))
    #expect(req1Body["max_completion_tokens"] == nil)
    #expect(req1Body["stream_options"]?["include_usage"] == .bool(true))

    // Active tool round replays `reasoning`.
    let req2Body = try TestJSON.parse(try #require(ollamaTransport.recordedRequests[2].body))
    let req2Assistant = try #require(req2Body["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(req2Assistant["reasoning"] == .string("Local thought step"))
    #expect(req2Assistant["reasoning_content"] == nil)

    // Subsequent user turn omits prior-turn reasoning under default `.currentTurn` scope.
    let req3Body = try TestJSON.parse(try #require(ollamaTransport.recordedRequests[3].body))
    for msg in try #require(req3Body["messages"]?.arrayValue) where msg["role"] == .string("assistant") {
      #expect(msg["reasoning"] == nil)
    }

    // Ollama Cloud / custom host + option overrides (tagged reasoning + omit stream_options) + Responses preset.
    let customOllamaTransport = StubHTTPTransport([
      try .sseFixture(named: "openai-chat-think-split.sse", chunking: .whole),
      .stream(
        chunks: [
          Data(
            """
            event: response.completed
            data: {"type":"response.completed","response":{"id":"resp_ol","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"Ollama responses"}]}]}}

            """.utf8)
        ]),
    ])
    let cloudEndpoint = try RemoteEndpoint.ollama(
      baseURL: try #require(URL(string: "https://ollama.com/v1")),
      authentication: .apiKey("ollama-cloud-key"),
      transport: customOllamaTransport,
    )
    var taggedOpts = OpenAIChatCompletionsModel.CompatibleOptions.ollama
    taggedOpts.extractsTaggedReasoning = true
    taggedOpts.includesStreamUsage = false
    let taggedOllama = OpenAIChatCompletionsModel.ollama(
      id: "deepseek-r1:8b",
      endpoint: cloudEndpoint,
      compatible: taggedOpts,
    )
    let taggedReply = try await LanguageModelSession(model: taggedOllama).respond(to: "Compute")
    #expect(taggedReply.content == "The answer is 7.")
    #expect(customOllamaTransport.recordedRequests[0].url.absoluteString == "https://ollama.com/v1/chat/completions")
    #expect(customOllamaTransport.recordedRequests[0].headers["Authorization"] == "Bearer ollama-cloud-key")
    let taggedBody = try TestJSON.parse(try #require(customOllamaTransport.recordedRequests[0].body))
    #expect(taggedBody["stream_options"] == nil)

    let ollamaResponses = OpenAIResponsesModel.ollama(id: "qwen3:8b", endpoint: cloudEndpoint)
    #expect(ollamaResponses.endpointURL.absoluteString == "https://ollama.com/v1/responses")
    #expect(ollamaResponses.compatibleOptions == .default)
    let ollamaResponsesReply = try await LanguageModelSession(model: ollamaResponses).respond(to: "Hi")
    #expect(ollamaResponsesReply.content == "Ollama responses")
    #expect(
      OpenAIResponsesModel.ollama(id: "qwen3:8b").endpointURL.absoluteString == "http://localhost:11434/v1/responses")

    // vLLM defaults to http://localhost:8000/v1, .none auth (optional Bearer), max_tokens, and reasoning replay.
    let vllmTransport = StubHTTPTransport([
      .json(
        body: #"{"choices":[{"message":{"content":"vLLM reply","reasoning":"vLLM step"},"finish_reason":"stop"}]}"#),
      .json(body: #"{"choices":[{"message":{"content":"vLLM next"},"finish_reason":"stop"}]}"#),
      .stream(
        chunks: [
          Data(
            """
            event: response.completed
            data: {"type":"response.completed","response":{"id":"resp_vllm","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"vLLM responses"}]}]}}

            """.utf8)
        ]),
    ])
    let vllmEndpoint = RemoteEndpoint.vLLM(authentication: .apiKey("vllm-key"), transport: vllmTransport)
    #expect(vllmEndpoint.baseURL == RemoteEndpoint.vLLMBaseURL)
    #expect(vllmEndpoint.baseURL.absoluteString == "http://localhost:8000/v1")

    var vllmAllTurns = OpenAIChatCompletionsModel.CompatibleOptions.vLLM
    vllmAllTurns.reasoningReplay = .replay(scope: .allTurns, dialect: .reasoning)
    let vllmChat = OpenAIChatCompletionsModel.vLLM(
      id: "Qwen/Qwen3-8B",
      endpoint: vllmEndpoint,
      compatible: vllmAllTurns,
    )
    let vllmSession = LanguageModelSession(model: vllmChat)
    _ = try await vllmSession.respond(to: "First", options: GenerationOptions(maximumResponseTokens: 100))
    _ = try await vllmSession.respond(to: "Second")

    let vllmResponses = OpenAIResponsesModel.vLLM(id: "Qwen/Qwen3-8B", endpoint: vllmEndpoint)
    let vllmResponsesReply = try await LanguageModelSession(model: vllmResponses).respond(to: "Hi")
    #expect(vllmResponsesReply.content == "vLLM responses")
    #expect(
      OpenAIChatCompletionsModel.vLLM(id: "Qwen/Qwen3-8B").endpointURL.absoluteString
        == "http://localhost:8000/v1/chat/completions")
    #expect(
      OpenAIResponsesModel.vLLM(id: "Qwen/Qwen3-8B").endpointURL.absoluteString == "http://localhost:8000/v1/responses")

    try #require(vllmTransport.recordedRequests.count == 3)
    #expect(vllmTransport.recordedRequests[0].url.absoluteString == "http://localhost:8000/v1/chat/completions")
    #expect(vllmTransport.recordedRequests[0].headers["Authorization"] == "Bearer vllm-key")
    let vllmReq1 = try TestJSON.parse(try #require(vllmTransport.recordedRequests[0].body))
    #expect(vllmReq1["max_tokens"] == .integer(100))
    #expect(vllmReq1["max_completion_tokens"] == nil)
    let vllmReq2 = try TestJSON.parse(try #require(vllmTransport.recordedRequests[1].body))
    let vllmAssistant = try #require(vllmReq2["messages"]?.arrayValue?.first { $0["role"] == .string("assistant") })
    #expect(vllmAssistant["reasoning"] == .string("vLLM step"))
    #expect(vllmTransport.recordedRequests[2].url.absoluteString == "http://localhost:8000/v1/responses")
  }

  @Test("Presets fail fast on invalid config or turn conflicts, reject HTTP 400 fallback, and interop without generics")
  func crossPresetErrorsIdentityAndNonGenericInterop() async throws {
    let authCalls = Mutex<Int>(0)
    let emptyTransport = StubHTTPTransport([])
    let guardedAuth = RemoteAuthentication.apiKey {
      authCalls.withLock { $0 += 1 }
      return "unused"
    }

    // Invalid custom URLs fail fast with invalidConfiguration before auth/HTTP.
    for bad in ["ftp://localhost:11434/v1", "http:///v1"] {
      let url = try #require(URL(string: bad))
      do {
        _ = try RemoteEndpoint.ollama(baseURL: url, authentication: guardedAuth, transport: emptyTransport)
        Issue.record("Expected invalidConfiguration for Ollama baseURL \(bad)")
      } catch RemoteModelError.invalidConfiguration {}

      do {
        _ = try RemoteEndpoint.vLLM(baseURL: url, authentication: guardedAuth, transport: emptyTransport)
        Issue.record("Expected invalidConfiguration for vLLM baseURL \(bad)")
      } catch RemoteModelError.invalidConfiguration {}
    }

    // Blank model IDs fail fast with invalidConfiguration before auth/HTTP.
    let deepSeekBlank = OpenAIChatCompletionsModel.deepSeek(
      id: "  ", authentication: guardedAuth, transport: emptyTransport,
    )
    let ollamaBlank = OpenAIChatCompletionsModel.ollama(
      id: "", endpoint: .ollama(authentication: guardedAuth, transport: emptyTransport),
    )
    let vllmBlank = OpenAIResponsesModel.vLLM(
      id: "\n", endpoint: .vLLM(authentication: guardedAuth, transport: emptyTransport),
    )
    for session in [
      LanguageModelSession(model: deepSeekBlank),
      LanguageModelSession(model: ollamaBlank),
      LanguageModelSession(model: vllmBlank),
    ] {
      do {
        _ = try await session.respond(to: "Hi")
        Issue.record("Expected invalidConfiguration for blank model ID")
      } catch RemoteModelError.invalidConfiguration {}
    }

    // Per-turn conflicts fail with invalidRequest before auth/HTTP.
    let ollamaGuarded = OpenAIChatCompletionsModel.ollama(
      id: "qwen3:8b", endpoint: .ollama(authentication: guardedAuth, transport: emptyTransport),
    )
    do {
      _ = try await LanguageModelSession(model: ollamaGuarded).respond(
        to: "Hi",
        options: GenerationOptions(samplingMode: .random(top: 20)),
      )
      Issue.record("Expected invalidRequest for top-K on Ollama Chat")
    } catch RemoteModelError.invalidRequest {}

    let vllmGuarded = OpenAIResponsesModel.vLLM(
      id: "Qwen/Qwen3-8B", endpoint: .vLLM(authentication: guardedAuth, transport: emptyTransport),
    )
    do {
      _ = try await LanguageModelSession(model: vllmGuarded).respond(
        to: "Hi",
        options: GenerationOptions(samplingMode: .random(probabilityThreshold: 0.9, seed: 1)),
      )
      Issue.record("Expected invalidRequest for seed on vLLM Responses")
    } catch RemoteModelError.invalidRequest {}

    #expect(authCalls.withLock { $0 } == 0)
    #expect(emptyTransport.recordedRequests.isEmpty)

    // HTTP 400 propagates directly on DeepSeek and Ollama with zero fallback retries (ADR 0003).
    let ds400Transport = StubHTTPTransport([
      .json(statusCode: 400, body: #"{"error":{"message":"Invalid reasoning replay","code":"invalid_request_error"}}"#)
    ])
    let ds400 = OpenAIChatCompletionsModel.deepSeek(
      id: "deepseek-reasoner", authentication: .apiKey("k"), transport: ds400Transport,
    )
    do {
      _ = try await LanguageModelSession(model: ds400).respond(to: "Hi")
      Issue.record("Expected HTTP 400 on DeepSeek")
    } catch let error as RemoteModelError {
      guard case .httpError(let statusCode, _, _, _) = error else {
        Issue.record("Expected httpError(400), got \(error)")
        return
      }
      #expect(statusCode == 400)
    }
    #expect(ds400Transport.recordedRequests.count == 1)

    // Concrete non-generic collection interop and keyless Executor.Configuration identity across all presets.
    let azureEndpoint = try RemoteEndpoint.azureOpenAI(
      baseURL: try #require(URL(string: "https://my-resource.openai.azure.com")),
      deployment: "gpt-4o",
      authentication: .apiKey("az"),
    )
    let chatModels: [OpenAIChatCompletionsModel] = [
      OpenAIChatCompletionsModel(id: "gpt-6-luna", endpoint: .openAI(authentication: .none)),
      OpenAIChatCompletionsModel.compatible(id: "custom", endpoint: .openAI(authentication: .none)),
      OpenAIChatCompletionsModel.azureOpenAI(deployment: "gpt-4o", endpoint: azureEndpoint),
      OpenAIChatCompletionsModel.deepSeek(id: "deepseek-reasoner", authentication: .apiKey("ds")),
      OpenAIChatCompletionsModel.ollama(id: "qwen3:8b"),
      OpenAIChatCompletionsModel.vLLM(id: "qwen3:8b"),
    ]
    #expect(chatModels.count == 6)
    #expect(Set(chatModels.map(\.executorConfiguration)).count == 6)
    #expect(chatModels[0].compatibleOptions == nil)
    #expect(chatModels[1].compatibleOptions == .default)
    #expect(chatModels[2].compatibleOptions == .default)
    #expect(chatModels[3].compatibleOptions == .deepSeek)
    #expect(chatModels[4].compatibleOptions == .ollama)
    #expect(chatModels[5].compatibleOptions == .vLLM)

    let ollamaKeylessA = OpenAIChatCompletionsModel.ollama(id: "qwen3:8b", tokenUsageObserver: { _ in })
    let ollamaKeylessB = OpenAIChatCompletionsModel.ollama(
      id: "qwen3:8b",
      endpoint: .ollama(authentication: .apiKey("secret"), extraHeaders: ["X-A": "1"], transport: emptyTransport),
    )
    #expect(ollamaKeylessA.executorConfiguration == ollamaKeylessB.executorConfiguration)

    let responsesModels: [OpenAIResponsesModel] = [
      OpenAIResponsesModel(id: "gpt-6-luna", endpoint: .openAI(authentication: .none)),
      OpenAIResponsesModel.compatible(id: "custom", endpoint: .openAI(authentication: .none)),
      OpenAIResponsesModel.azureOpenAI(deployment: "gpt-4o", endpoint: azureEndpoint),
      OpenAIResponsesModel.deepSeek(id: "deepseek-chat", authentication: .apiKey("ds")),
      OpenAIResponsesModel.ollama(id: "qwen3:8b"),
      OpenAIResponsesModel.vLLM(id: "qwen3:8b"),
    ]
    #expect(responsesModels.count == 6)
    #expect(Set(responsesModels.map(\.executorConfiguration)).count == 6)
    #expect(responsesModels[0].compatibleOptions == nil)
    #expect(responsesModels[1].compatibleOptions == .default)
    #expect(responsesModels[2].compatibleOptions == .default)
    #expect(responsesModels[3].compatibleOptions == .deepSeek)
    #expect(responsesModels[4].compatibleOptions == .default)
    #expect(responsesModels[5].compatibleOptions == .default)
  }
}
