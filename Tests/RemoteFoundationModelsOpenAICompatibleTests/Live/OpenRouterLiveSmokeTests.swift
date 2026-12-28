import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

private enum OpenRouterLiveEnv {
  static var isEnabled: Bool {
    CompatibleLiveEnv.isLiveEnabled && apiKey != nil
  }

  static var apiKey: String? {
    CompatibleLiveEnv.trimmed("RFM_LIVE_OPENROUTER_API_KEY")
  }

  static var region: OpenRouterRegion {
    switch CompatibleLiveEnv.trimmed("RFM_LIVE_OPENROUTER_REGION")?.lowercased() {
    case "eu": .eu
    case "us": .us
    default: .global
    }
  }

  static func optionalBaseURL() throws -> URL? {
    try CompatibleLiveEnv.optionalHTTPURL("RFM_LIVE_OPENROUTER_BASE_URL")
  }

  static var modelID: String {
    CompatibleLiveEnv.trimmed("RFM_LIVE_OPENROUTER_MODEL") ?? "openai/gpt-4o-mini"
  }

  static var fallbackModelID: String {
    CompatibleLiveEnv.trimmed("RFM_LIVE_OPENROUTER_FALLBACK_MODEL") ?? "google/gemini-2.5-flash"
  }

  static var reasoningModelID: String? {
    CompatibleLiveEnv.trimmed("RFM_LIVE_OPENROUTER_REASONING_MODEL")
  }

  static var providerSlug: String? {
    CompatibleLiveEnv.trimmed("RFM_LIVE_OPENROUTER_PROVIDER")
  }

  static var failoverPrimaryModelID: String? {
    CompatibleLiveEnv.trimmed("RFM_LIVE_OPENROUTER_FAILOVER_PRIMARY_MODEL")
  }

  static var referer: String {
    CompatibleLiveEnv.trimmed("RFM_LIVE_OPENROUTER_REFERER")
      ?? "https://github.com/gaojian1123/RemoteFoundationModels"
  }

  static var title: String {
    CompatibleLiveEnv.trimmed("RFM_LIVE_OPENROUTER_TITLE") ?? "RemoteFoundationModelsLiveSmoke"
  }

  static func endpoint(transport: any HTTPTransport = HTTPTransports.shared) throws -> OpenAIEndpoint {
    let key = try #require(apiKey)
    if let baseURL = try optionalBaseURL() {
      return try RemoteEndpoint.openRouter(
        baseURL: baseURL,
        authentication: .apiKey(key),
        referer: referer,
        title: title,
        transport: transport,
      )
    }
    return RemoteEndpoint.openRouter(
      region: region,
      authentication: .apiKey(key),
      referer: referer,
      title: title,
      transport: transport,
    )
  }
}

@Suite(
  "OpenRouter Live Network Smoke Tests",
  .tags(.liveNetwork),
  .enabled(
    if: OpenRouterLiveEnv.isEnabled,
    "Set RFM_LIVE_TESTS=1 and RFM_LIVE_OPENROUTER_API_KEY to run live OpenRouter smoke tests.",
  ),
)
struct OpenRouterLiveSmokeTests {
  @Test("Live OpenRouter listModels discovery smoke")
  func liveListModels() async throws {
    let models = try await OpenRouterLiveEnv.endpoint().listModels(retryPolicy: .disabled, maxPages: 1)
    #expect(!models.isEmpty)
  }

  @Test("Live OpenRouter Chat Completions full provider preferences, attribution headers, fallbacks, and metadata")
  func liveChatCompletionsRoutingAndMetadata() async throws {
    let observedUsage = Mutex<[RemoteTokenUsage]>([])
    let observedMetadata = Mutex<[OpenRouterResponseMetadata]>([])

    let providerFilter = OpenRouterLiveEnv.providerSlug.map { [$0] }
    let routing = OpenRouterOptions(
      provider: OpenRouterProviderPreferences(
        order: providerFilter,
        allowFallbacks: true,
        requireParameters: false,
        dataCollection: .allow,
        zdr: false,
        enforceDistillableText: false,
        only: providerFilter,
        ignore: ["rfm-nonexistent-provider"],
        quantizations: [.bf16, .fp8, .fp16, .int8, .int4, .unknown],
        sort: .by(.latency, partition: .model),
        preferredMinThroughput: .percentiles(p50: 1.0, p75: 1.0, p90: 1.0, p99: 1.0),
        preferredMaxLatency: .percentiles(p50: 60.0, p75: 60.0, p90: 60.0, p99: 60.0),
        maxPrice: OpenRouterMaxPrice(prompt: 100.0, completion: 100.0, image: 100.0, audio: 100.0, request: 100.0),
      ),
      fallbacks: [OpenRouterLiveEnv.fallbackModelID],
    )
    let model = OpenAIChatCompletionsModel.openRouter(
      id: OpenRouterLiveEnv.modelID,
      endpoint: try OpenRouterLiveEnv.endpoint(),
      options: .init(execution: .init(retryPolicy: .disabled)),
      openRouter: routing,
      tokenUsageObserver: { usage in observedUsage.withLock { $0.append(usage) } },
      responseMetadataObserver: { metadata in observedMetadata.withLock { $0.append(metadata) } },
    )

    let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
    let response = try await session.respond(
      to: "Reply with the single word OK.",
      options: GenerationOptions(maximumResponseTokens: 1024),
    )
    #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

    let metadata = try #require(observedMetadata.withLock { $0.last })
    #expect(metadata.servedModelID?.isEmpty == false)
    #expect(metadata.provider?.isEmpty == false)
    if let cost = metadata.billedCost {
      #expect(cost >= 0)
    }
    #expect(!observedUsage.withLock { $0 }.isEmpty)
  }

