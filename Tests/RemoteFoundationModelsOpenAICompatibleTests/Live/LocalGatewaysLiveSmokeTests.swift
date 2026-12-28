import Foundation
import FoundationModels
import RemoteFoundationModelsOpenAICompatible
import Testing

private enum OllamaLiveEnv {
  static var isEnabled: Bool {
    CompatibleLiveEnv.isLiveEnabled && modelID != nil
  }

  static var modelID: String? {
    CompatibleLiveEnv.trimmed("RFM_LIVE_OLLAMA_MODEL")
  }

  static func baseURL() throws -> URL {
    try CompatibleLiveEnv.optionalHTTPURL("RFM_LIVE_OLLAMA_BASE_URL") ?? RemoteEndpoint.ollamaBaseURL
  }

  static var authentication: RemoteAuthentication {
    CompatibleLiveEnv.trimmed("RFM_LIVE_OLLAMA_API_KEY").map(RemoteAuthentication.apiKey) ?? .none
  }

  static func endpoint(transport: any HTTPTransport = HTTPTransports.shared) throws -> OpenAIEndpoint {
    try RemoteEndpoint.ollama(
      baseURL: try baseURL(),
      authentication: authentication,
      transport: transport,
    )
  }
}

private enum VLLMLiveEnv {
  static var isEnabled: Bool {
    CompatibleLiveEnv.isLiveEnabled && modelID != nil
  }

  static var modelID: String? {
    CompatibleLiveEnv.trimmed("RFM_LIVE_VLLM_MODEL")
  }

  static func baseURL() throws -> URL {
    try CompatibleLiveEnv.optionalHTTPURL("RFM_LIVE_VLLM_BASE_URL") ?? RemoteEndpoint.vLLMBaseURL
  }

  static var authentication: RemoteAuthentication {
    CompatibleLiveEnv.trimmed("RFM_LIVE_VLLM_API_KEY").map(RemoteAuthentication.apiKey) ?? .none
  }

  static func endpoint(transport: any HTTPTransport = HTTPTransports.shared) throws -> OpenAIEndpoint {
    try RemoteEndpoint.vLLM(
      baseURL: try baseURL(),
      authentication: authentication,
      transport: transport,
    )
  }
}

@Suite(
  "Ollama Live Network Smoke Tests",
  .tags(.liveNetwork),
  .enabled(
    if: OllamaLiveEnv.isEnabled,
    "Set RFM_LIVE_TESTS=1 and RFM_LIVE_OLLAMA_MODEL (optional RFM_LIVE_OLLAMA_BASE_URL, RFM_LIVE_OLLAMA_API_KEY) to run live Ollama smoke tests.",
  ),
)
struct OllamaLiveSmokeTests {
  @Test("Live Ollama listModels discovery smoke")
  func liveListModels() async throws {
    let models = try await OllamaLiveEnv.endpoint().listModels(retryPolicy: .disabled, maxPages: 1)
    #expect(!models.isEmpty)
  }

  @Test("Live Ollama Chat Completions preset smoke")
  func liveChatCompletions() async throws {
    let model = OpenAIChatCompletionsModel.ollama(
      id: try #require(OllamaLiveEnv.modelID),
      endpoint: try OllamaLiveEnv.endpoint(),
      options: .init(execution: .init(retryPolicy: .disabled)),
    )
    let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
    let response = try await session.respond(
      to: "Reply with the single word OK.",
      options: GenerationOptions(maximumResponseTokens: 1024),
    )
    #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }

  @Test("Live Ollama stateless Responses preset smoke")
  func liveResponsesStateless() async throws {
    let model = OpenAIResponsesModel.ollama(
      id: try #require(OllamaLiveEnv.modelID),
      endpoint: try OllamaLiveEnv.endpoint(transport: StatelessCompatibleLiveTransport()),
      options: .init(execution: .init(retryPolicy: .disabled)),
    )
    let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
    let response = try await session.respond(
      to: "Reply with the single word OK.",
      options: GenerationOptions(maximumResponseTokens: 1024),
    )
    #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }
}

@Suite(
  "vLLM Live Network Smoke Tests",
  .tags(.liveNetwork),
  .enabled(
    if: VLLMLiveEnv.isEnabled,
    "Set RFM_LIVE_TESTS=1 and RFM_LIVE_VLLM_MODEL (optional RFM_LIVE_VLLM_BASE_URL, RFM_LIVE_VLLM_API_KEY) to run live vLLM smoke tests.",
  ),
)
struct VLLMLiveSmokeTests {
  @Test("Live vLLM listModels discovery smoke")
  func liveListModels() async throws {
    let models = try await VLLMLiveEnv.endpoint().listModels(retryPolicy: .disabled, maxPages: 1)
    #expect(!models.isEmpty)
  }

  @Test("Live vLLM Chat Completions preset smoke")
  func liveChatCompletions() async throws {
    let model = OpenAIChatCompletionsModel.vLLM(
      id: try #require(VLLMLiveEnv.modelID),
      endpoint: try VLLMLiveEnv.endpoint(),
      options: .init(execution: .init(retryPolicy: .disabled)),
    )
    let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
    let response = try await session.respond(
      to: "Reply with the single word OK.",
      options: GenerationOptions(maximumResponseTokens: 1024),
    )
    #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }

  @Test("Live vLLM stateless Responses preset smoke")
  func liveResponsesStateless() async throws {
    let model = OpenAIResponsesModel.vLLM(
      id: try #require(VLLMLiveEnv.modelID),
      endpoint: try VLLMLiveEnv.endpoint(transport: StatelessCompatibleLiveTransport()),
      options: .init(execution: .init(retryPolicy: .disabled)),
    )
    let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
    let response = try await session.respond(
      to: "Reply with the single word OK.",
      options: GenerationOptions(maximumResponseTokens: 1024),
    )
    #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }
}
