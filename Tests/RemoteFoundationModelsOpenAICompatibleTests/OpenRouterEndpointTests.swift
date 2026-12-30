import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

@Suite("OpenRouter endpoint, residency regions, attribution, and discovery")
struct OpenRouterEndpointTests {
  @Test("Default, EU, and US OpenRouter endpoints resolve official v1 prefixes and return OpenRouterEndpoint")
  func regionalPrefixesAndDiscovery() async throws {
    let modelsJSON =
      #"{"data":[{"id":"anthropic/claude-sonnet-4","name":"Claude Sonnet 4","context_length":200000,"supported_parameters":["tools","structured_outputs","reasoning"]}]}"#
    let transport = StubHTTPTransport([
      .json(body: modelsJSON),
      .json(body: modelsJSON),
      .json(body: modelsJSON),
    ])

    let globalEndpoint: OpenRouterEndpoint = .openRouter(
      authentication: .apiKey("sk-or-global"),
      transport: transport,
    )
    let euEndpoint: OpenRouterEndpoint = .openRouter(
      region: .eu,
      authentication: .apiKey("sk-or-eu"),
      transport: transport,
    )
    let usEndpoint: OpenRouterEndpoint = .openRouter(
      region: .us,
      authentication: .apiKey("sk-or-us"),
      transport: transport,
    )

    #expect(globalEndpoint.baseURL.absoluteString == "https://openrouter.ai/api/v1")
    #expect(euEndpoint.baseURL.absoluteString == "https://eu.openrouter.ai/api/v1")
    #expect(usEndpoint.baseURL.absoluteString == "https://us.openrouter.ai/api/v1")
    #expect(OpenRouter.Region.global.baseURL == RemoteEndpoint.openRouterBaseURL)
    #expect(OpenRouter.Region.eu.baseURL == RemoteEndpoint.openRouterEUBaseURL)
    #expect(OpenRouter.Region.us.baseURL == RemoteEndpoint.openRouterUSBaseURL)

    let globalModels = try await globalEndpoint.listModels(retryPolicy: .disabled)
    let euModels = try await euEndpoint.listModels(retryPolicy: .disabled)
    let usModels = try await usEndpoint.listModels(retryPolicy: .disabled)

    #expect(globalModels.first?.id == "anthropic/claude-sonnet-4")
    #expect(globalModels.first?.supportsToolCalling == true)
    #expect(globalModels.first?.supportsStructuredOutput == true)
    #expect(globalModels.first?.supportsReasoning == true)
    #expect(euModels.count == 1)
    #expect(usModels.count == 1)

    let requests = transport.recordedRequests
    #expect(requests.count == 3)
    #expect(requests[0].method == "GET")
    #expect(requests[0].url.absoluteString == "https://openrouter.ai/api/v1/models")
    #expect(requests[0].body == nil)
    #expect(requests[0].headers["Authorization"] == "Bearer sk-or-global")
    #expect(requests[0].headers["HTTP-Referer"] == nil)
    #expect(requests[0].headers["X-OpenRouter-Title"] == nil)

    #expect(requests[1].url.absoluteString == "https://eu.openrouter.ai/api/v1/models")
    #expect(requests[2].url.absoluteString == "https://us.openrouter.ai/api/v1/models")

    let euChat = euEndpoint.chatModel(id: "openai/gpt-5.2")
    #expect(euChat.baseURL == RemoteEndpoint.openRouterEUBaseURL)
    #expect(euChat.endpointURL.absoluteString == "https://eu.openrouter.ai/api/v1/chat/completions")

    let usResponses = usEndpoint.responsesModel(id: "openai/gpt-5.2")
    #expect(usResponses.baseURL == RemoteEndpoint.openRouterUSBaseURL)
    #expect(usResponses.endpointURL.absoluteString == "https://us.openrouter.ai/api/v1/responses")
  }

