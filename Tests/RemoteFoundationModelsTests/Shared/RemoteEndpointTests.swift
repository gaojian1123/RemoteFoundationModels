import Foundation
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

@Suite("RemoteEndpoint and DiscoveredModel")
struct RemoteEndpointTests {
  private func discoveryURL(_ base: String, for dialect: ModelDiscoveryProtocol) async throws -> URL {
    let transport = StubHTTPTransport([.json(body: #"{"data":[]}"#)])
    let endpoint = RemoteEndpoint(
      baseURL: try #require(URL(string: base)), authentication: .none, transport: transport,
    )
    _ = try await endpoint.listModels(for: dialect)
    return try #require(transport.recordedRequests.first?.url)
  }

  @Test("Normalizes OpenAI-compatible /models URLs without duplicating version segments")
  func openAISmartURLNormalization() async throws {
    let cases: [(String, String)] = [
      ("https://api.openai.com", "https://api.openai.com/v1/models"),
      ("https://api.openai.com/", "https://api.openai.com/v1/models"),
      ("https://api.openai.com/v1", "https://api.openai.com/v1/models"),
      ("https://api.openai.com/v1/", "https://api.openai.com/v1/models"),
      ("https://api.openai.com/v1/chat/completions", "https://api.openai.com/v1/models"),
      ("https://api.openai.com/v1/responses", "https://api.openai.com/v1/models"),
      ("https://example.test/%76%31", "https://example.test/v1/models"),
      ("https://example.test/acme%2Feast/v1/%72esponses", "https://example.test/acme%2Feast/v1/models"),
      ("https://ark.cn-beijing.volces.com/api/v3", "https://ark.cn-beijing.volces.com/api/v3/models"),
      ("https://open.bigmodel.cn/api/paas/v4", "https://open.bigmodel.cn/api/paas/v4/models"),
      (
        "https://dashscope.aliyuncs.com/compatible-mode/v1", "https://dashscope.aliyuncs.com/compatible-mode/v1/models",
      ),
      ("https://proxy.example.com/openai", "https://proxy.example.com/openai/models"),
      ("https://gateway.example.com/custom-root", "https://gateway.example.com/custom-root/v1/models"),
    ]

    for (input, expected) in cases {
      let resolved = try await discoveryURL(input, for: .openAICompatible)
      #expect(resolved.absoluteString == expected)
    }
  }

  @Test("OpenAI discovery URL accepts dotted versions, preserves query & explicit /models, and strips fragments")
  func openAIURLNormalizationEdgeCases() async throws {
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
    ]

    for (input, expected) in cases {
      let resolved = try await discoveryURL(input, for: .openAICompatible)
      #expect(resolved.absoluteString == expected)
    }
  }

  @Test("Gemini discovery URL deduplicates custom stages, trims apiVersion whitespace, and rejects malformed versions")
  func geminiURLNormalizationEdgeCases() async throws {
    let cases: [(base: String, apiVersion: GeminiAPIVersion, pageToken: String?, expected: String)] = [
      (
        "https://example.test/%76%31%2E0/%69nteractions", .v1beta, nil,
        "https://example.test/v1.0/models?pageSize=1000",
      ),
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
      // Keep routing values, replace pagination fields, and strip the fragment.
      (
        "https://generativelanguage.googleapis.com/v1beta/openai/interactions?foo=bar&pageSize=3&pageToken=stale#frag",
        .v1beta,
        " \t\n ",
        "https://generativelanguage.googleapis.com/v1beta/models?foo=bar&pageSize=1000",
      ),
      (
        "https://generativelanguage.googleapis.com/v1beta?foo=bar#frag",
        .v1beta,
        " page-2-token \n",
        "https://generativelanguage.googleapis.com/v1beta/models?foo=bar&pageSize=1000&pageToken=page-2-token",
      ),
    ]

    for testCase in cases {
      let token = try JSONEncoder().encode(["nextPageToken": testCase.pageToken])
      let transport = StubHTTPTransport([
        .json(body: String(decoding: token, as: UTF8.self)), .json(body: #"{"models":[]}"#),
      ])
      let endpoint = RemoteEndpoint(
        baseURL: try #require(URL(string: testCase.base)), authentication: .none, transport: transport,
      )
      _ = try await endpoint.listModels(for: .geminiNative(apiVersion: testCase.apiVersion))
      let resolved = try #require(transport.recordedRequests.last?.url)
      #expect(resolved.absoluteString == testCase.expected)
    }
  }

  @Test("Rejects invalid discovery destinations before sending credentials")
  func invalidDestination() async throws {
    let transport = StubHTTPTransport()
    for base in ["ftp://api.example.com", "https://"] {
      let endpoint = RemoteEndpoint(
        baseURL: try #require(URL(string: base)), authentication: .apiKey("test"), transport: transport,
      )
      do {
        _ = try await endpoint.listModels(for: .openAICompatible)
        Issue.record("Expected an invalid endpoint")
      } catch let error as RemoteModelError {
        guard case .incompatibleEndpoint = error else { throw error }
      }
    }
    #expect(transport.recordedRequests.isEmpty)
  }

  @Test("Keeps missing capabilities unknown and reads typed facts from multiple envelopes")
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

    let baseURL = try #require(URL(string: "https://api.example.com/v1"))
    let endpoint = RemoteEndpoint(baseURL: baseURL, authentication: .apiKey("sk-test"), transport: transport)

    // 1. data[]
    let batch1 = try await endpoint.listModels(for: .openAICompatible, retryPolicy: .disabled)
    #expect(batch1.count == 3)
    // Missing capability metadata MUST remain nil (never fake false)
    let deepseek = batch1[0]
    #expect(deepseek.id == "deepseek-chat")
    #expect(deepseek.contextWindow == 65_536)
    #expect(deepseek.supportsVision == nil)
    #expect(deepseek.supportsToolCalling == nil)
    #expect(deepseek.supportsStructuredOutput == nil)
    #expect(deepseek.supportsReasoning == nil)
    #expect(deepseek.ownedBy == "deepseek")

    // Rich metadata extracted accurately
    let vision = batch1[1]
    #expect(vision.displayName == "Vision Pro")
    #expect(vision.contextWindow == 128_000)
    #expect(vision.maxOutputTokens == 8192)
    #expect(vision.supportsVision == true)
    #expect(vision.supportsToolCalling == true)
    #expect(vision.supportsStructuredOutput == true)
    #expect(vision.supportsReasoning == true)
    // No name-based filtering.
    let embedding = batch1[2]
    #expect(embedding.id == "text-embedding-3-large")

    // 2. models[].slug
    let batch2 = try await endpoint.listModels(for: .openAICompatible)
    #expect(batch2.count == 1)
    #expect(batch2[0].id == "glm-5-vision")
    #expect(batch2[0].displayName == "GLM-5 Vision")
    #expect(batch2[0].supportsVision == true)

    // 3. output.models[]
    let batch3 = try await endpoint.listModels(for: .openAICompatible)
    #expect(batch3.count == 1)
    #expect(batch3[0].id == "qwen3-vl-plus")
    #expect(batch3[0].supportsVision == true)
    #expect(batch3[0].supportsReasoning == true)
    #expect(batch3[0].supportsToolCalling == true)
    #expect(batch3[0].supportsStructuredOutput == true)
    #expect(batch3[0].maxOutputTokens == 8192)

    // 4. Bare array
    let batch4 = try await endpoint.listModels(for: .openAICompatible)
    #expect(batch4.count == 1)
    #expect(batch4[0].id == "local-llama-3")
  }

  @Test("Only native Gemini resource names lose the models/ prefix")
  func protocolSpecificIdentifiers() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"models/abc"},{"id":"abc"},{"name":"models/xyz"}]}"#),
      .json(body: #"{"models":[{"name":"models/abc","id":null},{"name":"models/xyz"}]}"#),
    ])
    let endpoint = RemoteEndpoint(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .none, transport: transport)
    let openAI = try await endpoint.listModels(for: .openAICompatible)
    #expect(openAI.map(\.id) == ["models/abc", "abc", "models/xyz"])
    let gemini = try await endpoint.listModels(for: .geminiNative())
    #expect(gemini.map(\.id) == ["abc", "xyz"])
    #expect(gemini.first?.displayName == nil)
  }

  @Test(
    "Null model identifiers cannot mask an error-only catalog page",
    arguments: [
      #"[{"id":null,"slug":null,"model":null,"name":null,"error":{"code":"overloaded","message":"Busy"}}]"#,
      #"{"data":[{"id":null,"error":{"code":"overloaded","message":"Busy"}}]}"#,
      #"{"data":[{"id":null,"code":503,"message":"Busy"}]}"#,
      #"{"output":{"models":[{"name":null,"error":{"code":"overloaded","message":"Busy"}}]}}"#,
    ],
  )
  func nullIdentifierError(_ payload: String) async throws {
    let transport = StubHTTPTransport([.json(body: payload)])
    let endpoint = RemoteEndpoint(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .none, transport: transport)
    do {
      _ = try await endpoint.listModels(for: .openAICompatible, retryPolicy: .disabled)
      Issue.record("Expected the catalog error, not an empty result")
    } catch let error as RemoteModelError {
      #expect(error.statusCode == 503)
      #expect(error.providerCode == "overloaded" || error.providerCode == "503")
    }
  }

  @Test("Relative catalog links use the current page; network-path links to other origins stop pagination")
  func relativePageLinks() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"one"}],"links":{"next":"?page=2"}}"#),
      .json(body: #"{"data":[{"id":"two"}],"links":{"next":"//other.example/models"}}"#),
    ])
    let endpoint = RemoteEndpoint(
      baseURL: try #require(URL(string: "https://example.test/v1?tenant=A%2BB")),
      authentication: .none, transport: transport,
    )
    let models = try await endpoint.listModels(for: .openAICompatible, retryPolicy: .disabled)
    #expect(models.map(\.id) == ["one", "two"])
    let location = try #require(transport.recordedRequests.last?.url)
    #expect(location.path == "/v1/models")
    let query = try #require(URLComponents(url: location, resolvingAgainstBaseURL: true)?.queryItems)
    #expect(query.contains(URLQueryItem(name: "page", value: "2")))
    #expect(query.contains(URLQueryItem(name: "tenant", value: "A+B")))
    #expect(location.query(percentEncoded: true)?.contains("tenant=A%2BB") == true)
    #expect(transport.recordedRequests.count == 2)
  }

  @Test("Links on a redirected catalog page resolve against the final same-origin URL")
  func redirectedCatalog() async throws {
    let server = try await LoopbackHTTPServer.start { request, connection in
      switch request.path {
      case "/v1/models":
        try? await connection.sendResponse(
          statusCode: 302, statusText: "Found", headers: [("Location", "/catalog/p1")],
        )
      case "/catalog/p1":
        try? await connection.sendResponse(
          statusCode: 200, body: Data(#"{"data":[{"id":"a"}],"links":{"next":"p2"}}"#.utf8),
        )
      case "/catalog/p2":
        try? await connection.sendResponse(statusCode: 200, body: Data(#"{"data":[{"id":"b"}]}"#.utf8))
      default:
        try? await connection.sendResponse(statusCode: 404)
      }
    }
    defer { server.stop() }
    let endpoint = RemoteEndpoint(baseURL: server.baseURL, authentication: .none)
    let models = try await endpoint.listModels(for: .openAICompatible, retryPolicy: .disabled)
    #expect(models.map(\.id) == ["a", "b"])
  }

  @Test("Gemini pagination preserves encoded route values and escapes a plus in the page token")
  func encodedCatalogRouting() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"models":[],"nextPageToken":"one+two"}"#),
      .json(body: #"{"models":[]}"#),
    ])
    let endpoint = RemoteEndpoint(
      baseURL: try #require(URL(string: "https://example.test?tenant=A%2BB")), authentication: .none,
      transport: transport,
    )
    _ = try await endpoint.listModels(for: .geminiNative())
    #expect(
      transport.recordedRequests.map { $0.url.query(percentEncoded: true) } == [
        "tenant=A%2BB&pageSize=1000", "tenant=A%2BB&pageSize=1000&pageToken=one%2Btwo",
      ])
  }

  @Test("A catalog with failed status is not an empty success")
  func failedCatalogStatus() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"status":"error","code":503,"message":"Busy","data":[]}"#),
      .json(body: #"{"status":"cancelled","models":[]}"#),
    ])
    let endpoint = RemoteEndpoint(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .none, transport: transport)
    do {
      _ = try await endpoint.listModels(for: .openAICompatible, retryPolicy: .disabled)
      Issue.record("Expected catalog failure")
    } catch let error as RemoteModelError {
      #expect(error.statusCode == 503)
    }
    await #expect(throws: CancellationError.self) {
      _ = try await endpoint.listModels(for: .geminiNative(), retryPolicy: .disabled)
    }
  }

  @Test("Capability hints preserve unknown values and honor explicit support over unrelated parameters")
  func capabilityEvidence() async throws {
    let transport = StubHTTPTransport([
      .json(
        body: #"""
          {"data":[
            {"id":"partial","supported_parameters":["temperature"],"effort":[null]},
            {"id":"explicit","supported_parameters":["temperature"],"features":["function-calling","structured-outputs"]},
            {"id":"off","capabilities":{"tool_calling":false},"supported_parameters":["tools"]},
            {"id":"json","features":{"structured_outputs":{"json_schema":false,"json_object":true}}},
            {"id":"overall","features":{"structured_outputs":{"json_schema":false}},"capabilities":{"structured_output":true}},
            {"id":"unknown","features":{"structured_outputs":{"json_schema":false}}},
            {"id":"neither","features":{"structured_outputs":{"json_schema":false,"json_object":false}}}
          ]}
          """#)
    ])
    let endpoint = RemoteEndpoint(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .none, transport: transport)
    let models = try await endpoint.listModels(for: .openAICompatible)
    #expect(models.map(\.supportsToolCalling) == [nil, true, false, nil, nil, nil, nil])
    #expect(models.map(\.supportsStructuredOutput) == [nil, true, nil, true, true, nil, false])
    #expect(models.first?.supportsReasoning == nil)
  }

  @Test("Paginates OpenAI cursor responses using has_more and last_id")
  func paginatesOpenAICursor() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"m-1"},{"id":"m-2"}],"has_more":true,"last_id":"m-2"}"#),
      .json(body: #"{"data":[{"id":"m-2"},{"id":"m-3"}],"has_more":false}"#),
    ])

    let endpoint = RemoteEndpoint(
      baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey("sk-cursor"), transport: transport,
    )
    let models = try await endpoint.listModels(for: .openAICompatible, retryPolicy: .disabled)

    #expect(models.map(\.id) == ["m-1", "m-2", "m-3"])
    #expect(transport.recordedRequests.count == 2)
    #expect(transport.recordedRequests[1].url.query?.contains("after_id=m-2") == true)
  }

  @Test("Each discovery call has its own budget and never follows an off-origin page")
  func pageBoundaries() async throws {
    let transport = StubHTTPTransport([
      .json(body: #"{"data":[{"id":"one"}],"has_more":true,"last_id":"one"}"#),
      .json(body: #"{"data":[{"id":"two"}],"links":{"next":"https://other.example/models"}}"#),
    ])
    let endpoint = RemoteEndpoint(
      baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey("test"), transport: transport,
    )
    let first = try await endpoint.listModels(for: .openAICompatible, requestTimeout: .seconds(-1), maxPages: 0)
    let next = try await endpoint.listModels(for: .openAICompatible)
    #expect(first.map(\.id) == ["one"])
    #expect(next.map(\.id) == ["two"])
    #expect(transport.recordedRequests.map(\.timeout) == [.zero, .seconds(30)])
    #expect(transport.recordedRequests.allSatisfy { $0.url.host == endpoint.baseURL.host })
  }

  @Test("Discovery handles split UTF-8, escaped Unicode, nulls and oversized numeric fields")
  func typedWireMetadata() async throws {
    let raw =
      #"{"data":[{"id":"模型\uD83D\uDE00","context_window":9.223372036854776e18,"max_output_tokens":1.0,"thinking":false,"capabilities":{"vision":null}}]}"#
    let transport = StubHTTPTransport([.stream(chunks: Fixtures.chunk(Data(raw.utf8), mode: .singleByte))])
    let endpoint = RemoteEndpoint(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .none, transport: transport)
    let models = try await endpoint.listModels(for: .openAICompatible)
    let model = try #require(models.first)
    #expect(model.id == "模型😀")
    #expect(model.contextWindow == nil)
    #expect(model.maxOutputTokens == 1)
    #expect(model.supportsReasoning == false)
    #expect(model.supportsVision == nil)
  }

  @Test(
    "Malformed catalog JSON is reported, not mistaken for an empty directory",
    arguments: [
      "", "{", #"{"data":[],}"#, #"[1, 2,]"#, #"{"a": 1} trailing"#, #"{"a":"\uD83D"}"#, #"{"a":"\uDC00"}"#,
      #"{"a": 01}"#, #"{"a": "unterminated"#, #"{a: 1}"#,
    ],
  )
  func rejectsMalformedJSON(_ raw: String) async throws {
    let endpoint = RemoteEndpoint(
      baseURL: RemoteEndpoint.openAIBaseURL, authentication: .none, transport: StubHTTPTransport([.json(body: raw)]),
    )
    do {
      _ = try await endpoint.listModels(for: .openAICompatible)
      Issue.record("Expected invalid JSON to fail")
    } catch let error as RemoteModelError {
      guard case .incompatibleEndpoint = error else { throw error }
    }
  }

  @Test(
    "Malformed model discovery JSON identifies the syntax error without echoing the response",
    arguments: ["", "\u{FEFF}"],
  )
  func malformedCatalogDiagnostics(bom: String) async throws {
    let prefix = bom + #"{"data":[{"id":"模型","description":"private text","active":"#
    let transport = StubHTTPTransport([.json(body: prefix + "!}]}")])
    let endpoint = RemoteEndpoint(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .none, transport: transport)
    do {
      _ = try await endpoint.listModels(for: .openAICompatible)
      Issue.record("Expected invalid catalog JSON")
    } catch RemoteModelError.incompatibleEndpoint(_, _, let message) {
      #expect(message.contains("byte \(prefix.utf8.count)"))
      #expect(message.contains("!"))
      #expect(!message.contains("private text"))
    }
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

    // Even if caller passes /v1beta/openai, Gemini native strips /openai cleanly.
    let endpoint = RemoteEndpoint(
      baseURL: try #require(URL(string: "https://generativelanguage.googleapis.com/v1beta/openai")),
      authentication: .apiKey("AIza-secret-key"),
      transport: transport,
    )
    let models = try await endpoint.listModels(for: .geminiNative(apiVersion: .v1beta), retryPolicy: .disabled)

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

    #expect(models[1].id == "gemini-3-pro-001")  // Preserved pinned suffix from `name`, not truncated baseModelId

    // Verify wire request headers & URL query params
    let reqs = transport.recordedRequests
    #expect(reqs.count == 2)
    #expect(reqs[0].url.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000")
    #expect(reqs[0].headers["x-goog-api-key"] == "AIza-secret-key")
    #expect(reqs[0].headers["Authorization"] == nil)
    #expect(reqs[0].url.absoluteString.contains("key=") == false)
    #expect(reqs[1].url.query?.contains("pageSize=1000") == true)
    #expect(reqs[1].url.query?.contains("pageToken=page-2-token") == true)

    #expect(reqs[0].sensitiveHeaderNames.contains("x-goog-api-key"))
  }

  @Test("Retries transient 503 while failing fast on 402 quotaExceeded")
  func discoveryErrorHandling() async throws {
    let transport = StubHTTPTransport([
      .json(statusCode: 503, headers: ["Retry-After": "0"], body: #"{"error":{"message":"Temporarily overloaded"}}"#),
      .json(statusCode: 200, body: #"{"data":[{"id":"vendor-model-1"}]}"#),
      .json(statusCode: 402, body: #"{"error":{"code":"resource_exhausted","message":"Billing required"}}"#),
    ])

    let endpoint = RemoteEndpoint(
      baseURL: try #require(URL(string: "https://vendor.example.com/api/v1")),
      authentication: .apiKey("sk-vendor"),
      extraHeaders: ["X-Vendor-Flag": "1"],
      transport: transport,
    )

    let recovered = try await endpoint.listModels(for: .openAICompatible)
    #expect(recovered.map(\.id) == ["vendor-model-1"])
    #expect(transport.recordedRequests.count == 2)
    #expect(transport.recordedRequests[0].headers["X-Vendor-Flag"] == "1")

    // 402 quotaExceeded must NOT retry
    do {
      _ = try await endpoint.listModels(for: .openAICompatible)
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
    let endpoint = RemoteEndpoint(
      baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey("test"), transport: offlineTransport,
    )

    do {
      _ = try await endpoint.listModels(for: .openAICompatible, retryPolicy: .init(maxRetries: 1))
      Issue.record("Expected URLError.notConnectedToInternet")
    } catch let urlError as URLError {
      #expect(urlError.code == .notConnectedToInternet)
    }
    #expect(offlineTransport.recordedRequests.count == 2)

    let customTransport = StubHTTPTransport([
      .error(CustomTransportFailure())
    ])
    let custom = RemoteEndpoint(
      baseURL: RemoteEndpoint.openAIBaseURL, authentication: .none, transport: customTransport,
    )
    do {
      _ = try await custom.listModels(for: .openAICompatible, retryPolicy: .disabled)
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
    // 1. Stale differently-cased credential header and lowercase accept in extraHeaders
    let openAI = RemoteEndpoint(
      baseURL: try #require(URL(string: "https://api.example.com/v1")),
      authentication: .apiKey("sk-fresh"),
      extraHeaders: [
        "authorization": "Bearer sk-stale",
        "accept": "application/vnd.custom+json",
        "X-Trace": "same",
        "x-trace": "same",
      ],
      transport: transport,
    )
    _ = try await openAI.listModels(for: .openAICompatible)

    // 2. Gemini native stale differently-cased x-goog-api-key overridden by resolved auth
    let gemini = RemoteEndpoint(
      baseURL: RemoteEndpoint.geminiBaseURL,
      authentication: .apiKey("AIza-fresh"),
      extraHeaders: ["X-Goog-Api-Key": "AIza-stale"],
      transport: transport,
    )
    _ = try await gemini.listModels(for: .geminiNative())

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

    // 3. Ambiguous differing values for the same lowercased header name in extraHeaders fail before any HTTP call.
    let conflictTransport = StubHTTPTransport()
    let conflict = RemoteEndpoint(
      baseURL: openAI.baseURL, authentication: .apiKey("sk-fresh"),
      extraHeaders: ["X-Tenant": "acme", "x-tenant": "globex"], transport: conflictTransport,
    )
    do {
      _ = try await conflict.listModels(for: .openAICompatible, retryPolicy: .disabled)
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
    let noRetry = RemoteEndpoint(baseURL: baseURL, authentication: .apiKey("sk-test"), transport: noRetryTransport)
    do {
      _ = try await noRetry.listModels(for: .openAICompatible)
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
      .json(
        statusCode: 200, headers: ["Retry-After": "0"], body: #"{"error":{"code":"overloaded","message":"Try again"}}"#,
      ),
      .json(statusCode: 200, body: #"{"data":[{"id":"recovered-model"}],"error":null}"#),
    ])
    let retry = RemoteEndpoint(baseURL: baseURL, authentication: .apiKey("sk-test"), transport: retryTransport)
    let models = try await retry.listModels(for: .openAICompatible)
    #expect(models.map(\.id) == ["recovered-model"])
    #expect(retryTransport.recordedRequests.count == 2)
  }
}
