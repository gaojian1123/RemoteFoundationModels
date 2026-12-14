import Foundation
import FoundationModels
import Testing
import RemoteFoundationModels

private let environment = ProcessInfo.processInfo.environment

@Suite(
  "Explicit Responses gateway only", .tags(.liveNetwork),
  .enabled(
    if: environment["RFM_LIVE_TESTS"] == "1"
      && environment["RFM_LIVE_RESPONSES_BASE_URL"] != nil && environment["RFM_LIVE_RESPONSES_MODEL"] != nil),
)
struct ResponsesGatewayLiveSmokeTests {
  @Test func statelessResponses() async throws {
    let url = try #require(environment["RFM_LIVE_RESPONSES_BASE_URL"].flatMap { URL(string: $0) })
    let modelID = try #require(environment["RFM_LIVE_RESPONSES_MODEL"])
    let key = (environment["RFM_LIVE_RESPONSES_API_KEY"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let model = OpenAIResponsesModel(
      baseURL: url, modelID: modelID, authentication: key.isEmpty ? .none : .apiKey(key),
      options: .init(compatibilityPolicy: .adaptive),
    )
    let session = LanguageModelSession(model: model)
    let reply = try await session.streamResponse(to: "Reply with the single word OK.").collect()
    #expect(!reply.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }
}