  @Test("Custom proxy URLs resolve cleanly and invalid URLs throw invalidConfiguration")
  func customProxyURLAndValidation() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"openai/gpt-5.2"}]}"#)
    ])
    let proxyURL = try #require(URL(string: "https://proxy.example.test/openrouter/v1"))
    let endpoint: OpenRouterEndpoint = try .openRouter(
      baseURL: proxyURL,
      authentication: .apiKey("sk-or-proxy"),
      referer: "https://app.example.test",
      title: "Proxy App",
      transport: transport,
    )
    #expect(endpoint.chatModel(id: "openai/gpt-5.2").baseURL == proxyURL)
    #expect(
      endpoint.chatModel(id: "openai/gpt-5.2").endpointURL.absoluteString
        == "https://proxy.example.test/openrouter/v1/chat/completions")
    #expect(endpoint.responsesModel(id: "openai/gpt-5.2").baseURL == proxyURL)
    #expect(
      endpoint.responsesModel(id: "openai/gpt-5.2").endpointURL.absoluteString
        == "https://proxy.example.test/openrouter/v1/responses")

    let discovered = try await endpoint.listModels(retryPolicy: .disabled)
    #expect(discovered.map(\.id) == ["openai/gpt-5.2"])

    let request = try #require(transport.recordedRequests.first)
    #expect(request.url.absoluteString == "https://proxy.example.test/openrouter/v1/models")
    #expect(request.body == nil)
    #expect(request.headers["HTTP-Referer"] == "https://app.example.test")
    #expect(request.headers["X-OpenRouter-Title"] == "Proxy App")

    let invalidURL = try #require(URL(string: "ftp://openrouter.example.test/v1"))
    #expect {
      _ = try RemoteEndpoint.openRouter(baseURL: invalidURL, authentication: .none)
    } throws: { error in
      guard case RemoteModelError.invalidConfiguration = error else { return false }
      return true
    }
  }

  @Test("Attribution headers trim whitespace, omit blanks, merge identical extraHeaders, and reject conflicts")
  func attributionHeadersAndConflictDetection() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[]}"#),
      .json(body: #"{"data":[]}"#),
    ])

    let cleanEndpoint = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-1"),
      referer: "  https://myapp.example.test  ",
      title: "  My App  ",
      extraHeaders: [
        "http-referer": "https://myapp.example.test",
        "X-Custom": "abc",
      ],
      transport: transport,
    )
    _ = try await cleanEndpoint.listModels(retryPolicy: .disabled)

    let blankEndpoint = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-2"),
      referer: "   ",
      title: "\n",
      transport: transport,
    )
    _ = try await blankEndpoint.listModels(retryPolicy: .disabled)

    let firstHeaders = transport.recordedRequests[0].headers
    #expect(firstHeaders["HTTP-Referer"] == "https://myapp.example.test")
    #expect(firstHeaders["X-OpenRouter-Title"] == "My App")
    #expect(firstHeaders["X-Custom"] == "abc")

    let secondHeaders = transport.recordedRequests[1].headers
    #expect(secondHeaders["HTTP-Referer"] == nil)
    #expect(secondHeaders["X-OpenRouter-Title"] == nil)

    let exactCaseConflict = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-3"),
      referer: "https://myapp.example.test",
      extraHeaders: ["HTTP-Referer": "https://other.example.test"],
      transport: transport,
    )
    await #expect {
      _ = try await exactCaseConflict.listModels(retryPolicy: .disabled)
    } throws: { error in
      guard case RemoteModelError.invalidConfiguration = error else { return false }
      return true
    }

    let mixedCaseConflict = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-4"),
      title: "My App",
      extraHeaders: ["x-openrouter-title": "Other App"],
      transport: transport,
    )
    await #expect {
      _ = try await mixedCaseConflict.listModels(retryPolicy: .disabled)
    } throws: { error in
      guard case RemoteModelError.invalidConfiguration = error else { return false }
      return true
    }

    #expect(transport.recordedRequests.count == 2)
  }

  @Test("Conflicting OpenRouter referer/title and extraHeaders fail with invalidConfiguration before authentication")
  func conflictingAttributionHeadersFailBeforeAuthentication() async throws {
    let authCalls = Mutex<Int>(0)
    let countingAuth = RemoteAuthentication.apiKey {
      authCalls.withLock { $0 += 1 }
      return "sk-or-never-called"
    }
    let transport = StubHTTPTransport()

    // 1. Throwing openRouter(baseURL:) rejects conflicting referer/title immediately on construction.
    let proxyURL = try #require(URL(string: "https://proxy.example.test/openrouter/v1"))
    #expect {
      _ = try RemoteEndpoint.openRouter(
        baseURL: proxyURL,
        authentication: countingAuth,
        referer: "https://app.example.test",
        extraHeaders: ["http-referer": "https://other.example.test"],
        transport: transport,
      )
    } throws: { error in
      guard case RemoteModelError.invalidConfiguration = error else { return false }
      return true
    }

    #expect {
      _ = try RemoteEndpoint.openRouter(
        baseURL: proxyURL,
        authentication: countingAuth,
        title: "My App",
        extraHeaders: ["X-OpenRouter-Title": "Other App"],
        transport: transport,
      )
    } throws: { error in
      guard case RemoteModelError.invalidConfiguration = error else { return false }
      return true
    }

    // 2. Non-throwing openRouter(region:) fails pre-auth on listModels() and on inference turns.
    let regionRefererConflict = RemoteEndpoint.openRouter(
      region: .global,
      authentication: countingAuth,
      referer: "https://app.example.test",
      extraHeaders: ["HTTP-Referer": "https://other.example.test"],
      transport: transport,
    )
    await #expect {
      _ = try await regionRefererConflict.listModels(retryPolicy: .disabled)
    } throws: { error in
      guard case RemoteModelError.invalidConfiguration = error else { return false }
      return true
    }

    let regionTitleConflict = RemoteEndpoint.openRouter(
      region: .eu,
      authentication: countingAuth,
      title: "My App",
      extraHeaders: ["x-openrouter-title": "Other App"],
      transport: transport,
    )
    let chatModel = regionTitleConflict.chatModel(id: "anthropic/claude-sonnet-4")
    await #expect {
      _ = try await LanguageModelSession(model: chatModel).respond(to: "Hi")
    } throws: { error in
      guard case RemoteModelError.invalidConfiguration = error else { return false }
      return true
    }

    let multiCasingConflict = RemoteEndpoint.openRouter(
      region: .global,
      authentication: countingAuth,
      referer: "https://app.example.test",
      extraHeaders: [
        "HTTP-Referer": "https://other.example.test",
        "http-referer": "https://app.example.test",
        "HTTP-REFERER": "https://app.example.test",
      ],
      transport: transport,
    )
    await #expect {
      _ = try await multiCasingConflict.listModels(retryPolicy: .disabled)
    } throws: { error in
      guard case RemoteModelError.invalidConfiguration = error else { return false }
      return true
    }

    #expect(authCalls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("listUserModels targets GET .../models/user across regions, proxies, pagination, and pre-auth conflicts")
  func listUserModelsDiscovery() async throws {
    let page1 =
      #"{"data":[{"id":"anthropic/claude-sonnet-4","name":"Claude Sonnet 4","context_length":200000,"supported_parameters":["tools","reasoning"]}],"links":{"next":"user?page=2"}}"#
    let page2 =
      #"{"data":[{"id":"anthropic/claude-sonnet-4"},{"id":"openai/gpt-5.2","supported_parameters":["structured_outputs"]}]}"#
    let euBody = #"{"data":[{"id":"mistralai/mistral-large"}]}"#
    let usBody = #"{"data":[{"id":"meta-llama/llama-4-maverick"}]}"#
    let proxyBody = #"{"data":[{"id":"google/gemini-2.5-flash"}]}"#
    let transport = StubHTTPTransport([
      .json(body: page1),
      .json(body: page2),
      .json(body: euBody),
      .json(body: usBody),
      .json(body: proxyBody),
      .json(statusCode: 401, body: #"{"error":{"code":"invalid_api_key","message":"Bad key"}}"#),
    ])

    let globalEndpoint = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-user"),
      referer: "https://myapp.example.test",
      title: "My App",
      transport: transport,
    )
    let euEndpoint = RemoteEndpoint.openRouter(
      region: .eu,
      authentication: .apiKey("sk-or-eu"),
      transport: transport,
    )
    let usEndpoint = RemoteEndpoint.openRouter(
      region: .us,
      authentication: .apiKey("sk-or-us"),
      transport: transport,
    )
    let proxyURL = try #require(URL(string: "https://proxy.example.test/openrouter/v1?tenant=A%2BB#frag"))
    let proxyEndpoint = try RemoteEndpoint.openRouter(
      baseURL: proxyURL,
      authentication: .apiKey("sk-or-proxy"),
      transport: transport,
    )

    let globalUserModels = try await globalEndpoint.listUserModels(retryPolicy: .disabled)
    #expect(globalUserModels.map(\.id) == ["anthropic/claude-sonnet-4", "openai/gpt-5.2"])
    #expect(globalUserModels[0].contextWindow == 200_000)
    #expect(globalUserModels[0].supportsToolCalling == true)
    #expect(globalUserModels[0].supportsReasoning == true)
    #expect(globalUserModels[1].supportsStructuredOutput == true)

    let euUserModels = try await euEndpoint.listUserModels(retryPolicy: .disabled)
    #expect(euUserModels.map(\.id) == ["mistralai/mistral-large"])

    let usUserModels = try await usEndpoint.listUserModels(retryPolicy: .disabled)
    #expect(usUserModels.map(\.id) == ["meta-llama/llama-4-maverick"])

    let proxyUserModels = try await proxyEndpoint.listUserModels(retryPolicy: .disabled)
    #expect(proxyUserModels.map(\.id) == ["google/gemini-2.5-flash"])

    await #expect {
      _ = try await globalEndpoint.listUserModels(retryPolicy: .disabled)
    } throws: { error in
      guard case RemoteModelError.unauthorized(let status, let code, _) = error else { return false }
      return status == 401 && code == "invalid_api_key"
    }

    let requests = transport.recordedRequests
    #expect(requests.count == 6)
    #expect(requests[0].method == "GET")
    #expect(requests[0].url.absoluteString == "https://openrouter.ai/api/v1/models/user")
    #expect(requests[0].body == nil)
    #expect(requests[0].headers["Authorization"] == "Bearer sk-or-user")
    #expect(requests[0].headers["HTTP-Referer"] == "https://myapp.example.test")
    #expect(requests[0].headers["X-OpenRouter-Title"] == "My App")
    #expect(requests[1].url.absoluteString == "https://openrouter.ai/api/v1/models/user?page=2")
    #expect(requests[2].url.absoluteString == "https://eu.openrouter.ai/api/v1/models/user")
    #expect(requests[3].url.absoluteString == "https://us.openrouter.ai/api/v1/models/user")
    #expect(requests[4].url.absoluteString == "https://proxy.example.test/openrouter/v1/models/user?tenant=A%2BB")

    // Conflicting attribution headers fail before credential resolution on listUserModels().
    let authCalls = Mutex<Int>(0)
    let conflictEndpoint = RemoteEndpoint.openRouter(
      authentication: .apiKey {
        authCalls.withLock { $0 += 1 }
        return "unused"
      },
      referer: "https://myapp.example.test",
      extraHeaders: ["HTTP-Referer": "https://other.example.test"],
      transport: transport,
    )
    await #expect {
      _ = try await conflictEndpoint.listUserModels(retryPolicy: .disabled)
    } throws: { error in
      guard case RemoteModelError.invalidConfiguration = error else { return false }
      return true
    }
    #expect(authCalls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.count == 6)
  }
}