  @Test("Live OpenRouter Responses stateless smoke with scalar routing thresholds and X-OpenRouter-Metadata")
  func liveResponsesStatelessAndMetadata() async throws {
    let observedMetadata = Mutex<[OpenRouterResponseMetadata]>([])
    let transport = StatelessCompatibleLiveTransport(
      expectedHeader: (name: "X-OpenRouter-Metadata", value: "enabled")
    )
    let routing = OpenRouterOptions(
      provider: OpenRouterProviderPreferences(
        sort: .price,
        preferredMinThroughput: .scalar(1.0),
        preferredMaxLatency: .scalar(60.0),
      )
    )
    let model = OpenAIResponsesModel.openRouter(
      id: OpenRouterLiveEnv.modelID,
      endpoint: try OpenRouterLiveEnv.endpoint(transport: transport),
      options: .init(execution: .init(retryPolicy: .disabled)),
      openRouter: routing,
      responseMetadataObserver: { metadata in observedMetadata.withLock { $0.append(metadata) } },
    )

    let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
    let response = try await session.respond(
      to: "Reply with the single word OK.",
      options: GenerationOptions(maximumResponseTokens: 1024),
    )
    #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

    let metadata = try #require(observedMetadata.withLock { $0.last })
    #expect(metadata.servedModelID?.isEmpty == false)
    #expect(metadata.provider?.isEmpty == false)
  }

  @Test(
    "Live OpenRouter pinned reasoning model with :nitro variant multi-turn tool replay smoke",
    .enabled(
      if: OpenRouterLiveEnv.reasoningModelID != nil,
      "Set RFM_LIVE_OPENROUTER_REASONING_MODEL to run live OpenRouter reasoning_details replay tests.",
    ),
  )
  func liveReasoningMultiTurnToolReplay() async throws {
    let baseModelID = try #require(OpenRouterLiveEnv.reasoningModelID)
    let variantModelID = OpenRouterRoutingVariant.nitro.applying(to: baseModelID)
    let observedMetadata = Mutex<[OpenRouterResponseMetadata]>([])
    let transport = RecordingCompatibleLiveTransport()
    let model = OpenAIChatCompletionsModel.openRouter(
      id: variantModelID,
      endpoint: try OpenRouterLiveEnv.endpoint(transport: transport),
      options: .init(execution: .init(retryPolicy: .disabled)),
      openRouter: OpenRouterOptions(reasoningReplay: .automatic),
      responseMetadataObserver: { metadata in observedMetadata.withLock { $0.append(metadata) } },
    )

    let session = LanguageModelSession(
      model: model,
      tools: [CompatibleLivePriceTool()],
      instructions: "Always call lookup_item_price before stating an item price. Be concise.",
    )
    let turn1 = try await session.respond(
      to: "How much is a latte?",
      options: GenerationOptions(maximumResponseTokens: 1024),
    )
    #expect(turn1.content.contains("5"))

    let metadata = try #require(observedMetadata.withLock { $0.last })
    #expect(metadata.servedModelID?.hasSuffix(":nitro") == false)

    // Verify a real tool-result continuation occurred and replayed same-origin reasoning on the assistant tool call.
    let bodies = transport.recordedBodies
    try #require(bodies.count >= 2)
    let continuationMessages = try #require(bodies[1]["messages"]?.arrayValue)
    #expect(continuationMessages.contains { $0["role"] == .string("tool") })
    let assistantToolMessage = try #require(
      continuationMessages.first { $0["role"] == .string("assistant") && $0["tool_calls"] != nil }
    )
    let replayedDetails = assistantToolMessage["reasoning_details"]?.arrayValue ?? []
    let hasReplayedReasoning =
      !replayedDetails.isEmpty
      || assistantToolMessage["reasoning"]?.stringValue?.isEmpty == false
      || assistantToolMessage["reasoning_content"]?.stringValue?.isEmpty == false
    #expect(hasReplayedReasoning)
  }

  @Test(
    "Live OpenRouter cross-model failover via models array falls back from a failing primary to backupID",
    .enabled(
      if: OpenRouterLiveEnv.failoverPrimaryModelID != nil,
      "Set RFM_LIVE_OPENROUTER_FAILOVER_PRIMARY_MODEL to a valid OpenRouter model ID that fails for your key/region (e.g. openai/gpt-4o-mini on a free key) alongside a working RFM_LIVE_OPENROUTER_FALLBACK_MODEL.",
    ),
  )
  func liveCrossModelFailover() async throws {
    let primaryID = try #require(OpenRouterLiveEnv.failoverPrimaryModelID)
    let backupID = OpenRouterLiveEnv.fallbackModelID
    try #require(primaryID != backupID)
    let observedMetadata = Mutex<[OpenRouterResponseMetadata]>([])
    let transport = RecordingCompatibleLiveTransport()
    let model = OpenAIChatCompletionsModel.openRouter(
      id: primaryID,
      endpoint: try OpenRouterLiveEnv.endpoint(transport: transport),
      options: .init(execution: .init(retryPolicy: .disabled)),
      openRouter: OpenRouterOptions(models: [primaryID, backupID]),
      responseMetadataObserver: { metadata in observedMetadata.withLock { $0.append(metadata) } },
    )

    let reply = try await LanguageModelSession(model: model, instructions: "Answer concisely.").respond(
      to: "Reply with the single word OK.",
      options: GenerationOptions(maximumResponseTokens: 1024),
    )
    #expect(!reply.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

    let firstBody = try #require(transport.recordedBodies.first)
    #expect(firstBody["models"] == .array([.string(primaryID), .string(backupID)]))

    let metadata = try #require(observedMetadata.withLock { $0.last })
    #expect(metadata.servedModelID == backupID)
    #expect(metadata.provider?.isEmpty == false)
  }
}
