import Foundation
import FoundationModels
import RemoteFoundationModels
import Testing

@Suite(
  "OpenAI Live Structured Outputs",
  .tags(.liveNetwork), .serialized,
  .enabled(if: OpenAILiveSmokeEnvironment.isEnabled),
)
struct OpenAIStructuredOutputLiveTests {
  private func session(chat: Bool) throws -> LanguageModelSession {
    let id = OpenAILiveSmokeEnvironment.modelID
    let endpoint = try OpenAILiveSmokeEnvironment.endpoint
    let execution = ExecutionPolicy(retryPolicy: .disabled)
    if chat {
      let model = OpenAIChatCompletionsModel(id: id, endpoint: endpoint, options: .init(execution: execution))
      return LanguageModelSession(model: model)
    }
    let model = OpenAIResponsesModel(id: id, endpoint: endpoint, options: .init(execution: execution))
    return LanguageModelSession(model: model)
  }

  @Test("Strict numeric answer", arguments: [true, false])
  func number(chat: Bool) async throws {
    let answer = try await session(chat: chat).respond(
      to: "What is 6 times 7?", generating: Double.self, options: OpenAILiveSmokeEnvironment.generationOptions,
    )
    #expect(answer.content == 42)
  }

  @Test("Strict string-array answer", arguments: [true, false])
  func colors(chat: Bool) async throws {
    let answer = try await session(chat: chat).respond(
      to: "List two colors", generating: [String].self, options: OpenAILiveSmokeEnvironment.generationOptions,
    )
    #expect(answer.content.count == 2)
    #expect(answer.content.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
  }
}
