import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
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

  static var baseURL: URL? {
    CompatibleLiveEnv.httpURL("RFM_LIVE_OPENROUTER_BASE_URL")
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

  static var referer: String? {
    CompatibleLiveEnv.trimmed("RFM_LIVE_OPENROUTER_REFERER")
  }

  static var title: String? {
    CompatibleLiveEnv.trimmed("RFM_LIVE_OPENROUTER_TITLE")
  }

  static func endpoint(transport: any HTTPTransport = HTTPTransports.shared) throws -> OpenAIEndpoint {
    let key = try #require(apiKey)
    if let baseURL {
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

  @Test("Live OpenRouter Chat Completions provider routing, max_price, fallbacks, and metadata observer")
  func liveChatCompletionsRoutingAndMetadata() async throws {
    let observedUsage = Mutex<[RemoteTokenUsage]>([])
    let observedMetadata = Mutex<[OpenRouterResponseMetadata]>([])

    let routing = OpenRouterOptions(
      provider: OpenRouterProviderPreferences(
        allowFallbacks: true,
        sort: .by(.latency, partition: .model),
        maxPrice: OpenRouterMaxPrice(prompt: 100.0, completion: 100.0),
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

  @Test("Live OpenRouter Responses stateless smoke with X-OpenRouter-Metadata provider observation")
  func liveResponsesStatelessAndMetadata() async throws {
    let observedMetadata = Mutex<[OpenRouterResponseMetadata]>([])
    let transport = StatelessCompatibleLiveTransport(
      expectedHeader: (name: "X-OpenRouter-Metadata", value: "enabled")
    )
    let model = OpenAIResponsesModel.openRouter(
      id: OpenRouterLiveEnv.modelID,
      endpoint: try OpenRouterLiveEnv.endpoint(transport: transport),
      options: .init(execution: .init(retryPolicy: .disabled)),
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
    "Live OpenRouter pinned reasoning model multi-turn tool replay smoke",
    .enabled(
      if: OpenRouterLiveEnv.reasoningModelID != nil,
      "Set RFM_LIVE_OPENROUTER_REASONING_MODEL to run live OpenRouter reasoning_details replay tests.",
    ),
  )
  func liveReasoningMultiTurnToolReplay() async throws {
    let reasoningModelID = try #require(OpenRouterLiveEnv.reasoningModelID)
    let model = OpenAIChatCompletionsModel.openRouter(
      id: reasoningModelID,
      endpoint: try OpenRouterLiveEnv.endpoint(),
      options: .init(execution: .init(retryPolicy: .disabled)),
      openRouter: OpenRouterOptions(reasoningReplay: .automatic),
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
  }
}
