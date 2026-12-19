import CoreGraphics
import Foundation
import FoundationModels
import Testing
import RemoteFoundationModels

private enum GeminiLiveSmokeEnv {
  static var isEnabled: Bool {
    let env = ProcessInfo.processInfo.environment
    guard env["RFM_LIVE_TESTS"] == "1" else { return false }
    guard let key = env["RFM_LIVE_GEMINI_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
      !key.isEmpty
    else {
      return false
    }
    return true
  }

  static var apiKey: String {
    ProcessInfo.processInfo.environment["RFM_LIVE_GEMINI_API_KEY"]?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  static var modelID: String {
    let custom = ProcessInfo.processInfo.environment["RFM_LIVE_GEMINI_MODEL"]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return (custom?.isEmpty == false) ? custom! : "gemini-2.5-flash"
  }

  static var baseURL: URL {
    if let raw = ProcessInfo.processInfo.environment["RFM_LIVE_GEMINI_BASE_URL"]?
      .trimmingCharacters(in: .whitespacesAndNewlines),
      !raw.isEmpty,
      let url = URL(string: raw)
    {
      return url
    }
    return RemoteEndpoint.geminiBaseURL
  }
}

@Generable
private struct LiveSmokeGreeting {
  @Guide(description: "Short greeting word such as hello")
  var greeting: String
}

@Suite(
  "Gemini Live Network Smoke Tests",
  .tags(.liveNetwork),
  .enabled(
    if: GeminiLiveSmokeEnv.isEnabled,
    "Set RFM_LIVE_TESTS=1 and RFM_LIVE_GEMINI_API_KEY to run live Gemini smoke tests.",
  ),
)
struct GeminiLiveSmokeTests {
  @Test("GeminiInteractionsModel streams text and structured output with store: false")
  func interactionsTextAndStructuredOutput() async throws {
    let model = GeminiInteractionsModel(
      id: GeminiLiveSmokeEnv.modelID,
      endpoint: .init(
        baseURL: GeminiLiveSmokeEnv.baseURL,
        authentication: .apiKey(GeminiLiveSmokeEnv.apiKey),
        transport: StatelessLiveTransport(),
      ),
      options: .init(
        apiVersion: .v1beta,
        thinkingSummaries: .none,
      ),
    )

    let session = LanguageModelSession(model: model, instructions: "Respond concisely.")
    let reply = try await session.respond(to: Prompt("Reply with one word: pong"))
    #expect(!reply.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

    let structured = try await session.respond(
      to: Prompt("Return a JSON greeting."),
      generating: LiveSmokeGreeting.self,
    )
    #expect(!structured.content.greeting.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }

  @Test("RemoteEndpoint lists Gemini native models via /v1beta/models")
  func listModelsGeminiNative() async throws {
    let endpoint = RemoteEndpoint(
      baseURL: GeminiLiveSmokeEnv.baseURL,
      authentication: .apiKey(GeminiLiveSmokeEnv.apiKey),
    )
    let models = try await endpoint.listModels(for: .geminiNative(apiVersion: .v1beta))
    #expect(!models.isEmpty)
    #expect(models.allSatisfy { !$0.id.hasPrefix("models/") })
  }

  @Test("GeminiInteractionsModel encodes and describes a native CGImage attachment with cache_control: off")
  func nativeImageAttachment() async throws {
    let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let ctx = try #require(
      CGContext(
        data: nil,
        width: 128,
        height: 128,
        bitsPerComponent: 8,
        bytesPerRow: 128 * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
      ))
    ctx.setFillColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
    let redSquare = try #require(ctx.makeImage())

    let model = GeminiInteractionsModel(
      id: GeminiLiveSmokeEnv.modelID,
      endpoint: .init(
        baseURL: GeminiLiveSmokeEnv.baseURL,
        authentication: .apiKey(GeminiLiveSmokeEnv.apiKey),
        transport: StatelessLiveTransport(expectsGeminiImage: true),
      ),
      options: .init(
        apiVersion: .v1beta,
        cacheControl: .off,
        thinkingSummaries: .none,
        imageResolution: .high,
      ),
    )

    let session = LanguageModelSession(model: model)
    let prompt = Prompt {
      "What solid color is this square? Answer in one word."
      Attachment(redSquare).label("Color sample")
    }
    let response = try await session.respond(to: prompt)
    #expect(!response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }
}
