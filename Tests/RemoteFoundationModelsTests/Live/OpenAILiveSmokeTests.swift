import CoreGraphics
import Foundation
import FoundationModels
import RemoteFoundationModels
import Testing

enum OpenAILiveSmokeEnvironment {
  static var isEnabled: Bool {
    let env = ProcessInfo.processInfo.environment
    guard env["RFM_LIVE_TESTS"] == "1" else { return false }
    let key = (env["RFM_LIVE_OPENAI_API_KEY"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return !key.isEmpty
  }

  private static var apiKey: String {
    (ProcessInfo.processInfo.environment["RFM_LIVE_OPENAI_API_KEY"] ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static var baseURL: URL {
    let raw = (ProcessInfo.processInfo.environment["RFM_LIVE_OPENAI_BASE_URL"] ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if !raw.isEmpty, let url = URL(string: raw) {
      return url
    }
    return RemoteEndpoint.openAIBaseURL
  }

  static var endpoint: OpenAIEndpoint {
    get throws { try endpoint(transport: HTTPTransports.shared) }
  }

  static func endpoint(transport: any HTTPTransport) throws -> OpenAIEndpoint {
    try RemoteEndpoint.openAI(baseURL: baseURL, authentication: .apiKey(apiKey), transport: transport)
  }

  private static let defaultModelID = "gpt-6-luna"

  static let modelID: String = {
    let raw = (ProcessInfo.processInfo.environment["RFM_LIVE_OPENAI_MODEL"] ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return raw.isEmpty ? defaultModelID : raw
  }()

  // Allow for Luna's reasoning tokens without raising the output limit for other models.
  static let generationOptions = GenerationOptions(maximumResponseTokens: modelID == defaultModelID ? 1024 : 16)

  static func makeSolidRedImage() throws -> CGImage {
    let cs = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let ctx = try #require(
      CGContext(
        data: nil,
        width: 64,
        height: 64,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
      ))
    ctx.setFillColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
    return try #require(ctx.makeImage())
  }
}

@Suite(
  "OpenAI Live Network Smoke Tests",
  .tags(.liveNetwork),
  .enabled(if: OpenAILiveSmokeEnvironment.isEnabled),
)
struct OpenAILiveSmokeTests {
  @Test("Live Chat Completions smoke")
  func liveChatCompletions() async throws {
    let model = try OpenAILiveSmokeEnvironment.endpoint.chatModel(id: OpenAILiveSmokeEnvironment.modelID)
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(
      to: "Reply with the single word OK.",
      options: OpenAILiveSmokeEnvironment.generationOptions,
    )
    #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }

  @Test("Live Responses stateless smoke")
  func liveResponses() async throws {
    let model = try OpenAILiveSmokeEnvironment.endpoint.responsesModel(id: OpenAILiveSmokeEnvironment.modelID)
    let session = LanguageModelSession(model: model)
    let response = try await session.respond(
      to: "Reply with the single word OK.",
      options: OpenAILiveSmokeEnvironment.generationOptions,
    )
    #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }

  @Test("Live OpenAI-compatible listModels smoke")
  func liveListModels() async throws {
    let models = try await OpenAILiveSmokeEnvironment.endpoint.listModels()
    #expect(!models.isEmpty)
  }

  @Test("Live OpenAI image attachment smoke")
  func liveImageAttachment() async throws {
    let model = try OpenAILiveSmokeEnvironment.endpoint.responsesModel(id: OpenAILiveSmokeEnvironment.modelID)
    let image = try OpenAILiveSmokeEnvironment.makeSolidRedImage()
    let session = LanguageModelSession(model: model)
    let prompt = Prompt {
      "What dominant color is this solid square? Reply with one word."
      Attachment(image).label("Color sample")
    }
    let response = try await session.respond(
      to: prompt,
      options: OpenAILiveSmokeEnvironment.generationOptions,
    )
    #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }
}
