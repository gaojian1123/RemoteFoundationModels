import CoreGraphics
import Foundation
import FoundationModels
import RemoteFoundationModels
import Testing

private struct ConsumerTransport: HTTPTransport {
  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    HTTPResponse(
      statusCode: 200,
      headers: HTTPHeaders(["Content-Type": "application/json"]),
      finalURL: request.url,
      chunks: AsyncThrowingStream {
        $0.yield(Data(#"{"data":["#.utf8))
        $0.yield(Data(#"{"id":"consumer-model"}]}"#.utf8))
        $0.finish()
      },
    )
  }
}

@Generable
private struct ReadmeReceiptSummary {
  @Guide(description: "Merchant name")
  var merchant: String

  @Guide(description: "Confidence score from 1 to 10", .range(1...10))
  var confidence: Int
}

private struct ReadmeWeatherTool: Tool {
  let name = "get_weather"
  let description = "Return the current weather for a city."

  @Generable
  struct Arguments {
    @Guide(description: "City name")
    var city: String
  }

  func call(arguments: Arguments) async throws -> String {
    "Sunny, 22°C in \(arguments.city)"
  }
}

@Suite("Single-import public interface")
struct PublicAPISurfaceTests {
  @Test("A send-only transport supplies a catalog whose identifiers work across model constructors")
  func consumerTransport() async throws {
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: ConsumerTransport())
    let models = try await endpoint.listModels(requestTimeout: .seconds(15), retryPolicy: .disabled)
    let selected = try #require(models.first)
    #expect(selected.id == "consumer-model")
    let model = OpenAIResponsesModel(id: selected.id, endpoint: endpoint)
    #expect(model.endpoint.baseURL == endpoint.baseURL)
    #expect(model.id == selected.id)
    #expect(model.endpointURL.absoluteString == "https://api.openai.com/v1/responses")
    #expect(OpenAIChatCompletionsModel(id: selected.id, endpoint: endpoint).endpointURL.path == "/v1/chat/completions")
  }

  @Test("Runtime credentials, headers, transports and observers do not participate in executor identity")
  func keylessConfigurations() throws {
    let first = RemoteEndpoint.openAI(authentication: .apiKey("test"), extraHeaders: ["X-Tenant": "a"])
    let second = try RemoteEndpoint.openAI(
      baseURL: first.baseURL, authentication: .headers { ["api-key": "other"] }, extraHeaders: ["X-Tenant": "b"],
      transport: ConsumerTransport(),
    )
    let a = OpenAIResponsesModel(id: "sample", endpoint: first, tokenUsageObserver: { _ in })
    let b = OpenAIResponsesModel(id: "sample", endpoint: second)
    #expect(Set([a.executorConfiguration, b.executorConfiguration]).count == 1)
    #expect(
      OpenAIChatCompletionsModel(id: "sample", endpoint: first).executorConfiguration
        == OpenAIChatCompletionsModel(id: "sample", endpoint: second).executorConfiguration)
    #expect(a.executorConfiguration != OpenAIResponsesModel(id: "other", endpoint: first).executorConfiguration)
    let variants: [OpenAIResponsesModel.Options] = [
      .default,
      .init(structuredOutput: .jsonSchema(.init(strict: false))),
      .init(structuredOutput: .jsonSchema(.init(constraintEncoding: .descriptionHints))),
      .init(structuredOutput: .jsonSchema(.init(strict: false, constraintEncoding: .descriptionHints))),
      .init(structuredOutput: .jsonObject),
      .init(tools: .init(schema: .init(strict: false))),
      .init(tools: .init(schema: .init(constraintEncoding: .descriptionHints))),
    ]
    let configurations = variants.map {
      OpenAIResponsesModel(id: "sample", endpoint: first, options: $0).executorConfiguration
    }
    #expect(Set(configurations).count == variants.count)
  }

  @Test("README model, discovery and session examples compile without importing test support")
  func readmeExamples() throws {
    let endpoint = RemoteEndpoint.openAI(authentication: .apiKey("test"))
    let attachments = AttachmentPolicy(pdfAttachments: .default)
    let responses = OpenAIResponsesModel(
      id: "gpt-5", endpoint: endpoint,
      options: OpenAIResponsesModel.Options(attachments: attachments),
      tokenUsageObserver: { usage in
        _ = (usage.inputTokens, usage.outputTokens, usage.cachedInputTokens, usage.reasoningTokens)
      },
    )
    let chat = OpenAIChatCompletionsModel(id: "gpt-4.1", endpoint: endpoint)
    let geminiEndpoint = RemoteEndpoint.gemini(authentication: .apiKey { "test" })
    let gemini = GeminiInteractionsModel(
      id: "gemini-2.5-flash", endpoint: geminiEndpoint,
      options: GeminiInteractionsModel.Options(attachments: attachments),
    )
    let local = OpenAIChatCompletionsModel(
      id: "qwen3:8b",
      endpoint: try .openAI(baseURL: #require(URL(string: "http://localhost:11434/v1")), authentication: .none),
      options: OpenAIChatCompletionsModel.Options(
        structuredOutput: .jsonSchema(.init(constraintEncoding: .descriptionHints)),
        tools: .init(schema: .init(strict: false)),
        compatibility: .init(extractsTaggedReasoning: true),
      ),
    )
    #expect(gemini.endpointURL.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
    #expect(local.endpointURL.absoluteString == "http://localhost:11434/v1/chat/completions")
    #expect(responses.options.attachments.pdfAttachments == .default)
    #expect(chat.capabilities.contains(.toolCalling))

    let responsesSession = LanguageModelSession(model: responses, instructions: "Answer concisely.")
    let chatSession = LanguageModelSession(model: chat)
    let geminiSession = LanguageModelSession(model: gemini, instructions: "Answer concisely.")
    let toolSession = LanguageModelSession(model: responses, tools: [ReadmeWeatherTool()])
    // Compile-check the session calls without performing network I/O.
    let _: @Sendable (CGImage) async throws -> Void = { cgImage in
      try await responsesSession.respond(to: Prompt("Summarize the latest meeting notes."))
      for try await snapshot in chatSession.streamResponse(to: Prompt("Write a haiku about Swift.")) {
        _ = snapshot.content
      }
      try await geminiSession.respond(
        to: Prompt("Explain structured concurrency in one paragraph."),
        contextOptions: ContextOptions(reasoningLevel: .moderate),
      )
      let prompt = Prompt("Extract the merchant from: Blue Bottle Coffee, $6.50.")
      let structured = try await responsesSession.respond(to: prompt, generating: ReadmeReceiptSummary.self)
      _ = (structured.content.merchant, structured.content.confidence)
      for try await partial in responsesSession.streamResponse(to: prompt, generating: ReadmeReceiptSummary.self) {
        _ = partial.content.merchant
      }
      try await toolSession.respond(to: "What's the weather in Tokyo?")
      let imagePrompt = Prompt {
        "Extract line items from this receipt."
        Attachment(cgImage).label("Receipt photo")
      }
      try await chatSession.respond(to: imagePrompt)
      _ = try await endpoint.listModels()
      _ = try await geminiEndpoint.listModels()
    }
  }
}
