import CoreGraphics
import Foundation
import FoundationModels
import RemoteFoundationModels
import Testing
import UniformTypeIdentifiers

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
    let chatVariants: [OpenAIChatCompletionsModel.Options] = [
      .default,
      .init(imageEncoding: .losslessPNG),
      .init(structuredOutput: .jsonSchema(.init(strict: false))),
      .init(structuredOutput: .jsonObject),
      .init(tools: .init(schema: .init(strict: false))),
      .init(tools: .init(parallelToolCalls: false)),
      .init(audio: .init(voice: "alloy", format: .wav)),
      .init(audioReplay: .serverIDWhenUnexpired),
      .init(webSearch: .init()),
    ]
    let chatOptionConfigurations = chatVariants.map {
      OpenAIChatCompletionsModel(id: "sample", endpoint: first, options: $0).executorConfiguration
    }
    #expect(Set(chatOptionConfigurations).count == chatVariants.count)
    #expect(a.executorConfiguration != OpenAIResponsesModel(id: "other", endpoint: first).executorConfiguration)
    let variants: [OpenAIResponsesModel.Options] = [
      .default,
      .init(imageEncoding: .losslessPNG),
      .init(structuredOutput: .jsonSchema(.init(strict: false))),
      .init(structuredOutput: .jsonObject),
      .init(tools: .init(schema: .init(strict: false))),
      .init(tools: .init(parallelToolCalls: false)),
      .init(reasoningScope: .allTurns),
      .init(maxToolCalls: 4),
    ]
    let optionConfigurations = variants.map {
      OpenAIResponsesModel(id: "sample", endpoint: first, options: $0).executorConfiguration
    }
    let responsesWithSearch = OpenAIResponsesModel(id: "sample", endpoint: first, hostedTools: [.webSearch()])
    #expect(a.hostedTools.isEmpty)
    #expect(responsesWithSearch.hostedTools == [.webSearch()])
    let hostedToolConfigurations = [
      responsesWithSearch.executorConfiguration,
      OpenAIResponsesModel(
        id: "sample", endpoint: first, hostedTools: [.imageGeneration(.init(partialImages: 2))],
      ).executorConfiguration,
      OpenAIResponsesModel(
        id: "sample", endpoint: first,
        hostedTools: [
          .shell(
            .init(
              environment: .auto(
                memoryLimit: .fourGB,
                networkPolicy: .allowlist(allowedDomains: ["pypi.org"]),
                skills: [.reference(skillID: "skill_1")],
              )))
        ],
      ).executorConfiguration,
      OpenAIResponsesModel(
        id: "sample", endpoint: first,
        hostedTools: [.codeInterpreter(.init(container: .auto(networkPolicy: .disabled)))],
      ).executorConfiguration,
      OpenAIResponsesModel(
        id: "sample", endpoint: first,
        hostedTools: [
          .fileSearch(
            .init(
              vectorStoreIDs: ["vs_1"],
              filters: .equals(key: "category", value: .string("blog")),
              rankingOptions: .init(ranker: .auto, scoreThreshold: 0.5),
            ))
        ],
      ).executorConfiguration,
      OpenAIResponsesModel(
        id: "sample", endpoint: first,
        hostedTools: [
          .webSearch(
            .init(
              searchContentTypes: [.image, .text],
              imageSettings: .init(maxResults: 3, caption: true),
              returnTokenBudget: .unlimited,
            ))
        ],
      ).executorConfiguration,
    ]
    #expect(
      Set(optionConfigurations + hostedToolConfigurations).count == variants.count + hostedToolConfigurations.count)

    let geminiEndpoint = RemoteEndpoint.gemini(authentication: .none)
    let geminiDefault = GeminiInteractionsModel(id: "sample", endpoint: geminiEndpoint)
    let geminiWithSearch = GeminiInteractionsModel(
      id: "sample", endpoint: geminiEndpoint, hostedTools: [.googleSearch()],
    )
    #expect(geminiDefault.hostedTools.isEmpty)
    #expect(geminiWithSearch.hostedTools == [.googleSearch()])
    let geminiConfigs = [
      geminiDefault.executorConfiguration,
      geminiWithSearch.executorConfiguration,
      GeminiInteractionsModel(id: "sample", endpoint: geminiEndpoint, hostedTools: [.codeExecution])
        .executorConfiguration,
    ]
    #expect(Set(geminiConfigs).count == geminiConfigs.count)
  }

  @Test("Official OpenAI options expose only pure official protocol switches")
  func officialOptionsExposeOnlyOfficialSwitches() {
    let schemaFields = Set(Mirror(reflecting: OpenAIJSONSchemaOptions.default).children.compactMap(\.label))
    #expect(schemaFields == ["strict"])

    let chatFields = Set(Mirror(reflecting: OpenAIChatCompletionsModel.Options.default).children.compactMap(\.label))
    #expect(
      chatFields == [
        "execution", "imageEncoding", "structuredOutput", "tools", "audio", "audioReplay", "webSearch",
      ])

    let responsesFields = Set(Mirror(reflecting: OpenAIResponsesModel.Options.default).children.compactMap(\.label))
    #expect(
      responsesFields == [
        "execution", "imageEncoding", "structuredOutput", "tools", "reasoningScope", "maxToolCalls",
      ])
  }

  @Test("Omitted support selects file inputs by adapter, including on a custom gateway")
  func adapterFilePresets() async throws {
    let gateway = try #require(URL(string: "https://gateway.example.test"))
    let openAI = try RemoteEndpoint.openAI(baseURL: gateway, authentication: .none)
    let chat = OpenAIChatCompletionsModel(id: "sample", endpoint: openAI)
    let responses = OpenAIResponsesModel(id: "sample", endpoint: openAI)
    let gemini = GeminiInteractionsModel(
      id: "sample", endpoint: try .gemini(baseURL: gateway, authentication: .none),
    )
    #expect(chat.support == .openAIChatCompletions)
    #expect(responses.support == .openAIResponses)
    #expect(gemini.support == .geminiInteractions)
    guard #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
    let models: [any LanguageModel] = [chat, responses, gemini]
    for model in models {
      #expect(try await model.supportsDataAttachmentType(.plainText))
      #expect(try await model.supportsDataAttachmentType(.pdf))
    }
    for ext in ["doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "dotx", "ods", "odp"] {
      let type = try #require(UTType(filenameExtension: ext))
      #expect(try await chat.supportsDataAttachmentType(type) == false)
      #expect(try await responses.supportsDataAttachmentType(type) == !["dotx", "ods", "odp"].contains(ext))
      #expect(try await gemini.supportsDataAttachmentType(type))
    }
  }

  @Test("Models sharing options keep separate capabilities, file inputs, and executor identities")
  func sharedOptions() async throws {
    let endpoint = RemoteEndpoint.openAI(authentication: .none)
    let options = OpenAIResponsesModel.Options(imageEncoding: .losslessPNG)
    func model(_ support: ModelSupport) -> OpenAIResponsesModel {
      OpenAIResponsesModel(id: "sample", endpoint: endpoint, support: support, options: options)
    }
    let standard = OpenAIResponsesModel(id: "sample", endpoint: endpoint, options: options)
    let noFeatures = model(.init(capabilities: []))
    let textFiles = model(.init(fileInputs: [.utf8Text]))
    let files = model(.init(fileInputs: [.utf8Text, .document(.pdf)]))
    let reordered = model(
      .init(
        capabilities: [.reasoning, .toolCalling, .vision, .guidedGeneration],
        fileInputs: [.document(.pdf), .utf8Text],
      ))
    let configurations = [standard, noFeatures, textFiles, files].map(\.executorConfiguration)
    #expect(Set(configurations).count == configurations.count)
    #expect(files.executorConfiguration == reordered.executorConfiguration)
    #expect(!noFeatures.capabilities.contains(.vision))
    #expect(textFiles.capabilities.contains(.vision))
    if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
      #expect(try await standard.supportsDataAttachmentType(.plainText))
      #expect(try await noFeatures.supportsDataAttachmentType(.plainText) == false)
      #expect(try await textFiles.supportsDataAttachmentType(.plainText))
      #expect(try await textFiles.supportsDataAttachmentType(.pdf) == false)
      #expect(try await files.supportsDataAttachmentType(.pdf))
    }
  }

  @Test("Image encoding and PDF support cannot add vision", arguments: [false, true])
  func declaredCapabilities(pdfEnabled: Bool) async throws {
    let openAI = RemoteEndpoint.openAI(authentication: .none)
    let support = ModelSupport(
      capabilities: [.toolCalling, .reasoning], fileInputs: pdfEnabled ? [.document(.pdf)] : [],
    )
    let models: [any LanguageModel] = [
      OpenAIChatCompletionsModel(
        id: "test", endpoint: openAI, support: support, options: .init(imageEncoding: .losslessPNG),
      ),
      OpenAIResponsesModel(
        id: "test", endpoint: openAI, support: support, options: .init(imageEncoding: .losslessPNG),
      ),
      GeminiInteractionsModel(
        id: "test", endpoint: .gemini(authentication: .none), support: support,
        options: .init(imageEncoding: .losslessPNG),
      ),
    ]
    for model in models {
      #expect(!model.capabilities.contains(.vision))
      #expect(!model.capabilities.contains(.guidedGeneration))
      #expect(model.capabilities.contains(.reasoning))
      #expect(model.capabilities.contains(.toolCalling))
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        #expect(try await model.supportsDataAttachmentType(.png) == false)
        #expect(try await model.supportsDataAttachmentType(.pdf) == pdfEnabled)
      }
    }
  }

  @Test(
    "Direct requests cannot enable features missing from the executor's model support",
    arguments: [LanguageModelCapabilities.Capability.toolCalling, .guidedGeneration, .reasoning],
  )
  func executorCapabilities(_ feature: LanguageModelCapabilities.Capability) async throws {
    let endpoint = RemoteEndpoint.openAI(
      authentication: .apiKey {
        Issue.record("Unsupported capabilities must fail before authentication")
        throw CancellationError()
      },
      transport: ConsumerTransport(),
    )
    let model = OpenAIResponsesModel(id: "sample", endpoint: endpoint, support: .init(capabilities: []))
    let executor = try OpenAIResponsesModel.Executor(configuration: model.executorConfiguration)
    let tool = Transcript.ToolDefinition(
      name: "weather", description: "Forecast", parameters: ReadmeWeatherTool.Arguments.generationSchema,
    )
    let request = LanguageModelExecutorGenerationRequest(
      id: UUID(), transcript: Transcript(entries: [.prompt(.init(segments: [.text(.init(content: "Hi"))]))]),
      enabledTools: feature == .toolCalling ? [tool] : [],
      schema: feature == .guidedGeneration ? ReadmeReceiptSummary.generationSchema : nil,
      generationOptions: .init(), contextOptions: feature == .reasoning ? .init(reasoningLevel: .deep) : .init(),
      metadata: [:],
    )
    do {
      try await executor.respond(to: request, model: .init(id: model.id, endpoint: endpoint), streamingInto: .init())
      Issue.record("Expected the unsupported capability to be rejected")
    } catch LanguageModelError.unsupportedCapability(let error) {
      #expect(error.capability == feature)
    }
  }

  @Test("README model, discovery and session examples compile without importing test support")
  func readmeExamples() throws {
    let endpoint = RemoteEndpoint.openAI(authentication: .apiKey("test"))
    let support = ModelSupport(
      capabilities: [.vision, .guidedGeneration, .toolCalling],
      fileInputs: [.utf8Text, .document(.pdf)],
    )
    let execution = ExecutionPolicy(requestTimeout: .seconds(90), retryPolicy: .disabled)
    let responses = OpenAIResponsesModel(
      id: "gpt-5", endpoint: endpoint, support: support,
      options: .init(execution: execution, imageEncoding: .losslessPNG),
      tokenUsageObserver: { usage in
        _ = (usage.inputTokens, usage.outputTokens, usage.cachedInputTokens, usage.reasoningTokens)
      },
    )
    let chat = OpenAIChatCompletionsModel(id: "gpt-4.1", endpoint: endpoint)
    let geminiEndpoint = RemoteEndpoint.gemini(authentication: .apiKey { "test" })
    let gemini = GeminiInteractionsModel(
      id: "gemini-2.5-flash", endpoint: geminiEndpoint,
      options: GeminiInteractionsModel.Options(imageEncoding: .losslessPNG),
    )
    let proxy = OpenAIChatCompletionsModel(
      id: "gpt-4.1",
      endpoint: try .openAI(baseURL: #require(URL(string: "https://proxy.example.test/v1")), authentication: .none),
      options: OpenAIChatCompletionsModel.Options(
        structuredOutput: .jsonSchema(.init(strict: false)),
        tools: .init(schema: .init(strict: false), parallelToolCalls: false),
      ),
    )
    #expect(gemini.endpointURL.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
    #expect(proxy.endpointURL.absoluteString == "https://proxy.example.test/v1/chat/completions")
    #expect(responses.support.fileInputs.contains(.document(.pdf)))
    #expect(gemini.options.imageEncoding == .losslessPNG)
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
