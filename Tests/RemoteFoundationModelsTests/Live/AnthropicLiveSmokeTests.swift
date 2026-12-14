import Foundation
import FoundationModels
import Testing
import RemoteFoundationModels

@Generable
private struct Greeting {
  var greeting: String
}

private let environment = ProcessInfo.processInfo.environment
private let key = (environment["RFM_LIVE_ANTHROPIC_API_KEY"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

@Suite(
  "Anthropic live Messages and discovery", .tags(.liveNetwork),
  .enabled(if: environment["RFM_LIVE_TESTS"] == "1" && !key.isEmpty),
)
struct AnthropicLiveSmokeTests {
  private func model() throws -> AnthropicMessagesModel {
    let url = try #require(
      URL(string: environment["RFM_LIVE_ANTHROPIC_BASE_URL"] ?? AnthropicMessagesModel.defaultBaseURL.absoluteString))
    return AnthropicMessagesModel(
      modelID: environment["RFM_LIVE_ANTHROPIC_MODEL"] ?? "claude-sonnet-4-6",
      baseURL: url, authentication: .apiKey(key),
    )
  }

  @Test func textAndStructuredOutput() async throws {
    let session = LanguageModelSession(model: try model())
    let response = try await session.streamResponse(to: "Reply with one word: hello.").collect()
    #expect(!response.content.isEmpty)
    let structured = try await session.respond(to: "Return a short greeting.", generating: Greeting.self)
    #expect(!structured.content.greeting.isEmpty)
  }

  @Test func listModels() async throws {
    let model = try model()
    let models = try await ModelDiscoveryClient().listModels(
      baseURL: model.executorConfiguration.baseURL, protocol: .anthropic, authentication: model.authentication,
    )
    #expect(!models.isEmpty)
  }

  @Test func image() async throws {
    let session = LanguageModelSession(model: try model())
    let image = try makeLiveSmokeImage()
    let response = try await session.respond(
      to: Prompt {
        "Name the dominant color in one word."
        Attachment(image)
      })
    #expect(!response.content.isEmpty)
  }
}
