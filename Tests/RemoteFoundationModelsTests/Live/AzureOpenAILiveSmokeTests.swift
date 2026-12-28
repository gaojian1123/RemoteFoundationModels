import Foundation
import FoundationModels
import RemoteFoundationModels
import Testing

private enum AzureOpenAILiveEnv {
  static var isEnabled: Bool {
    let env = ProcessInfo.processInfo.environment
    guard env["RFM_LIVE_TESTS"] == "1" else { return false }
    return baseURL != nil && deployment != nil && authentication != nil
  }

  static var baseURL: URL? {
    let raw = (ProcessInfo.processInfo.environment["RFM_LIVE_AZURE_BASE_URL"] ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty,
      let url = URL(string: raw),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      let host = url.host, !host.isEmpty
    else {
      return nil
    }
    return url
  }

  static var deployment: String? {
    let raw = (ProcessInfo.processInfo.environment["RFM_LIVE_AZURE_DEPLOYMENT"] ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return raw.isEmpty ? nil : raw
  }

  static var apiKey: String? {
    let raw = (ProcessInfo.processInfo.environment["RFM_LIVE_AZURE_API_KEY"] ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return raw.isEmpty ? nil : raw
  }

  /// Uses `RFM_LIVE_AZURE_BEARER_TOKEN` (Entra ID) when set, otherwise `RFM_LIVE_AZURE_API_KEY`
  /// via standard OpenAI v1 Bearer authentication.
  static var authentication: RemoteAuthentication? {
    let bearer = (ProcessInfo.processInfo.environment["RFM_LIVE_AZURE_BEARER_TOKEN"] ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if !bearer.isEmpty {
      return .headers(["Authorization": "Bearer \(bearer)"])
    }
    if let apiKey {
      return .apiKey(apiKey)
    }
    return nil
  }
}

@Suite(
  "Azure OpenAI v1 Live Network Smoke Tests",
  .tags(.liveNetwork),
  .enabled(
    if: AzureOpenAILiveEnv.isEnabled,
    "Set RFM_LIVE_TESTS=1, RFM_LIVE_AZURE_BASE_URL (full .../openai/v1 prefix), RFM_LIVE_AZURE_DEPLOYMENT, and RFM_LIVE_AZURE_API_KEY (or RFM_LIVE_AZURE_BEARER_TOKEN) to run live Azure OpenAI v1 smoke tests.",
  ),
)
struct AzureOpenAILiveSmokeTests {
  @Test("Live Azure OpenAI v1 listModels, Chat Completions, and stateless Responses via official RemoteEndpoint.openAI")
  func liveV1OfficialCore() async throws {
    let baseURL = try #require(AzureOpenAILiveEnv.baseURL)
    let deployment = try #require(AzureOpenAILiveEnv.deployment)
    let auth = try #require(AzureOpenAILiveEnv.authentication)

    let endpoint = try RemoteEndpoint.openAI(baseURL: baseURL, authentication: auth)
    let models = try await endpoint.listModels(retryPolicy: .disabled, maxPages: 1)
    #expect(!models.isEmpty)

    let chatModel = OpenAIChatCompletionsModel(
      id: deployment,
      endpoint: endpoint,
      options: .init(execution: .init(retryPolicy: .disabled)),
    )
    let chatReply = try await LanguageModelSession(model: chatModel, instructions: "Answer concisely.").respond(
      to: "Reply with the single word OK.",
      options: GenerationOptions(maximumResponseTokens: 1024),
    )
    #expect(!chatReply.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

    let responsesEndpoint = try RemoteEndpoint.openAI(
      baseURL: baseURL,
      authentication: auth,
      transport: StatelessLiveTransport(),
    )
    let responsesModel = OpenAIResponsesModel(
      id: deployment,
      endpoint: responsesEndpoint,
      options: .init(execution: .init(retryPolicy: .disabled)),
    )
    let responsesReply = try await LanguageModelSession(model: responsesModel, instructions: "Answer concisely.")
      .respond(
        to: "Reply with the single word OK.",
        options: GenerationOptions(maximumResponseTokens: 1024),
      )
    #expect(!responsesReply.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }

  @Test(
    "Live Azure OpenAI v1 api-key header auth via RemoteAuthentication.headers",
    .enabled(if: AzureOpenAILiveEnv.apiKey != nil),
  )
  func liveV1APIKeyHeaderAuth() async throws {
    let baseURL = try #require(AzureOpenAILiveEnv.baseURL)
    let deployment = try #require(AzureOpenAILiveEnv.deployment)
    let apiKey = try #require(AzureOpenAILiveEnv.apiKey)

    let endpoint = try RemoteEndpoint.openAI(
      baseURL: baseURL,
      authentication: .headers(["api-key": apiKey]),
      transport: StatelessLiveTransport(),
    )
    let model = OpenAIResponsesModel(
      id: deployment,
      endpoint: endpoint,
      options: .init(execution: .init(retryPolicy: .disabled)),
    )
    let reply = try await LanguageModelSession(model: model, instructions: "Answer concisely.").respond(
      to: "Reply with the single word OK.",
      options: GenerationOptions(maximumResponseTokens: 1024),
    )
    #expect(!reply.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }
}
