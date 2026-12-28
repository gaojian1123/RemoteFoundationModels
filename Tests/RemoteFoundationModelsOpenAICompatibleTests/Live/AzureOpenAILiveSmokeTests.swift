import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
import Testing

private enum AzureOpenAILiveEnv {
  static var isEnabled: Bool {
    CompatibleLiveEnv.isLiveEnabled && baseURL != nil && deployment != nil && authentication != nil
  }

  static var baseURL: URL? {
    CompatibleLiveEnv.httpURL("RFM_LIVE_AZURE_BASE_URL")
  }

  static var deployment: String? {
    CompatibleLiveEnv.trimmed("RFM_LIVE_AZURE_DEPLOYMENT")
  }

  static var apiVersion: String {
    CompatibleLiveEnv.trimmed("RFM_LIVE_AZURE_API_VERSION") ?? RemoteEndpoint.defaultAzureOpenAIAPIVersion
  }

  static var v1APIVersion: String? {
    CompatibleLiveEnv.trimmed("RFM_LIVE_AZURE_V1_API_VERSION")
  }

  static var classicResponsesAPIVersion: String? {
    CompatibleLiveEnv.trimmed("RFM_LIVE_AZURE_RESPONSES_API_VERSION")
  }

  static var mode: String {
    (CompatibleLiveEnv.trimmed("RFM_LIVE_AZURE_MODE") ?? "classic").lowercased()
  }

  static var runsClassic: Bool {
    mode == "classic" || mode == "both"
  }

  static var runsV1: Bool {
    mode == "v1" || mode == "both"
  }

  /// Uses `RFM_LIVE_AZURE_BEARER_TOKEN` (Entra ID) when set, otherwise `RFM_LIVE_AZURE_API_KEY`.
  static var authentication: RemoteAuthentication? {
    if let bearer = CompatibleLiveEnv.trimmed("RFM_LIVE_AZURE_BEARER_TOKEN") {
      return .headers(["Authorization": "Bearer \(bearer)"])
    }
    if let key = CompatibleLiveEnv.trimmed("RFM_LIVE_AZURE_API_KEY") {
      return .apiKey(key)
    }
    return nil
  }
}

@Suite(
  "Azure OpenAI Live Network Smoke Tests",
  .tags(.liveNetwork),
  .enabled(
    if: AzureOpenAILiveEnv.isEnabled,
    "Set RFM_LIVE_TESTS=1, RFM_LIVE_AZURE_BASE_URL, RFM_LIVE_AZURE_DEPLOYMENT, and RFM_LIVE_AZURE_API_KEY (or RFM_LIVE_AZURE_BEARER_TOKEN) to run live Azure OpenAI smoke tests.",
  ),
)
struct AzureOpenAILiveSmokeTests {
  @Test(
    "Live Azure OpenAI classic deployment Chat Completions and listModels discovery smoke",
    .enabled(if: AzureOpenAILiveEnv.runsClassic),
  )
  func liveClassicChatAndDiscovery() async throws {
    let endpoint = try RemoteEndpoint.azureOpenAI(
      baseURL: try #require(AzureOpenAILiveEnv.baseURL),
      deployment: try #require(AzureOpenAILiveEnv.deployment),
      apiVersion: AzureOpenAILiveEnv.apiVersion,
      authentication: try #require(AzureOpenAILiveEnv.authentication),
    )

    let models = try await endpoint.listModels(retryPolicy: .disabled, maxPages: 1)
    #expect(!models.isEmpty)

    let model = OpenAIChatCompletionsModel.azureOpenAI(
      deployment: try #require(AzureOpenAILiveEnv.deployment),
      endpoint: endpoint,
      options: .init(execution: .init(retryPolicy: .disabled)),
    )
    let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
    let response = try await session.respond(
      to: "Reply with the single word OK.",
      options: GenerationOptions(maximumResponseTokens: 256),
    )
    #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }

  @Test(
    "Live Azure OpenAI classic pre-v1 Responses smoke",
    .enabled(
      if: AzureOpenAILiveEnv.runsClassic && AzureOpenAILiveEnv.classicResponsesAPIVersion != nil,
      "Set RFM_LIVE_AZURE_RESPONSES_API_VERSION (for example 2025-03-01-preview) to run classic Azure Responses smoke tests.",
    ),
  )
  func liveClassicResponses() async throws {
    let endpoint = try RemoteEndpoint.azureOpenAI(
      baseURL: try #require(AzureOpenAILiveEnv.baseURL),
      deployment: try #require(AzureOpenAILiveEnv.deployment),
      apiVersion: try #require(AzureOpenAILiveEnv.classicResponsesAPIVersion),
      authentication: try #require(AzureOpenAILiveEnv.authentication),
      transport: StatelessCompatibleLiveTransport(),
    )
    let model = OpenAIResponsesModel.azureOpenAI(
      deployment: try #require(AzureOpenAILiveEnv.deployment),
      endpoint: endpoint,
      options: .init(execution: .init(retryPolicy: .disabled)),
    )
    let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
    let response = try await session.respond(
      to: "Reply with the single word OK.",
      options: GenerationOptions(maximumResponseTokens: 256),
    )
    #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }

  @Test(
    "Live Azure OpenAI v1 Chat Completions, Responses, and listModels discovery smoke",
    .enabled(
      if: AzureOpenAILiveEnv.runsV1,
      "Set RFM_LIVE_AZURE_MODE=v1 or RFM_LIVE_AZURE_MODE=both to run Azure OpenAI v1 smoke tests.",
    ),
  )
  func liveV1ChatResponsesAndDiscovery() async throws {
    let deployment = try #require(AzureOpenAILiveEnv.deployment)
    let endpoint = try RemoteEndpoint.azureOpenAI(
      baseURL: try #require(AzureOpenAILiveEnv.baseURL),
      apiVersion: AzureOpenAILiveEnv.v1APIVersion,
      authentication: try #require(AzureOpenAILiveEnv.authentication),
    )
    let models = try await endpoint.listModels(retryPolicy: .disabled, maxPages: 1)
    #expect(!models.isEmpty)

    let chatModel = OpenAIChatCompletionsModel.azureOpenAI(
      deployment: deployment,
      endpoint: endpoint,
      options: .init(execution: .init(retryPolicy: .disabled)),
    )
    let chatReply = try await LanguageModelSession(model: chatModel, instructions: "Answer concisely.").respond(
      to: "Reply with the single word OK.",
      options: GenerationOptions(maximumResponseTokens: 256),
    )
    #expect(!chatReply.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

    let responsesEndpoint = try RemoteEndpoint.azureOpenAI(
      baseURL: try #require(AzureOpenAILiveEnv.baseURL),
      apiVersion: AzureOpenAILiveEnv.v1APIVersion,
      authentication: try #require(AzureOpenAILiveEnv.authentication),
      transport: StatelessCompatibleLiveTransport(),
    )
    let responsesModel = OpenAIResponsesModel.azureOpenAI(
      deployment: deployment,
      endpoint: responsesEndpoint,
      options: .init(execution: .init(retryPolicy: .disabled)),
    )
    let responsesReply = try await LanguageModelSession(model: responsesModel, instructions: "Answer concisely.")
      .respond(
        to: "Reply with the single word OK.",
        options: GenerationOptions(maximumResponseTokens: 256),
      )
    #expect(!responsesReply.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }
}
