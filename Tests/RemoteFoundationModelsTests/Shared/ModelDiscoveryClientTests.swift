import Foundation
import Synchronization
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

@Suite("ModelDiscoveryClient and DiscoveredModel")
struct ModelDiscoveryClientTests {
  @Test("Normalizes OpenAI-compatible /models URLs without duplicating version segments")
  func openAISmartURLNormalization() throws {
    let cases: [(String, String)] = [
      ("https://api.openai.com", "https://api.openai.com/v1/models"),
      ("https://api.openai.com/", "https://api.openai.com/v1/models"),
      ("https://api.openai.com/v1", "https://api.openai.com/v1/models"),
      ("https://api.openai.com/v1/", "https://api.openai.com/v1/models"),
      ("https://api.openai.com/v1/chat/completions", "https://api.openai.com/v1/models"),
      ("https://api.openai.com/v1/responses", "https://api.openai.com/v1/models"),
      ("https://ark.cn-beijing.volces.com/api/v3", "https://ark.cn-beijing.volces.com/api/v3/models"),
      ("https://open.bigmodel.cn/api/paas/v4", "https://open.bigmodel.cn/api/paas/v4/models"),
      (
        "https://dashscope.aliyuncs.com/compatible-mode/v1", "https://dashscope.aliyuncs.com/compatible-mode/v1/models",
      ),
      ("https://proxy.example.com/openai", "https://proxy.example.com/openai/models"),
      ("https://gateway.example.com/custom-root", "https://gateway.example.com/custom-root/v1/models"),
    ]

    for (input, expected) in cases {
      let resolved = ModelDiscoveryClient.resolveOpenAIModelsURL(from: try #require(URL(string: input)))
      #expect(resolved.absoluteString == expected)
    }
  }

  @Test("OpenAI discovery URL accepts dotted versions, preserves query & explicit /models, and strips fragments")
  func openAIURLNormalizationEdgeCases() throws {
    let cases: [(String, String)] = [
      // Dotted & suffixed strict version segments do not duplicate /v1
      ("https://api.example.com/v1.0", "https://api.example.com/v1.0/models"),
      ("https://api.example.com/v2.1beta", "https://api.example.com/v2.1beta/models"),
      ("https://api.example.com/V1.0/", "https://api.example.com/V1.0/models"),
      // Malformed version segments are rejected and fall back to appending /v1/models
      ("https://api.example.com/v.", "https://api.example.com/v./v1/models"),
      ("https://api.example.com/v1.", "https://api.example.com/v1./v1/models"),
      ("https://api.example.com/v.1", "https://api.example.com/v.1/v1/models"),
      ("https://api.example.com/v", "https://api.example.com/v/v1/models"),
      ("https://api.example.com/vbeta", "https://api.example.com/vbeta/v1/models"),
      // Preserves query parameters (e.g. Azure api-version) while stripping fragments
      (
        "https://my-resource.openai.azure.com/openai?api-version=2024-10-21#docs",
        "https://my-resource.openai.azure.com/openai/models?api-version=2024-10-21",
      ),
      (
        "https://api.openai.com/v1/chat/completions?api-version=2024-10-21#frag",
        "https://api.openai.com/v1/models?api-version=2024-10-21",
      ),
      ("https://api.openai.com/v1#section", "https://api.openai.com/v1/models"),
      // Protects explicit /models suffix on non-/v1 gateways
      ("https://gateway.example.com/custom-gateway/models", "https://gateway.example.com/custom-gateway/models"),
      (
        "https://gateway.example.com/custom-gateway/models/?api-version=2024-10-21#top",
        "https://gateway.example.com/custom-gateway/models?api-version=2024-10-21",
      ),
      ("https://gateway.example.com/models", "https://gateway.example.com/models"),
      // Loop-strips stacked OpenAI suffixes when not already ending in /models
      ("https://api.openai.com/v1/models/chat/completions", "https://api.openai.com/v1/models"),
      ("https://api.openai.com/v1/chat/completions/responses", "https://api.openai.com/v1/models"),
      // Non-HTTP(S) or hostless URLs fall back unchanged
      ("ftp://api.openai.com", "ftp://api.openai.com"),
      ("https://", "https://"),
    ]

    for (input, expected) in cases {
      let resolved = ModelDiscoveryClient.resolveOpenAIModelsURL(from: try #require(URL(string: input)))
      #expect(resolved.absoluteString == expected)
    }
  }

  @Test("Gemini discovery URL deduplicates custom stages, trims apiVersion whitespace, and rejects malformed versions")
  func geminiURLNormalizationEdgeCases() throws {
    let cases: [(base: String, apiVersion: GeminiAPIVersion, pageToken: String?, expected: String)] = [
      // Custom stage deduplication (case-insensitive)
      (
        "https://proxy.example.com/custom-stage",
        .custom("custom-stage"),
        nil,
        "https://proxy.example.com/custom-stage/models?pageSize=1000",
      ),
      (
        "https://proxy.example.com/Custom-Stage/models/",
        .custom("custom-stage"),
        nil,
        "https://proxy.example.com/Custom-Stage/models?pageSize=1000",
      ),
      // apiVersion trimming of /, spaces, \t, \r, \n and fallback to v1beta
      (
        "https://generativelanguage.googleapis.com",
        .custom(" \t/v1alpha/\r\n "),
        nil,
        "https://generativelanguage.googleapis.com/v1alpha/models?pageSize=1000",
      ),
      (
        "https://generativelanguage.googleapis.com",
        .custom(" / \t\r\n "),
        nil,
        "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000",
      ),
      // Strict version segments accepted vs malformed version segments rejected
      (
        "https://generativelanguage.googleapis.com/v1.0",
        .v1beta,
        nil,
        "https://generativelanguage.googleapis.com/v1.0/models?pageSize=1000",
      ),
      (
        "https://generativelanguage.googleapis.com/v2.1beta",
        .v1beta,
        nil,
        "https://generativelanguage.googleapis.com/v2.1beta/models?pageSize=1000",
      ),
      (
        "https://generativelanguage.googleapis.com/v1.",
        .v1beta,
        nil,
        "https://generativelanguage.googleapis.com/v1./v1beta/models?pageSize=1000",
      ),
      (
        "https://generativelanguage.googleapis.com/v.",
        .v1beta,
        nil,
        "https://generativelanguage.googleapis.com/v./v1beta/models?pageSize=1000",
      ),
      (
        "https://generativelanguage.googleapis.com/v.1",
        .v1beta,
        nil,
        "https://generativelanguage.googleapis.com/v.1/v1beta/models?pageSize=1000",
      ),
      (
        "https://generativelanguage.googleapis.com/v",
        .v1beta,
        nil,
        "https://generativelanguage.googleapis.com/v/v1beta/models?pageSize=1000",
      ),
      (
        "https://generativelanguage.googleapis.com/vbeta",
        .v1beta,
        nil,
        "https://generativelanguage.googleapis.com/vbeta/v1beta/models?pageSize=1000",
      ),
      // Strips fragment & prior query, ignores blank pageToken, and trims non-empty pageToken
      (
        "https://generativelanguage.googleapis.com/v1beta/openai/interactions?foo=bar#frag",
        .v1beta,
        " \t\n ",
        "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000",
      ),
      (
        "https://generativelanguage.googleapis.com/v1beta?foo=bar#frag",
        .v1beta,
        " page-2-token \n",
        "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000&pageToken=page-2-token",
      ),
      // Invalid URL falls back unchanged
      (
        "ftp://generativelanguage.googleapis.com",
        .v1beta,
        nil,
        "ftp://generativelanguage.googleapis.com",
      ),
    ]

    for testCase in cases {
      let resolved = ModelDiscoveryClient.resolveGeminiModelsURL(
        from: try #require(URL(string: testCase.base)),
        apiVersion: testCase.apiVersion,
        pageToken: testCase.pageToken,
      )
      #expect(resolved.absoluteString == testCase.expected)
    }
  }

  @Test("Decodes lenient multi-envelope payloads with tri-state Bool? capabilities, deprecation, and rawMetadata")
  func decodesLenientMultiEnvelopePayloads() async throws {
    let transport = StubHTTPTransport([
      // 1. OpenAI/DeepSeek/OpenRouter style data[] (with omitted created, rich capabilities, non-chat model)
      .json(
        body: #"""
          {
            "data": [
              {
                "id": "deepseek-chat",
                "owned_by": "deepseek",
                "context_window": 65536
              },
              {
                "id": "openrouter/vision-pro",
                "name": "Vision Pro",
                "owned_by": "openrouter",
                "context_length": 128000,
                "top_provider": { "max_completion_tokens": 8192 },
                "architecture": { "input_modalities": ["text", "image"] },
                "supported_parameters": ["tools", "structured_outputs", "reasoning"],
                "expiration_date": "2027-06-01"
              },
              {
                "id": "text-embedding-3-large",
                "created": 1705953180.5,
                "owned_by": "openai"
              }
            ]
          }
          """#),
      // 2. Zhipu Responses models[].slug envelope
      .json(
        body: #"""
          {
            "models": [
              {
                "slug": "glm-5-vision",
                "display_name": "GLM-5 Vision",
                "context_window": 131072,
                "input_modalities": ["text", "image"]
              }
            ]
          }
          """#),
      // 3. DashScope native output.models[] envelope
      .json(
        body: #"""
          {
            "output": {
              "models": [
                {
                  "model": "qwen3-vl-plus",
                  "name": "Qwen3 VL Plus",
                  "provider": "alibaba",
                  "capabilities": ["TG", "VU", "Reasoning"],
                  "features": ["function-calling", "structured-outputs"],
                  "model_info": { "context_window": 131072, "max_output_tokens": 8192 }
                }
              ]
            }
          }
          """#),
      // 4. Bare JSON array
      .json(body: #"[{"id":"local-llama-3","owned_by":"ollama"}]"#),
    ])

    let client = ModelDiscoveryClient(transport: transport, retryPolicy: .disabled)
    let baseURL = try #require(URL(string: "https://api.example.com/v1"))

    // 1. data[]
    let batch1 = try await client.listModels(
      baseURL: baseURL,
      protocol: .openAICompatible,
      authentication: .apiKey("sk-test"),
    )
    #expect(batch1.count == 3)
    // Missing capability metadata MUST remain nil (never fake false)
    let deepseek = batch1[0]
    #expect(deepseek.id == "deepseek-chat")
    #expect(deepseek.contextWindow == 65_536)
    #expect(deepseek.supportsVision == nil)
    #expect(deepseek.supportsToolCalling == nil)
    #expect(deepseek.supportsStructuredOutput == nil)
    #expect(deepseek.supportsReasoning == nil)
    #expect(deepseek.isLikelyChatModel == true)
    #expect(deepseek.rawMetadata?["owned_by"] == .string("deepseek"))

    // Rich metadata extracted accurately
    let vision = batch1[1]
    #expect(vision.displayName == "Vision Pro")
    #expect(vision.contextWindow == 128_000)
    #expect(vision.maxOutputTokens == 8192)
    #expect(vision.supportsVision == true)
    #expect(vision.supportsToolCalling == true)
    #expect(vision.supportsStructuredOutput == true)
    #expect(vision.supportsReasoning == true)
    if case .deprecated(let date) = vision.lifecycleStatus {
      #expect(date != nil)
    } else {
      Issue.record("Expected deprecated lifecycleStatus, got \(vision.lifecycleStatus)")
    }

    // Non-chat model is retained (non-destructive) with isLikelyChatModel == false
    let embedding = batch1[2]
    #expect(embedding.id == "text-embedding-3-large")
    #expect(embedding.isLikelyChatModel == false)

    // 2. models[].slug
    let batch2 = try await client.listModels(
      baseURL: baseURL,
      protocol: .openAICompatible,
      authentication: .apiKey("sk-test"),
    )
    #expect(batch2.count == 1)
    #expect(batch2[0].id == "glm-5-vision")
    #expect(batch2[0].displayName == "GLM-5 Vision")
    #expect(batch2[0].supportsVision == true)

    // 3. output.models[]
    let batch3 = try await client.listModels(
      baseURL: baseURL,
      protocol: .openAICompatible,
      authentication: .apiKey("sk-test"),
    )
    #expect(batch3.count == 1)
    #expect(batch3[0].id == "qwen3-vl-plus")
    #expect(batch3[0].supportsVision == true)
    #expect(batch3[0].supportsReasoning == true)
    #expect(batch3[0].supportsToolCalling == true)
    #expect(batch3[0].supportsStructuredOutput == true)
    #expect(batch3[0].maxOutputTokens == 8192)

    // 4. Bare array
    let batch4 = try await client.listModels(
      baseURL: baseURL,
      protocol: .openAICompatible,
      authentication: .none,
    )
    #expect(batch4.count == 1)
    #expect(batch4[0].id == "local-llama-3")
  }

  @Test("Paginates OpenAI cursor responses using has_more and last_id")
  func paginatesOpenAICursor() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"m-1"},{"id":"m-2"}],"has_more":true,"last_id":"m-2"}"#),
      .json(body: #"{"data":[{"id":"m-2"},{"id":"m-3"}],"has_more":false}"#),
    ])

    let client = ModelDiscoveryClient(transport: transport, retryPolicy: .disabled)
    let models = try await client.listModels(
      baseURL: try #require(URL(string: "https://api.example.com/v1")),
      protocol: .openAICompatible,
      authentication: .apiKey("sk-cursor"),
    )

    #expect(models.map(\.id) == ["m-1", "m-2", "m-3"])
    #expect(transport.recordedRequests.count == 2)
    #expect(transport.recordedRequests[1].url.query?.contains("after_id=m-2") == true)
  }

  @Test(
    "Discovers Google Gemini native models with pageSize=1000, x-goog-api-key, nextPageToken, and models/ stripping")
  func discoversGeminiNativeModels() async throws {
    let transport = StubHTTPTransport([
      .json(
        body: #"""
          {
            "models": [
              {
                "name": "models/gemini-4-hydrogen",
                "baseModelId": "gemini-4-hydrogen",
                "displayName": "Gemini 4 Hydrogen",
                "inputTokenLimit": 1048576,
                "outputTokenLimit": 65536,
                "thinking": true,
                "supportedGenerationMethods": ["generateContent", "countTokens"]
              },
              {
                "name": "models/gemini-3-pro-001",
                "baseModelId": "gemini-3-pro",
                "displayName": "Gemini 3 Pro Pinned",
                "inputTokenLimit": 1048576,
                "outputTokenLimit": 65536,
                "supportedGenerationMethods": ["generateContent"]
              }
            ],
            "nextPageToken": "page-2-token"
          }
          """#),
      .json(
        body: #"""
          {
            "models": [
              {
                "name": "models/text-embedding-004",
                "displayName": "Embedding 004",
                "supportedGenerationMethods": ["embedContent"]
              },
              {
                "name": "models/gemini-2.5-flash-tts",
                "displayName": "Gemini TTS",
                "supportedGenerationMethods": ["generateContent"]
              }
            ]
          }
          """#),
    ])

    let observedSnapshots = Mutex<[OutboundRequestSnapshot]>([])
    let client = ModelDiscoveryClient(
      transport: transport,
      retryPolicy: .disabled,
      outboundRequestObserver: { snapshot in
        observedSnapshots.withLock { $0.append(snapshot) }
      },
    )

    // Even if caller passes /v1beta/openai, Gemini native strips /openai cleanly.
    let models = try await client.listModels(
      baseURL: try #require(URL(string: "https://generativelanguage.googleapis.com/v1beta/openai")),
      protocol: .geminiNative(apiVersion: .v1beta),
      authentication: .apiKey("AIza-secret-key"),
    )

    #expect(
      models.map(\.id) == [
        "gemini-4-hydrogen",
        "gemini-3-pro-001",
        "text-embedding-004",
        "gemini-2.5-flash-tts",
      ])
    #expect(models[0].displayName == "Gemini 4 Hydrogen")
    #expect(models[0].contextWindow == 1_048_576)
    #expect(models[0].maxOutputTokens == 65_536)
    #expect(models[0].supportsReasoning == true)
    #expect(models[0].supportsVision == nil)  // Never fabricate false when absent
    #expect(models[0].isLikelyChatModel == true)

    #expect(models[1].id == "gemini-3-pro-001")  // Preserved pinned suffix from `name`, not truncated baseModelId
    #expect(models[2].isLikelyChatModel == false)  // embedContent only
    #expect(models[3].isLikelyChatModel == false)  // -tts denylist (still returned!)

    // Verify wire request headers & URL query params
    let reqs = transport.recordedRequests
    #expect(reqs.count == 2)
    #expect(reqs[0].url.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000")
    #expect(reqs[0].headers["x-goog-api-key"] == "AIza-secret-key")
    #expect(reqs[0].headers["Authorization"] == nil)
    #expect(reqs[0].url.absoluteString.contains("key=") == false)
    #expect(reqs[1].url.query?.contains("pageSize=1000") == true)
    #expect(reqs[1].url.query?.contains("pageToken=page-2-token") == true)

    // Verify outbound observer stripped x-goog-api-key
    let snapshots = observedSnapshots.withLock { $0 }
    #expect(snapshots.count == 2)
    #expect(snapshots[0].headers["x-goog-api-key"] == nil)
  }

  @Test("Supports custom endpoint override and retries transient 503 while failing fast on 402 quotaExceeded")
  func customEndpointAndErrorHandling() async throws {
    let transport = StubHTTPTransport([
      .json(statusCode: 503, body: #"{"error":{"message":"Temporarily overloaded"}}"#),
      .json(statusCode: 200, body: #"{"custom":[{"code":"vendor-model-1"}]}"#),
      .json(statusCode: 402, body: #"{"error":{"code":"resource_exhausted","message":"Billing required"}}"#),
    ])

    let client = ModelDiscoveryClient(
      transport: transport,
      retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: .milliseconds(1), jitterFactor: 0),
    )

    let customEndpoint = ModelDiscoveryCustomEndpoint(
      requestURL: try #require(URL(string: "https://vendor.example.com/api/v1/models?page_no=1")),
      extraHeaders: ["X-Vendor-Flag": "1"],
      authStyle: .bearer,
      responseParser: { data in
        let obj = try JSONObject.parse(data)
        let models = (obj["custom"]?.arrayValue ?? []).compactMap { item -> DiscoveredModel? in
          guard let id = item["code"]?.stringValue else { return nil }
          return DiscoveredModel(id: id, rawMetadata: item.objectValue)
        }
        return ModelDiscoveryPage(models: models)
      },
    )

    let recovered = try await client.listModels(endpoint: customEndpoint, authentication: .apiKey("sk-vendor"))
    #expect(recovered.map(\.id) == ["vendor-model-1"])
    #expect(transport.recordedRequests.count == 2)
    #expect(transport.recordedRequests[0].headers["X-Vendor-Flag"] == "1")

    // 402 quotaExceeded must NOT retry
    do {
      _ = try await client.listModels(endpoint: customEndpoint, authentication: .apiKey("sk-vendor"))
      Issue.record("Expected RemoteModelError.quotaExceeded")
    } catch let error as RemoteModelError {
      #expect(error.isQuotaExhausted == true)
      #expect(error.isRetryable == false)
    }
    #expect(transport.recordedRequests.count == 3)
  }

  @Test("Preserves underlying URLError and custom transport errors when retries are exhausted")
  func preservesUnderlyingTransportErrors() async throws {
    struct CustomTransportFailure: Error, Equatable {}

    let offlineTransport = StubHTTPTransport([
      .error(URLError(.notConnectedToInternet)),
      .error(URLError(.notConnectedToInternet)),
    ])
    let client = ModelDiscoveryClient(
      transport: offlineTransport,
      retryPolicy: RetryPolicy(maxRetries: 1, initialDelay: .milliseconds(1), jitterFactor: 0),
    )

    do {
      _ = try await client.listModels(
        baseURL: try #require(URL(string: "https://api.openai.com")),
        protocol: .openAICompatible,
        authentication: .apiKey("sk-test"),
      )
      Issue.record("Expected URLError.notConnectedToInternet")
    } catch let urlError as URLError {
      #expect(urlError.code == .notConnectedToInternet)
    }
    #expect(offlineTransport.recordedRequests.count == 2)

    let customTransport = StubHTTPTransport([
      .error(CustomTransportFailure())
    ])
    let noRetryClient = ModelDiscoveryClient(transport: customTransport, retryPolicy: .disabled)
    do {
      _ = try await noRetryClient.listModels(
        baseURL: try #require(URL(string: "https://api.openai.com")),
        protocol: .openAICompatible,
        authentication: .apiKey("sk-test"),
      )
      Issue.record("Expected CustomTransportFailure")
    } catch is CustomTransportFailure {
      // expected
    }
  }

  @Test("Merges headers case-insensitively with auth precedence, single Accept default, and conflict rejection")
  func mergesHeadersCaseInsensitively() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"m1"}]}"#),
      .json(body: #"{"models":[{"name":"models/g1"}]}"#),
    ])
    let observed = Mutex<[OutboundRequestSnapshot]>([])
    let client = ModelDiscoveryClient(
      transport: transport,
      retryPolicy: .disabled,
      outboundRequestObserver: { snap in
        observed.withLock { $0.append(snap) }
      },
    )

    // 1. Stale differently-cased credential header and lowercase accept in extraHeaders
    _ = try await client.listModels(
      baseURL: try #require(URL(string: "https://api.example.com/v1")),
      protocol: .openAICompatible,
      authentication: .apiKey("sk-fresh"),
      extraHeaders: [
        "authorization": "Bearer sk-stale",
        "accept": "application/vnd.custom+json",
        "X-Trace": "same",
        "x-trace": "same",
      ],
    )

    // 2. Gemini native stale differently-cased x-goog-api-key overridden by resolved auth
    _ = try await client.listModels(
      baseURL: try #require(URL(string: "https://generativelanguage.googleapis.com")),
      protocol: .geminiNative(),
      authentication: .apiKey("AIza-fresh"),
      extraHeaders: ["X-Goog-Api-Key": "AIza-stale"],
    )

    let reqs = transport.recordedRequests
    #expect(reqs.count == 2)

    let req1AuthEntries = reqs[0].headers.filter { $0.key.lowercased() == "authorization" }
    #expect(req1AuthEntries.count == 1)
    #expect(reqs[0].headers["Authorization"] == "Bearer sk-fresh")
    #expect(reqs[0].headers["authorization"] == nil)

    let req1AcceptEntries = reqs[0].headers.filter { $0.key.lowercased() == "accept" }
    #expect(req1AcceptEntries.count == 1)
    #expect(reqs[0].headers["accept"] == "application/vnd.custom+json")
    #expect(reqs[0].headers["Accept"] == nil)

    let req1TraceEntries = reqs[0].headers.filter { $0.key.lowercased() == "x-trace" }
    #expect(req1TraceEntries.count == 1)
    #expect(req1TraceEntries.values.first == "same")

    let req2AuthEntries = reqs[1].headers.filter { $0.key.lowercased() == "x-goog-api-key" }
    #expect(req2AuthEntries.count == 1)
    #expect(reqs[1].headers["x-goog-api-key"] == "AIza-fresh")
    #expect(reqs[1].headers["X-Goog-Api-Key"] == nil)
    #expect(reqs[1].headers["Accept"] == "application/json")

    let snapshots = observed.withLock { $0 }
    #expect(snapshots.count == 2)
    #expect(snapshots[0].headers.keys.allSatisfy { $0.lowercased() != "authorization" })
    #expect(snapshots[1].headers.keys.allSatisfy { $0.lowercased() != "x-goog-api-key" })

    // 3. Ambiguous differing values for the same lowercased header name in extraHeaders fail before any HTTP call.
    let conflictTransport = StubHTTPTransport()
    let conflictClient = ModelDiscoveryClient(transport: conflictTransport, retryPolicy: .disabled)
    do {
      _ = try await conflictClient.listModels(
        baseURL: try #require(URL(string: "https://api.example.com/v1")),
        protocol: .openAICompatible,
        authentication: .apiKey("sk-fresh"),
        extraHeaders: ["X-Tenant": "acme", "x-tenant": "globex"],
      )
      Issue.record("Expected RemoteModelError.incompatibleEndpoint for conflicting extraHeaders")
    } catch let error as RemoteModelError {
      if case .incompatibleEndpoint = error {
        // expected
      } else {
        Issue.record("Expected incompatibleEndpoint, got \(error)")
      }
    }
    #expect(conflictTransport.recordedRequests.isEmpty)
  }

  @Test("Decodes HTTP 200 JSON error envelopes in model discovery while honoring retry headers and ignoring null error")
  func decodesHTTP200ErrorEnvelopes() async throws {
    let baseURL = try #require(URL(string: "https://api.example.com/v1"))

    // 1. HTTP 200 `{"error": ...}` with `x-should-retry: false` fails immediately instead of returning [].
    let noRetryTransport = StubHTTPTransport([
      .json(
        statusCode: 200,
        headers: ["x-should-retry": "false"],
        body: #"{"error":{"code":"overloaded","message":"Discovery busy"}}"#,
      ),
      .json(statusCode: 200, body: #"{"data":[{"id":"m1"}]}"#),
    ])
    let noRetryClient = ModelDiscoveryClient(
      transport: noRetryTransport,
      retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: .zero, maxDelay: .zero, jitterFactor: 0),
    )
    do {
      _ = try await noRetryClient.listModels(
        baseURL: baseURL,
        protocol: .openAICompatible,
        authentication: .apiKey("sk-test"),
      )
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

    // 2. Retryable HTTP 200 `{"error": ...}` retries and recovers, and `"error": null` is accepted.
    let retryTransport = StubHTTPTransport([
      .json(statusCode: 200, body: #"{"error":{"code":"overloaded","message":"Try again"}}"#),
      .json(statusCode: 200, body: #"{"data":[{"id":"recovered-model"}],"error":null}"#),
    ])
    let retryClient = ModelDiscoveryClient(
      transport: retryTransport,
      retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: .zero, maxDelay: .zero, jitterFactor: 0),
    )
    let models = try await retryClient.listModels(
      baseURL: baseURL,
      protocol: .openAICompatible,
      authentication: .apiKey("sk-test"),
    )
    #expect(models.map(\.id) == ["recovered-model"])
    #expect(retryTransport.recordedRequests.count == 2)
  }
}
