import Foundation
import FoundationModels
import Testing
import RemoteFoundationModels

private enum ResponsesGatewayLiveSmokeEnvironment {
  static var isEnabled: Bool {
    let env = ProcessInfo.processInfo.environment
    guard env["RFM_LIVE_TESTS"] == "1" else { return false }
    guard baseURL != nil else { return false }
    return !modelID.isEmpty
  }

  static var baseURL: URL? {
    let raw = (ProcessInfo.processInfo.environment["RFM_LIVE_RESPONSES_BASE_URL"] ?? "")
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

  static var modelID: String {
    (ProcessInfo.processInfo.environment["RFM_LIVE_RESPONSES_MODEL"] ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Uses only `RFM_LIVE_RESPONSES_API_KEY` (falling back to `.none` when unset/empty;
  /// never falls back to `RFM_LIVE_OPENAI_API_KEY`).
  static var authentication: RemoteAuthentication {
    let key = (ProcessInfo.processInfo.environment["RFM_LIVE_RESPONSES_API_KEY"] ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return key.isEmpty ? .none : .apiKey(key)
  }
}

@Suite(
  "OpenAI Responses Gateway Live Network Smoke Tests",
  .tags(.liveNetwork),
  .enabled(
    if: ResponsesGatewayLiveSmokeEnvironment.isEnabled,
    "Set RFM_LIVE_TESTS=1, RFM_LIVE_RESPONSES_BASE_URL, and RFM_LIVE_RESPONSES_MODEL (optional RFM_LIVE_RESPONSES_API_KEY) to run live Responses gateway smoke tests.",
  ),
)
struct ResponsesGatewayLiveSmokeTests {
  @Test("Live stateless Responses gateway smoke")
  func liveStatelessResponsesGateway() async throws {
    let baseURL = try #require(ResponsesGatewayLiveSmokeEnvironment.baseURL)
    let model = OpenAIResponsesModel(
      id: ResponsesGatewayLiveSmokeEnvironment.modelID,
      endpoint: .init(
        baseURL: baseURL,
        authentication: ResponsesGatewayLiveSmokeEnvironment.authentication,
        transport: StatelessLiveTransport(),
      ),
      options: .init(
        includesEncryptedReasoning: false,
        replaysItemIDs: false,
      ),
    )

    let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
    let response = try await session.respond(
      to: "Reply with the single word OK.",
      options: GenerationOptions(maximumResponseTokens: 1024),
    )
    #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }
}
