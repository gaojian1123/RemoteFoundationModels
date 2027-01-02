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
  @Test("Invalid voice and speech overrides fail before credential lookup")
  func invalidTurnOverrides() async throws {
    let auth = RemoteAuthentication.apiKey {
      Issue.record("Invalid overrides must fail before authentication")
      throw CancellationError()
    }
    let chat = RemoteEndpoint.openAI(authentication: auth, transport: ConsumerTransport()).chatModel(id: "m")
    let audio = OpenAIChatCompletionsModel.TurnControls(audio: .set(.init(voice: " \t")))
    await #expect {
      _ = try await LanguageModelSession(model: chat).respond(to: "Speak", metadata: audio.requestMetadata)
    } throws: { error in
      guard case RemoteModelError.invalidRequest = error else { return false }
      return true
    }

    let gemini = RemoteEndpoint.gemini(authentication: auth, transport: ConsumerTransport()).interactionsModel(id: "m")
    {
      $0.responseFormats = [.text]
    }
    let invalid: [GeminiInteractionsModel.TurnControls] = [
      .init(speechConfig: .set(.voices([.init(voice: "Kore")]))),
      .init(responseFormats: .set([.audio]), speechConfig: .set(.voices([.init(voice: "")]))),
      .init(responseFormats: .set([.audio]), speechConfig: .set(.speakers([.init(speaker: "\n", voice: "Puck")]))),
    ]
    for controls in invalid {
      await #expect {
        _ = try await LanguageModelSession(model: gemini).respond(to: "Speak", metadata: controls.requestMetadata)
      } throws: { error in
        guard case RemoteModelError.invalidRequest = error else { return false }
        return true
      }
    }
  }

  @Test("Native required tool mode rejects turns without local or hosted tools before authentication")
  func requiredToolWithoutTools() async throws {
    let auth = RemoteAuthentication.apiKey {
      Issue.record("An impossible tool requirement must fail before authentication")
      throw CancellationError()
    }
    let openAI = RemoteEndpoint.openAI(authentication: auth, transport: ConsumerTransport())
    let gemini = RemoteEndpoint.gemini(authentication: auth, transport: ConsumerTransport())
    let sessions = [
      LanguageModelSession(model: openAI.chatModel(id: "m")),
      LanguageModelSession(model: openAI.responsesModel(id: "m")),
      LanguageModelSession(model: gemini.interactionsModel(id: "m")),
    ]
    for session in sessions {
      await #expect {
        _ = try await session.respond(to: "Use a tool", options: .init(toolCallingMode: .required))
      } throws: { error in
        guard case RemoteModelError.invalidRequest = error else { return false }
        return true
      }
    }
  }

  @Test("A send-only transport supplies a catalog whose identifiers work across endpoint model factories")
  func consumerTransport() async throws {
    func discover<API: OpenAICompatibleAPI>(
      _ endpoint: RemoteEndpoint<API>
    ) async throws -> [DiscoveredModel] {
      try await endpoint.listModels(requestTimeout: .seconds(15), retryPolicy: .disabled)
    }

    let endpoint: OpenAIEndpoint = .openAI(authentication: .none, transport: ConsumerTransport())
    let models = try await discover(endpoint)
    let selected = try #require(models.first)
    #expect(selected.id == "consumer-model")
    let model = endpoint.responsesModel(id: selected.id)
    #expect(model.baseURL == endpoint.baseURL)
    #expect(model.id == selected.id)
    #expect(model.endpointURL.absoluteString == "https://api.openai.com/v1/responses")
    #expect(endpoint.chatModel(id: selected.id).endpointURL.path == "/v1/chat/completions")
  }

  @Test(
    "Official endpoint factories forward Options via @dynamicMemberLookup and configure observers in one closure"
  )
  func endpointInoutOptionsPreserveDefaults() {
    let openAI = RemoteEndpoint.openAI(authentication: .none)
    let chat = openAI.chatModel(id: "gpt-6-luna") {
      #expect($0.execution.retryPolicy == .default)
      $0.execution.retryPolicy = .disabled
      $0.tokenUsageObserver = { _ in }
    }
    #expect(chat.options.execution.retryPolicy == .disabled)
    #expect(chat.options.execution.requestTimeout == ExecutionPolicy.default.requestTimeout)
    #expect(chat.options.structuredOutput == .default)
    #expect(chat.options.tools.schema.strict)
    #expect(chat.baseURL == RemoteEndpoint.openAIBaseURL)

    let responses = openAI.responsesModel(id: "gpt-6.2-sol") {
      $0.maxToolCalls = 3
    }
    #expect(responses.options.maxToolCalls == 3)
    #expect(responses.options.reasoningScope == .currentTurn)
    #expect(responses.options.structuredOutput == .default)
    #expect(responses.baseURL == RemoteEndpoint.openAIBaseURL)

    let gemini = RemoteEndpoint.gemini(apiVersion: .v1, authentication: .none)
    let interactions = gemini.interactionsModel(id: "gemini-3.5-flash-lite") {
      $0.maxContinuations = 0
      $0.tokenUsageObserver = { _ in }
    }
    #expect(interactions.options.maxContinuations == 0)
    #expect(interactions.options.thinkingSummaries == .auto)
    #expect(interactions.options.cacheWrites == .providerDefault)
    #expect(interactions.baseURL == RemoteEndpoint.geminiBaseURL)
    #expect(interactions.apiVersion == .v1)
  }

  @Test("Runtime credentials, headers, transports and observers do not participate in executor identity")
  func keylessConfigurations() throws {
    let first = RemoteEndpoint.openAI(authentication: .apiKey("test"), extraHeaders: ["X-Tenant": "a"])
    let second = try RemoteEndpoint.openAI(
      baseURL: first.baseURL, authentication: .headers { ["api-key": "other"] }, extraHeaders: ["X-Tenant": "b"],
      transport: ConsumerTransport(),
    )
    let a = first.responsesModel(id: "sample") { $0.tokenUsageObserver = { _ in } }
    let b = second.responsesModel(id: "sample")
    #expect(Set([a.executorConfiguration, b.executorConfiguration]).count == 1)
    #expect(
      first.chatModel(id: "sample").executorConfiguration
        == second.chatModel(id: "sample").executorConfiguration)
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
    let chatOptionConfigurations = chatVariants.map { variant in
      first.chatModel(id: "sample") { $0.options = variant }.executorConfiguration
    }
    #expect(Set(chatOptionConfigurations).count == chatVariants.count)
    #expect(a.executorConfiguration != first.responsesModel(id: "other").executorConfiguration)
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
    let optionConfigurations = variants.map { variant in
      first.responsesModel(id: "sample") { $0.options = variant }.executorConfiguration
    }
    let responsesWithSearch = first.responsesModel(id: "sample", hostedTools: [.webSearch()])
    #expect(a.hostedTools.isEmpty)
    #expect(responsesWithSearch.hostedTools == [.webSearch()])
    let hostedToolConfigurations = [
      responsesWithSearch.executorConfiguration,
      first.responsesModel(
        id: "sample", hostedTools: [.imageGeneration(.init(partialImages: 2))],
      ).executorConfiguration,
      first.responsesModel(
        id: "sample",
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
      first.responsesModel(
        id: "sample",
        hostedTools: [.codeInterpreter(.init(container: .auto(networkPolicy: .disabled)))],
      ).executorConfiguration,
      first.responsesModel(
        id: "sample",
        hostedTools: [
          .fileSearch(
            .init(
              vectorStoreIDs: ["vs_1"],
              filters: .equals(key: "category", value: .string("blog")),
              rankingOptions: .init(ranker: .auto, scoreThreshold: 0.5),
            ))
        ],
      ).executorConfiguration,
      first.responsesModel(
        id: "sample",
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
    let geminiDefault = geminiEndpoint.interactionsModel(id: "sample")
    let geminiWithSearch = geminiEndpoint.interactionsModel(
      id: "sample", hostedTools: [.googleSearch()],
    )
    #expect(geminiDefault.hostedTools.isEmpty)
    #expect(geminiDefault.baseURL == geminiEndpoint.baseURL)
    #expect(geminiDefault.apiVersion == .v1beta)
    #expect(geminiWithSearch.hostedTools == [.googleSearch()])
    let geminiConfigs = [
      geminiDefault.executorConfiguration,
      geminiWithSearch.executorConfiguration,
      geminiEndpoint.interactionsModel(id: "sample", hostedTools: [.codeExecution]).executorConfiguration,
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
    let chat = openAI.chatModel(id: "sample")
    let responses = openAI.responsesModel(id: "sample")
    let gemini = try RemoteEndpoint.gemini(baseURL: gateway, authentication: .none).interactionsModel(id: "sample")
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
    let configureModel: (inout RemoteModelConfiguration<OpenAIResponsesModel.Options>) -> Void = {
      $0.imageEncoding = .losslessPNG
    }
    func model(_ support: ModelSupport) -> OpenAIResponsesModel {
      endpoint.responsesModel(id: "sample", support: support, configure: configureModel)
    }
    let standard = endpoint.responsesModel(id: "sample", configure: configureModel)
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
    let gemini = RemoteEndpoint.gemini(authentication: .none)
    let support = ModelSupport(
      capabilities: [.toolCalling, .reasoning], fileInputs: pdfEnabled ? [.document(.pdf)] : [],
    )
    let models: [any LanguageModel] = [
      openAI.chatModel(id: "test", support: support) { $0.imageEncoding = .losslessPNG },
      openAI.responsesModel(id: "test", support: support) { $0.imageEncoding = .losslessPNG },
      gemini.interactionsModel(id: "test", support: support) { $0.imageEncoding = .losslessPNG },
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
    let model = endpoint.responsesModel(id: "sample", support: .init(capabilities: []))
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
      try await executor.respond(to: request, model: endpoint.responsesModel(id: model.id), streamingInto: .init())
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
    let responses = endpoint.responsesModel(id: "gpt-5", support: support) {
      $0.execution = ExecutionPolicy(requestTimeout: .seconds(90), retryPolicy: .disabled)
      $0.imageEncoding = .losslessPNG
      $0.tokenUsageObserver = { usage in
        _ = (usage.inputTokens, usage.outputTokens, usage.cachedInputTokens, usage.reasoningTokens)
      }
    }
    let chat = endpoint.chatModel(id: "gpt-4.1")
    let geminiEndpoint = RemoteEndpoint.gemini(authentication: .apiKey { "test" })
    let gemini = geminiEndpoint.interactionsModel(id: "gemini-2.5-flash") {
      $0.imageEncoding = .losslessPNG
    }
    let proxyEndpoint = try RemoteEndpoint.openAI(
      baseURL: #require(URL(string: "https://proxy.example.test/v1")),
      authentication: .none,
    )
    let proxy = proxyEndpoint.chatModel(id: "gpt-4.1") {
      $0.structuredOutput = .jsonSchema(.init(strict: false))
      $0.tools.schema.strict = false
      $0.tools.parallelToolCalls = false
    }
    let openRouter = RemoteEndpoint.openRouter(
      authentication: .apiKey("test"),
      referer: "https://myapp.example",
      title: "MyApp",
    )
    let routedModel = openRouter.responsesModel(
      id: OpenRouter.RoutingVariant.nitro.applying(to: "openai/gpt-6.2-sol")
    ) {
      $0.openRouter.provider = .init(zdr: true, sort: .latency)
      $0.responseMetadataObserver = { metadata in
        _ = (metadata.provider, metadata.billedCost, metadata.servedModelID)
      }
    }
    let deepSeek = RemoteEndpoint.deepSeek(authentication: .apiKey("test")).chatModel(id: "deepseek-flash")
    let ollama = RemoteEndpoint.ollama().chatModel(id: "qwen3:8b")
    #expect(routedModel.id == "openai/gpt-6.2-sol:nitro")
    #expect(routedModel.openRouterOptions?.provider?.zdr == true)
    #expect(deepSeek.endpointURL.absoluteString == "https://api.deepseek.com/chat/completions")
    #expect(ollama.endpointURL.absoluteString == "http://localhost:11434/v1/chat/completions")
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
