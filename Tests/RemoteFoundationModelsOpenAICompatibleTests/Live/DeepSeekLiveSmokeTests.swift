import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
import Testing

private enum DeepSeekLiveEnv {
  static var isEnabled: Bool {
    CompatibleLiveEnv.isLiveEnabled && apiKey != nil
  }

  static var apiKey: String? {
    CompatibleLiveEnv.trimmed("RFM_LIVE_DEEPSEEK_API_KEY")
  }

  static func baseURL() throws -> URL {
    try CompatibleLiveEnv.optionalHTTPURL("RFM_LIVE_DEEPSEEK_BASE_URL") ?? RemoteEndpoint.deepSeekBaseURL
  }

  static var modelID: String {
    CompatibleLiveEnv.trimmed("RFM_LIVE_DEEPSEEK_MODEL") ?? "deepseek-flash"
  }

  static var reasonerModelID: String {
    CompatibleLiveEnv.trimmed("RFM_LIVE_DEEPSEEK_REASONER_MODEL") ?? "deepseek-flash"
  }

  static var runResponses: Bool {
    CompatibleLiveEnv.flag("RFM_LIVE_DEEPSEEK_RUN_RESPONSES")
  }

  static var chatOptions: OpenAIChatCompletionsModel.Options {
    var options = OpenAIChatCompletionsModel.Options.deepSeek
    options.execution = .init(retryPolicy: .disabled)
    return options
  }

  static var responsesOptions: OpenAIResponsesModel.Options {
    var options = OpenAIResponsesModel.Options.deepSeek
    options.execution = .init(retryPolicy: .disabled)
    return options
  }

  static func endpoint(transport: any HTTPTransport = HTTPTransports.shared) throws -> OpenAIEndpoint {
    let key = try #require(apiKey)
    return try RemoteEndpoint.deepSeek(
      baseURL: try baseURL(),
      authentication: .apiKey(key),
      transport: transport,
    )
  }
}

@Suite(
  "DeepSeek Live Network Smoke Tests",
  .tags(.liveNetwork),
  .enabled(
    if: DeepSeekLiveEnv.isEnabled,
    "Set RFM_LIVE_TESTS=1 and RFM_LIVE_DEEPSEEK_API_KEY to run live DeepSeek smoke tests.",
  ),
)
struct DeepSeekLiveSmokeTests {
  @Test("Live DeepSeek listModels discovery smoke")
  func liveListModels() async throws {
    let models = try await DeepSeekLiveEnv.endpoint().listModels(retryPolicy: .disabled, maxPages: 1)
    #expect(!models.isEmpty)
  }

  @Test("Live DeepSeek Chat Completions smoke")
  func liveChatCompletions() async throws {
    let model = OpenAIChatCompletionsModel.deepSeek(
      id: DeepSeekLiveEnv.modelID,
      endpoint: try DeepSeekLiveEnv.endpoint(),
      options: DeepSeekLiveEnv.chatOptions,
    )
    let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
    let response = try await session.respond(
      to: "Reply with the single word OK.",
      options: GenerationOptions(maximumResponseTokens: 1024),
    )
    #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }

  @Test("Live DeepSeek thinking-mode Chat Completions tool loop and all-turn reasoning_content replay")
  func liveReasonerChatToolLoopReplay() async throws {
    let model = OpenAIChatCompletionsModel.deepSeek(
      id: DeepSeekLiveEnv.reasonerModelID,
      endpoint: try DeepSeekLiveEnv.endpoint(),
      options: DeepSeekLiveEnv.chatOptions,
    )
    let session = LanguageModelSession(
      model: model,
      tools: [CompatibleLivePriceTool()],
      instructions: "Always call lookup_item_price before stating an item price. Reply concisely.",
    )
    let turn1 = try await session.respond(
      to: "How much is a latte?",
      options: GenerationOptions(maximumResponseTokens: 1024),
    )
    #expect(turn1.content.contains("5"))

    // DeepSeek requires replaying all previous assistant reasoning_content when tools are active.
    let turn2 = try await session.respond(
      to: "Now check matcha.",
      options: GenerationOptions(maximumResponseTokens: 1024),
    )
    #expect(turn2.content.contains("5"))
  }

  @Test(
    "Live DeepSeek Responses thinking-mode tool loop and unsigned reasoning_text replay",
    .enabled(
      if: DeepSeekLiveEnv.runResponses,
      "Set RFM_LIVE_DEEPSEEK_RUN_RESPONSES=1 to run live DeepSeek Responses smoke tests.",
    ),
  )
  func liveResponsesReasonerToolLoop() async throws {
    let model = OpenAIResponsesModel.deepSeek(
      id: DeepSeekLiveEnv.reasonerModelID,
      endpoint: try DeepSeekLiveEnv.endpoint(transport: StatelessCompatibleLiveTransport()),
      options: DeepSeekLiveEnv.responsesOptions,
    )
    let session = LanguageModelSession(
      model: model,
      tools: [CompatibleLivePriceTool()],
      instructions: "Always call lookup_item_price before stating an item price. Reply concisely.",
    )
    let response = try await session.respond(
      to: "How much is a latte?",
      options: GenerationOptions(maximumResponseTokens: 1024),
    )
    #expect(response.content.contains("5"))
  }
}
