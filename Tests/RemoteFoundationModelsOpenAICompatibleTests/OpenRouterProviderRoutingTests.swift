import CoreGraphics
import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

@Suite("OpenRouter provider routing preferences and pre-serialization injection")
struct OpenRouterProviderRoutingTests {
  @Test("Serializes all 13 provider preference fields with object sort and percentile cutoffs on Chat and Responses")
  func fullProviderPreferencesObjectSortAndPercentiles() async throws {
    let chatResponse = #"{"choices":[{"message":{"content":"Routed chat"},"finish_reason":"stop"}]}"#
    let responsesSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_prov_1","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"Routed responses"}]}],"usage":{"input_tokens":10,"output_tokens":4,"total_tokens":14}}}

      """
    let transport = StubHTTPTransport([
      .json(body: chatResponse),
      .stream(chunks: [Data(responsesSSE.utf8)]),
    ])
    let endpoint = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-prov"),
      transport: transport,
    )

    let preferences = OpenRouter.ProviderPreferences(
      order: [" anthropic ", "google-vertex/us-east5"],
      allowFallbacks: false,
      requireParameters: true,
      dataCollection: .deny,
      zdr: true,
      enforceDistillableText: true,
      only: ["anthropic", "bedrock"],
      ignore: ["deepinfra/turbo"],
      quantizations: [.fp8, .bf16, .mxfp4, .nvfp4, .mxfp8, .init(rawValue: "custom_q")],
      sort: .by(.price, partition: .none),
      preferredMinThroughput: .percentiles(p50: 40, p75: 55.5, p90: 70, p99: 95),
      preferredMaxLatency: .percentiles(p50: 0.4, p75: 0.8, p90: 1.2, p99: 2.5),
      maxPrice: .init(prompt: 0.5, completion: 2, image: 0.04, audio: 0.1, request: 0),
    )
    let openRouter = OpenRouter.Options(provider: preferences)

    let chatModel = endpoint.chatModel(id: "anthropic/claude-sonnet-4") {
      $0.openRouter.provider = preferences
    }
    let responsesModel = endpoint.responsesModel(id: "anthropic/claude-sonnet-4") {
      $0.openRouter.provider = preferences
    }
    #expect(chatModel.openRouterOptions == openRouter)
    #expect(responsesModel.openRouterOptions == openRouter)

    let chatReply = try await LanguageModelSession(model: chatModel).respond(to: "Hello")
    #expect(chatReply.content == "Routed chat")
    let responsesReply = try await LanguageModelSession(model: responsesModel).respond(to: "Hello")
    #expect(responsesReply.content == "Routed responses")

    for index in [0, 1] {
      let body = try TestJSON.parse(try #require(transport.recordedRequests[index].body))
      let provider = try #require(body["provider"]?.objectValue)
      #expect(provider["order"] == .array([.string(" anthropic "), .string("google-vertex/us-east5")]))
      #expect(provider["allow_fallbacks"] == .bool(false))
      #expect(provider["require_parameters"] == .bool(true))
      #expect(provider["data_collection"] == .string("deny"))
      #expect(provider["zdr"] == .bool(true))
      #expect(provider["enforce_distillable_text"] == .bool(true))
      #expect(provider["only"] == .array([.string("anthropic"), .string("bedrock")]))
      #expect(provider["ignore"] == .array([.string("deepinfra/turbo")]))
      #expect(
        provider["quantizations"]
          == .array([
            .string("fp8"),
            .string("bf16"),
            .string("mxfp4"),
            .string("nvfp4"),
            .string("mxfp8"),
            .string("custom_q"),
          ])
      )
      #expect(provider["sort"]?["by"] == .string("price"))
      #expect(provider["sort"]?["partition"] == .string("none"))
      #expect(provider["preferred_min_throughput"]?["p50"] == .integer(40))
      #expect(provider["preferred_min_throughput"]?["p75"] == .double(55.5))
      #expect(provider["preferred_min_throughput"]?["p90"] == .integer(70))
      #expect(provider["preferred_min_throughput"]?["p99"] == .integer(95))
      #expect(provider["preferred_max_latency"]?["p50"] == .double(0.4))
      #expect(provider["preferred_max_latency"]?["p75"] == .double(0.8))
      #expect(provider["preferred_max_latency"]?["p90"] == .double(1.2))
      #expect(provider["preferred_max_latency"]?["p99"] == .double(2.5))
      #expect(provider["max_price"]?["prompt"] == .double(0.5))
      #expect(provider["max_price"]?["completion"] == .integer(2))
      #expect(provider["max_price"]?["image"] == .double(0.04))
      #expect(provider["max_price"]?["audio"] == .double(0.1))
      #expect(provider["max_price"]?["request"] == .integer(0))
    }
  }

  @Test("Preserves shorthand and object sort, scalar thresholds, and explicit empty routing fields")
  func stringSortScalarThresholdsAndEmptyFields() async throws {
    let ok = #"{"choices":[{"message":{"content":"OK"},"finish_reason":"stop"}]}"#
    let transport = StubHTTPTransport([
      .json(body: ok),
      .json(body: ok),
      .json(body: ok),
      .json(body: ok),
      .json(body: ok),
      .json(body: ok),
    ])
    let endpoint = RemoteEndpoint.openRouter(authentication: .apiKey("sk-or-1"), transport: transport)

    let cases: [OpenRouter.ProviderPreferences] = [
      OpenRouter.ProviderPreferences(
        dataCollection: .allow,
        sort: .throughput,
        preferredMinThroughput: .scalar(120),
        preferredMaxLatency: .scalar(1.5),
      ),
      OpenRouter.ProviderPreferences(sort: .exacto),
      OpenRouter.ProviderPreferences(sort: .by(.latency)),
      OpenRouter.ProviderPreferences(sort: .partition(.none)),
      OpenRouter.ProviderPreferences(sort: .by("custom_metric")),
      OpenRouter.ProviderPreferences(
        order: [],
        only: [],
        ignore: [],
        quantizations: [],
        preferredMinThroughput: .percentiles(.init()),
        preferredMaxLatency: .percentiles(.init()),
        maxPrice: .init(),
      ),
    ]

    for prefs in cases {
      let model = endpoint.chatModel(id: "openai/gpt-5.2") {
        $0.openRouter.provider = prefs
      }
      _ = try await LanguageModelSession(model: model).respond(to: "Test")
    }

    let req0 = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(req0["provider"]?["data_collection"] == .string("allow"))
    #expect(req0["provider"]?["sort"] == .string("throughput"))
    #expect(req0["provider"]?["preferred_min_throughput"] == .integer(120))
    #expect(req0["provider"]?["preferred_max_latency"] == .double(1.5))

    let req1 = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    #expect(req1["provider"]?["sort"] == .string("exacto"))

    let req2 = try TestJSON.parse(try #require(transport.recordedRequests[2].body))
    #expect(req2["provider"]?["sort"]?["by"] == .string("latency"))
    #expect(req2["provider"]?["sort"]?["partition"] == nil)

    let req3 = try TestJSON.parse(try #require(transport.recordedRequests[3].body))
    #expect(req3["provider"]?["sort"]?["by"] == nil)
    #expect(req3["provider"]?["sort"]?["partition"] == .string("none"))

    let req4 = try TestJSON.parse(try #require(transport.recordedRequests[4].body))
    #expect(req4["provider"]?["sort"]?["by"] == .string("custom_metric"))

    let req5 = try TestJSON.parse(try #require(transport.recordedRequests[5].body))
    let provider = try #require(req5["provider"]?.objectValue)
    #expect(!cases[5].isEmpty)
    for name in ["order", "only", "ignore", "quantizations"] {
      #expect(provider[name] == .array([]))
    }
    for name in ["preferred_min_throughput", "preferred_max_latency", "max_price"] {
      #expect(provider[name] == .object([:]))
    }
    #expect(provider["allow_fallbacks"] == nil)

    // Sort.Strategy supports single-string Codable round-trip.
    let strategy: OpenRouter.ProviderPreferences.Sort.Strategy = "custom_metric"
    let encodedStrategy = try JSONEncoder().encode(strategy)
    #expect(
      try JSONDecoder().decode(OpenRouter.ProviderPreferences.Sort.Strategy.self, from: encodedStrategy) == strategy)
  }

  @Test(
    "Pre-serialization provider injection preserves Base64 attachments on Chat and Responses without polluting discovery"
  )
  func preSerializationInjectionWithBase64Attachments() async throws {
    let chatResponse = #"{"choices":[{"message":{"content":"Saw chat image"},"finish_reason":"stop"}]}"#
    let responsesSSE = """
      event: response.completed
      data: {"type":"response.completed","response":{"id":"resp_img","status":"completed","output":[{"type":"message","id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"Saw responses image"}]}],"usage":{"input_tokens":20,"output_tokens":4,"total_tokens":24}}}

      """
    let modelsJSON = #"{"data":[{"id":"openai/gpt-5.2"}]}"#
    let transport = StubHTTPTransport([
      .json(body: chatResponse),
      .stream(chunks: [Data(responsesSSE.utf8)]),
      .json(body: modelsJSON),
    ])
    let endpoint = RemoteEndpoint.openRouter(
      authentication: .apiKey("sk-or-img"),
      referer: "https://vision.example.test",
      title: "Vision App",
      transport: transport,
    )
    let routing = OpenRouter.Options(
      provider: .init(order: ["openai"], zdr: true, sort: .latency, maxPrice: .init(image: 0.05))
    )
    let image = try makeTestImage()

    let chatModel = endpoint.chatModel(id: "openai/gpt-5.2") {
      $0.openRouter = routing
    }
    let chatReply = try await LanguageModelSession(model: chatModel).respond(
      to: Prompt {
        "Describe this image"
        Attachment(image)
      }
    )
    #expect(chatReply.content == "Saw chat image")

    let responsesModel = endpoint.responsesModel(id: "openai/gpt-5.2") {
      $0.openRouter = routing
    }
    let responsesReply = try await LanguageModelSession(model: responsesModel).respond(
      to: Prompt {
        "Describe this image"
        Attachment(image)
      }
    )
    #expect(responsesReply.content == "Saw responses image")

    let discovered = try await endpoint.listModels(retryPolicy: .disabled)
    #expect(discovered.map(\.id) == ["openai/gpt-5.2"])

    let chatBody = try TestJSON.parse(try #require(transport.recordedRequests[0].body))
    #expect(chatBody["provider"]?["zdr"] == .bool(true))
    #expect(chatBody["provider"]?["max_price"]?["image"] == .double(0.05))
    let chatParts = try #require(chatBody["messages"]?[0]?["content"]?.arrayValue)
    let chatImageURL = try #require(
      chatParts.first(where: { $0["type"] == .string("image_url") })?["image_url"]?["url"]?.stringValue
    )
    #expect(chatImageURL.hasPrefix("data:image/"))
    #expect(chatImageURL.contains(";base64,"))

    let responsesBody = try TestJSON.parse(try #require(transport.recordedRequests[1].body))
    #expect(responsesBody["provider"]?["zdr"] == .bool(true))
    #expect(responsesBody["provider"]?["max_price"]?["image"] == .double(0.05))
    let responsesParts = try #require(responsesBody["input"]?[0]?["content"]?.arrayValue)
    let responsesImageURL = try #require(
      responsesParts.first(where: { $0["type"] == .string("input_image") })?["image_url"]?.stringValue
    )
    #expect(responsesImageURL.hasPrefix("data:image/"))
    #expect(responsesImageURL.contains(";base64,"))

    let discoveryReq = transport.recordedRequests[2]
    #expect(discoveryReq.method == "GET")
    #expect(discoveryReq.url.absoluteString == "https://openrouter.ai/api/v1/models")
    #expect(discoveryReq.body == nil)
    #expect(discoveryReq.headers["HTTP-Referer"] == "https://vision.example.test")
    #expect(discoveryReq.headers["X-OpenRouter-Title"] == "Vision App")
  }

  @Test("Invalid provider slugs and numeric bounds throw invalidConfiguration before auth or HTTP dispatch")
  func preFlightValidationOfInvalidProviderPreferences() async throws {
    let authCalls = Mutex<Int>(0)
    let transport = StubHTTPTransport([])
    let endpoint = RemoteEndpoint.openRouter(
      authentication: .apiKey {
        authCalls.withLock { $0 += 1 }
        return "sk-never-called"
      },
      transport: transport,
    )

    let invalidPreferences: [OpenRouter.ProviderPreferences] = [
      .init(order: ["openai", "   "]),
      .init(only: [""]),
      .init(ignore: ["\n"]),
      .init(quantizations: [.init(rawValue: "  ")]),
      .init(sort: .by("  ")),
      .init(sort: .by("", partition: .model)),
      .init(preferredMinThroughput: .scalar(-1)),
      .init(preferredMinThroughput: .scalar(.nan)),
      .init(preferredMinThroughput: .scalar(.infinity)),
      .init(preferredMinThroughput: .percentiles(p90: -0.1)),
      .init(preferredMinThroughput: .percentiles(p99: .nan)),
      .init(preferredMaxLatency: .scalar(-0.5)),
      .init(preferredMaxLatency: .scalar(-.infinity)),
      .init(preferredMaxLatency: .percentiles(p50: .infinity)),
      .init(preferredMaxLatency: .percentiles(p75: -2)),
      .init(maxPrice: .init(prompt: -0.01)),
      .init(maxPrice: .init(completion: .nan)),
      .init(maxPrice: .init(image: .infinity)),
      .init(maxPrice: .init(audio: -1)),
      .init(maxPrice: .init(request: -.infinity)),
    ]

    for prefs in invalidPreferences {
      let chatModel = endpoint.chatModel(id: "openai/gpt-5.2") {
        $0.openRouter.provider = prefs
      }
      await #expect {
        _ = try await LanguageModelSession(model: chatModel).respond(to: "Fail fast")
      } throws: { error in
        guard case RemoteModelError.invalidConfiguration = error else { return false }
        return true
      }

      let responsesModel = endpoint.responsesModel(id: "openai/gpt-5.2") {
        $0.openRouter.provider = prefs
      }
      await #expect {
        _ = try await LanguageModelSession(model: responsesModel).respond(to: "Fail fast")
      } throws: { error in
        guard case RemoteModelError.invalidConfiguration = error else { return false }
        return true
      }
    }

    #expect(authCalls.withLock { $0 } == 0)
    #expect(transport.recordedRequests.isEmpty)
  }

  private func makeTestImage() throws -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = try #require(
      CGContext(
        data: nil,
        width: 4,
        height: 4,
        bitsPerComponent: 8,
        bytesPerRow: 16,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
      )
    )
    context.setFillColor(red: 0.1, green: 0.7, blue: 0.3, alpha: 1.0)
    context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    return try #require(context.makeImage())
  }
}
