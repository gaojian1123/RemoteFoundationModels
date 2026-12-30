import Foundation
import FoundationModels
import RemoteFoundationModels
import Testing

private struct SurfaceTransport: HTTPTransport {
  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    HTTPResponse(
      statusCode: 200,
      headers: HTTPHeaders(["Content-Type": "application/json"]),
      finalURL: request.url,
      chunks: AsyncThrowingStream {
        $0.yield(Data(#"{"data":[{"id":"gateway-model"}]}"#.utf8))
        $0.finish()
      },
    )
  }
}

@Suite("OpenAI-compatible single-import public surface")
struct OpenAICompatiblePublicSurfaceTests {
  private func discover<API: OpenAICompatibleAPI>(
    _ endpoint: RemoteEndpoint<API>
  ) async throws -> (baseURL: URL, modelIDs: [String]) {
    let models = try await endpoint.listModels(requestTimeout: .seconds(15), retryPolicy: .disabled)
    return (endpoint.baseURL, models.map(\.id))
  }

  @Test("Single import exposes shared core types, official OpenAI models, and non-generic interop")
  func singleImportAndNonGenericInterop() async throws {
    let gatewayURL = try #require(URL(string: "https://gateway.example.test/v1"))
    let endpoint = try RemoteEndpoint.openAI(
      baseURL: gatewayURL,
      authentication: .none,
      transport: SurfaceTransport(),
    )
    let discovered = try await endpoint.listModels(requestTimeout: .seconds(15), retryPolicy: .disabled)
    let modelID = try #require(discovered.first?.id)
    #expect(modelID == "gateway-model")

    let officialChat = endpoint.chatModel(id: modelID)
    let compatibleChat = endpoint.compatibleChatModel(id: modelID) {
      $0.compatible.usesLegacyMaxTokens = true
      $0.compatible.includesStreamUsage = false
      $0.compatible.extractsTaggedReasoning = true
    }
    let chatModels: [OpenAIChatCompletionsModel] = [officialChat, compatibleChat]
    #expect(chatModels.count == 2)
    #expect(chatModels[0].baseURL == gatewayURL)
    #expect(chatModels[0].endpointURL.absoluteString == "https://gateway.example.test/v1/chat/completions")
    #expect(chatModels[0].compatibleOptions == nil)
    #expect(chatModels[1].baseURL == gatewayURL)
    #expect(chatModels[1].endpointURL.absoluteString == "https://gateway.example.test/v1/chat/completions")
    #expect(
      chatModels[1].compatibleOptions
        == .init(usesLegacyMaxTokens: true, includesStreamUsage: false, extractsTaggedReasoning: true))

    let officialResponses = endpoint.responsesModel(id: modelID)
    let compatibleResponses = endpoint.compatibleResponsesModel(id: modelID) {
      $0.compatible.requestsEncryptedReasoning = true
      $0.compatible.schema.outputConstraintEncoding = .descriptionHints
      $0.compatible.schema.wrapsNonObjectRoots = false
    }
    let responsesModels: [OpenAIResponsesModel] = [officialResponses, compatibleResponses]
    #expect(responsesModels.count == 2)
    #expect(responsesModels[0].baseURL == gatewayURL)
    #expect(responsesModels[0].endpointURL.absoluteString == "https://gateway.example.test/v1/responses")
    #expect(responsesModels[0].compatibleOptions == nil)
    #expect(responsesModels[1].baseURL == gatewayURL)
    #expect(responsesModels[1].endpointURL.absoluteString == "https://gateway.example.test/v1/responses")
    #expect(
      responsesModels[1].compatibleOptions
        == .init(
          requestsEncryptedReasoning: true,
          schema: .init(outputConstraintEncoding: .descriptionHints, wrapsNonObjectRoots: false),
        ))
  }

  @Test("Distinct OpenAICompatibleAPI endpoint types interoperate generically and expose model baseURL and endpointURL")
  func distinctTypedEndpointsGenericInteropAndURLReadBack() async throws {
    let transport = SurfaceTransport()
    let openAI: OpenAIEndpoint = .openAI(authentication: .apiKey("k-oa"), transport: transport)
    let gemini: GeminiEndpoint = .gemini(apiVersion: .v1, authentication: .apiKey("k-gm"), transport: transport)
    let openRouter: RemoteEndpoint<OpenRouterAPI> = OpenRouterEndpoint.openRouter(
      authentication: .apiKey("k-or"), transport: transport,
    )
    let deepSeek: RemoteEndpoint<DeepSeekAPI> = DeepSeekEndpoint.deepSeek(
      authentication: .apiKey("k-ds"), transport: transport,
    )
    let ollama: RemoteEndpoint<OllamaAPI> = OllamaEndpoint.ollama(transport: transport)
    let vLLM: RemoteEndpoint<VLLMAPI> = VLLMEndpoint.vLLM(transport: transport)

    #expect(gemini.baseURL == RemoteEndpoint.geminiBaseURL)
    #expect(gemini.apiVersion == .v1)
    let geminiModel = gemini.interactionsModel(id: "gemini-3.5-flash-lite")
    #expect(geminiModel.baseURL == RemoteEndpoint.geminiBaseURL)
    #expect(geminiModel.apiVersion == .v1)
    #expect(geminiModel.endpointURL.absoluteString == "https://generativelanguage.googleapis.com/v1/interactions")

    let openAIDiscovery = try await discover(openAI)
    let openRouterDiscovery = try await discover(openRouter)
    let deepSeekDiscovery = try await discover(deepSeek)
    let ollamaDiscovery = try await discover(ollama)
    let vLLMDiscovery = try await discover(vLLM)

    #expect(openAIDiscovery.baseURL == RemoteEndpoint.openAIBaseURL)
    #expect(openRouterDiscovery.baseURL == RemoteEndpoint.openRouterBaseURL)
    #expect(deepSeekDiscovery.baseURL == RemoteEndpoint.deepSeekBaseURL)
    #expect(ollamaDiscovery.baseURL == RemoteEndpoint.ollamaBaseURL)
    #expect(vLLMDiscovery.baseURL == RemoteEndpoint.vLLMBaseURL)
    for ids in [
      openAIDiscovery.modelIDs,
      openRouterDiscovery.modelIDs,
      deepSeekDiscovery.modelIDs,
      ollamaDiscovery.modelIDs,
      vLLMDiscovery.modelIDs,
    ] {
      #expect(ids == ["gateway-model"])
    }

    let openAIChat = openAI.chatModel(id: "gpt-6-luna")
    let openAICompatChat = openAI.compatibleChatModel(id: "compat")
    let openRouterChat = openRouter.chatModel(id: "openai/gpt-5.2")
    let deepSeekChat = deepSeek.chatModel(id: "deepseek-flash")
    let ollamaChat = ollama.chatModel(id: "qwen3:8b")
    let vLLMChat = vLLM.chatModel(id: "Qwen/Qwen3-8B")

    #expect(openAIChat.baseURL == RemoteEndpoint.openAIBaseURL)
    #expect(openAIChat.endpointURL.absoluteString == "https://api.openai.com/v1/chat/completions")
    #expect(openAICompatChat.baseURL == RemoteEndpoint.openAIBaseURL)
    #expect(openAICompatChat.endpointURL.absoluteString == "https://api.openai.com/v1/chat/completions")
    #expect(openRouterChat.baseURL == RemoteEndpoint.openRouterBaseURL)
    #expect(openRouterChat.endpointURL.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
    #expect(deepSeekChat.baseURL == RemoteEndpoint.deepSeekBaseURL)
    #expect(deepSeekChat.endpointURL.absoluteString == "https://api.deepseek.com/chat/completions")
    #expect(ollamaChat.baseURL == RemoteEndpoint.ollamaBaseURL)
    #expect(ollamaChat.endpointURL.absoluteString == "http://localhost:11434/v1/chat/completions")
    #expect(vLLMChat.baseURL == RemoteEndpoint.vLLMBaseURL)
    #expect(vLLMChat.endpointURL.absoluteString == "http://localhost:8000/v1/chat/completions")

    let openAIResponses = openAI.responsesModel(id: "gpt-6-luna")
    let openAICompatResponses = openAI.compatibleResponsesModel(id: "compat")
    let openRouterResponses = openRouter.responsesModel(id: "openai/gpt-5.2")
    let deepSeekResponses = deepSeek.responsesModel(id: "deepseek-flash")
    let ollamaResponses = ollama.responsesModel(id: "qwen3:8b")
    let vLLMResponses = vLLM.responsesModel(id: "Qwen/Qwen3-8B")

    #expect(openAIResponses.baseURL == RemoteEndpoint.openAIBaseURL)
    #expect(openAIResponses.endpointURL.absoluteString == "https://api.openai.com/v1/responses")
    #expect(openAICompatResponses.baseURL == RemoteEndpoint.openAIBaseURL)
    #expect(openAICompatResponses.endpointURL.absoluteString == "https://api.openai.com/v1/responses")
    #expect(openRouterResponses.baseURL == RemoteEndpoint.openRouterBaseURL)
    #expect(openRouterResponses.endpointURL.absoluteString == "https://openrouter.ai/api/v1/responses")
    #expect(deepSeekResponses.baseURL == RemoteEndpoint.deepSeekBaseURL)
    #expect(deepSeekResponses.endpointURL.absoluteString == "https://api.deepseek.com/responses")
    #expect(ollamaResponses.baseURL == RemoteEndpoint.ollamaBaseURL)
    #expect(ollamaResponses.endpointURL.absoluteString == "http://localhost:11434/v1/responses")
    #expect(vLLMResponses.baseURL == RemoteEndpoint.vLLMBaseURL)
    #expect(vLLMResponses.endpointURL.absoluteString == "http://localhost:8000/v1/responses")
  }

  @Test(
    "Single configure closure supports @dynamicMemberLookup forwarding, whole options assignment, namespace separation, and preset preservation"
  )
  func configureClosureErgonomicsAndDynamicMemberLookup() {
    let openAI = RemoteEndpoint.openAI(authentication: .apiKey("k-oa"))
    let openRouter = RemoteEndpoint.openRouter(authentication: .apiKey("k-or"))
    let deepSeek = RemoteEndpoint.deepSeek(authentication: .apiKey("k-ds"))
    let ollama = RemoteEndpoint.ollama()
    let vLLM = RemoteEndpoint.vLLM()

    // RemoteModelConfiguration: @dynamicMemberLookup read/write forwarding + whole options assignment + observer.
    let oaOfficialChat = openAI.chatModel(id: "gpt-6-luna") {
      #expect($0.execution.retryPolicy == OpenAIChatCompletionsModel.Options.default.execution.retryPolicy)
      $0.execution.retryPolicy = .disabled
      #expect($0.execution.retryPolicy == .disabled)
      #expect($0.options.execution.retryPolicy == .disabled)
      $0.tokenUsageObserver = { _ in }
    }
    #expect(oaOfficialChat.options.execution.retryPolicy == .disabled)
    #expect(oaOfficialChat.compatibleOptions == nil)

    let oaWholeOptionsChat = openAI.chatModel(id: "gpt-6-luna") {
      $0.options = .init(
        execution: .init(retryPolicy: .disabled),
        structuredOutput: .jsonObject,
        tools: .init(schema: .init(strict: false)),
      )
      #expect($0.structuredOutput == .jsonObject)
      #expect($0.tools.schema.strict == false)
    }
    #expect(oaWholeOptionsChat.options.execution.retryPolicy == .disabled)
    #expect(oaWholeOptionsChat.options.structuredOutput == .jsonObject)
    #expect(oaWholeOptionsChat.options.tools.schema.strict == false)

    let oaOfficialResponses = openAI.responsesModel(id: "gpt-6-luna") {
      #expect($0.reasoningScope == .currentTurn)
      $0.reasoningScope = .allTurns
      #expect($0.reasoningScope == .allTurns)
      #expect($0.options.reasoningScope == .allTurns)
      $0.tokenUsageObserver = { _ in }
    }
    #expect(oaOfficialResponses.options.reasoningScope == .allTurns)
    #expect(oaOfficialResponses.compatibleOptions == nil)

    // CompatibleModelConfiguration: @dynamicMemberLookup forwarding + .compatible namespace separation + whole options assignment.
    let oaCompatChat = openAI.compatibleChatModel(id: "gw") {
      #expect($0.compatible == .default)
      $0.execution.retryPolicy = .disabled
      $0.tools.schema.strict = false
      $0.compatible.usesLegacyMaxTokens = true
      $0.compatible.schema.wrapsNonObjectRoots = false
      #expect($0.options.tools.schema.strict == false)
      #expect($0.compatible.usesLegacyMaxTokens == true)
    }
    #expect(oaCompatChat.options.execution.retryPolicy == .disabled)
    #expect(oaCompatChat.options.tools.schema.strict == false)
    #expect(oaCompatChat.compatibleOptions?.usesLegacyMaxTokens == true)
    #expect(oaCompatChat.compatibleOptions?.schema.wrapsNonObjectRoots == false)

    let oaCompatWholeOptions = openAI.compatibleChatModel(id: "gw") {
      $0.compatible.extractsTaggedReasoning = true
      $0.options = .init(structuredOutput: .jsonObject)
      #expect($0.structuredOutput == .jsonObject)
      #expect($0.compatible.extractsTaggedReasoning == true)
    }
    #expect(oaCompatWholeOptions.options.structuredOutput == .jsonObject)
    #expect(oaCompatWholeOptions.compatibleOptions?.extractsTaggedReasoning == true)

    let oaCompatResponses = openAI.compatibleResponsesModel(id: "gw") {
      #expect($0.compatible == .default)
      $0.reasoningScope = .allTurns
      $0.compatible.requestsEncryptedReasoning = true
      #expect($0.options.reasoningScope == .allTurns)
    }
    #expect(oaCompatResponses.options.reasoningScope == .allTurns)
    #expect(oaCompatResponses.compatibleOptions?.requestsEncryptedReasoning == true)

    // OpenRouter.ModelConfiguration: @dynamicMemberLookup forwarding + .openRouter namespace separation + observers.
    let orChat = openRouter.chatModel(id: "anthropic/claude-sonnet-4") {
      #expect($0.openRouter == .default)
      $0.execution.retryPolicy = .disabled
      $0.openRouter.provider = .init(zdr: true)
      $0.openRouter.fallbackModels = ["openai/gpt-5.2"]
      $0.tokenUsageObserver = { _ in }
      $0.responseMetadataObserver = { _ in }
      #expect($0.options.execution.retryPolicy == .disabled)
      #expect($0.openRouter.provider?.zdr == true)
    }
    #expect(orChat.options.execution.retryPolicy == .disabled)
    #expect(orChat.openRouterOptions?.provider?.zdr == true)
    #expect(orChat.openRouterOptions?.fallbackModels == ["openai/gpt-5.2"])

    let orWholeOptions = openRouter.responsesModel(id: "anthropic/claude-sonnet-4") {
      $0.openRouter.reasoningReplay = .replay(scope: .allTurns)
      $0.options = .init(execution: .init(retryPolicy: .disabled), reasoningScope: .allTurns)
      $0.tokenUsageObserver = { _ in }
      $0.responseMetadataObserver = { _ in }
      #expect($0.reasoningScope == .allTurns)
      #expect($0.openRouter.reasoningReplay == .replay(scope: .allTurns))
    }
    #expect(orWholeOptions.options.execution.retryPolicy == .disabled)
    #expect(orWholeOptions.options.reasoningScope == .allTurns)
    #expect(orWholeOptions.openRouterOptions?.reasoningReplay == .replay(scope: .allTurns))

    // Vendor presets preserve seeded defaults when mutating individual fields via @dynamicMemberLookup and $0.compatible.
    let dsChat = deepSeek.chatModel(id: "deepseek-flash") {
      #expect($0.structuredOutput == .jsonObject)
      #expect($0.tools.schema.strict == false)
      #expect($0.compatible == .deepSeek)
      $0.execution.retryPolicy = .disabled
      $0.compatible.extractsTaggedReasoning = true
      $0.tokenUsageObserver = { _ in }
    }
    #expect(dsChat.options.execution.retryPolicy == .disabled)
    #expect(dsChat.options.structuredOutput == .jsonObject)
    #expect(dsChat.options.tools.schema.strict == false)
    #expect(dsChat.compatibleOptions?.extractsTaggedReasoning == true)
    #expect(dsChat.compatibleOptions?.usesLegacyMaxTokens == true)
    #expect(dsChat.compatibleOptions?.reasoningReplay == .replay(scope: .allTurns, dialect: .reasoningContent))

    let dsResponses = deepSeek.responsesModel(id: "deepseek-flash") {
      #expect($0.reasoningScope == .allTurns)
      #expect($0.tools.schema.strict == false)
      #expect($0.compatible == .deepSeek)
      $0.execution.retryPolicy = .disabled
      $0.compatible.requestsEncryptedReasoning = true
    }
    #expect(dsResponses.options.execution.retryPolicy == .disabled)
    #expect(dsResponses.options.reasoningScope == .allTurns)
    #expect(dsResponses.options.tools.schema.strict == false)
    #expect(dsResponses.compatibleOptions?.requestsEncryptedReasoning == true)
    #expect(dsResponses.compatibleOptions?.replaysUnsignedReasoningText == true)

    let olChat = ollama.chatModel(id: "qwen3:8b") {
      #expect($0.compatible == .ollama)
      $0.execution.retryPolicy = .disabled
      $0.tools.schema.strict = false
      $0.compatible.extractsTaggedReasoning = true
    }
    #expect(olChat.options.execution.retryPolicy == .disabled)
    #expect(olChat.options.tools.schema.strict == false)
    #expect(olChat.compatibleOptions?.extractsTaggedReasoning == true)
    #expect(olChat.compatibleOptions?.usesLegacyMaxTokens == true)
    #expect(olChat.compatibleOptions?.reasoningReplay == .replay(scope: .currentTurn, dialect: .reasoning))

    let vlChat = vLLM.chatModel(id: "Qwen/Qwen3-8B") {
      #expect($0.compatible == .vLLM)
      $0.execution.retryPolicy = .disabled
      $0.tools.schema.strict = false
      $0.compatible.reasoningReplay = .replay(scope: .allTurns, dialect: .reasoning)
    }
    #expect(vlChat.options.execution.retryPolicy == .disabled)
    #expect(vlChat.options.tools.schema.strict == false)
    #expect(vlChat.compatibleOptions?.reasoningReplay == .replay(scope: .allTurns, dialect: .reasoning))
    #expect(vlChat.compatibleOptions?.usesLegacyMaxTokens == true)
  }

  @Test(
    "Keyless Executor.Configuration distinguishes official and compatible variants while excluding secrets and observers"
  )
  func keylessExecutorConfigurationIdentity() throws {
    let url = try #require(URL(string: "https://gateway.example.test/v1"))
    let firstEndpoint = try RemoteEndpoint.openAI(
      baseURL: url,
      authentication: .apiKey("secret-a"),
      extraHeaders: ["X-Tenant": "a"],
    )
    let secondEndpoint = try RemoteEndpoint.openAI(
      baseURL: url,
      authentication: .headers { ["api-key": "secret-b"] },
      extraHeaders: ["X-Tenant": "b"],
      transport: SurfaceTransport(),
    )

    let chatOfficial = firstEndpoint.chatModel(id: "m")
    let chatDefaultA = firstEndpoint.compatibleChatModel(id: "m") {
      $0.tokenUsageObserver = { _ in }
    }
    let chatDefaultB = secondEndpoint.compatibleChatModel(id: "m")
    #expect(chatDefaultA.executorConfiguration == chatDefaultB.executorConfiguration)
    #expect(Set([chatDefaultA.executorConfiguration, chatDefaultB.executorConfiguration]).count == 1)
    #expect(chatOfficial.executorConfiguration != chatDefaultA.executorConfiguration)

    let chatVariants: [OpenAIChatCompletionsModel.CompatibleOptions] = [
      .default,
      .init(usesLegacyMaxTokens: true),
      .init(includesStreamUsage: false),
      .init(extractsTaggedReasoning: true),
      .init(reasoningReplay: .disabled),
      .init(reasoningReplay: .replay(scope: .allTurns, dialect: .reasoningContent)),
      .init(reasoningReplay: .replay(dialect: .reasoning)),
      .init(reasoningReplay: .replay(dialect: .googleThoughtSignature)),
      .init(schema: .init(outputConstraintEncoding: .descriptionHints)),
      .init(schema: .init(toolConstraintEncoding: .descriptionHints)),
      .init(schema: .init(wrapsNonObjectRoots: false)),
    ]
    let chatConfigs =
      [chatOfficial.executorConfiguration]
      + chatVariants.map { variant in
        firstEndpoint.compatibleChatModel(id: "m") { $0.compatible = variant }.executorConfiguration
      }
    #expect(Set(chatConfigs).count == chatVariants.count + 1)

    let responsesOfficial = firstEndpoint.responsesModel(id: "m")
    let responsesDefaultA = firstEndpoint.compatibleResponsesModel(id: "m") {
      $0.tokenUsageObserver = { _ in }
    }
    let responsesDefaultB = secondEndpoint.compatibleResponsesModel(id: "m")
    #expect(responsesDefaultA.executorConfiguration == responsesDefaultB.executorConfiguration)
    #expect(Set([responsesDefaultA.executorConfiguration, responsesDefaultB.executorConfiguration]).count == 1)
    #expect(responsesOfficial.executorConfiguration != responsesDefaultA.executorConfiguration)

    let responsesVariants: [OpenAIResponsesModel.CompatibleOptions] = [
      .default,
      .init(requestsEncryptedReasoning: true),
      .init(replaysUnsignedReasoningText: true),
      .init(schema: .init(outputConstraintEncoding: .descriptionHints)),
      .init(schema: .init(toolConstraintEncoding: .descriptionHints)),
      .init(schema: .init(wrapsNonObjectRoots: false)),
    ]
    let responsesConfigs =
      [responsesOfficial.executorConfiguration]
      + responsesVariants.map { variant in
        firstEndpoint.compatibleResponsesModel(id: "m") { $0.compatible = variant }.executorConfiguration
      }
    #expect(Set(responsesConfigs).count == responsesVariants.count + 1)
  }

  @Test("RemoteModelConfigurable enables shared multi-vendor BYOK helpers across all configuration containers")
  func multiVendorRemoteModelConfigurableHelpers() {
    let observer: TokenUsageObserver = { _ in }

    func applyCommonResponses<C: RemoteModelConfigurable<OpenAIResponsesModel.Options>>(_ config: inout C) {
      config.execution.retryPolicy = .disabled
      config.maxToolCalls = 5
      config.tokenUsageObserver = observer
    }

    func applyCommonChat<C: RemoteModelConfigurable<OpenAIChatCompletionsModel.Options>>(_ config: inout C) {
      config.execution.requestTimeout = .seconds(45)
      config.tokenUsageObserver = observer
    }

    let openAI: RemoteEndpoint<OpenAIAPI> = .openAI(authentication: .none)
    let gemini: RemoteEndpoint<GeminiAPI> = .gemini(authentication: .none)
    let openRouter = RemoteEndpoint.openRouter(authentication: .none)
    let deepSeek = RemoteEndpoint.deepSeek(authentication: .none)
    let ollama = RemoteEndpoint.ollama()
    let vLLM = RemoteEndpoint.vLLM()

    // Direct `configure: applyCommonResponses` passing across RemoteModelConfiguration,
    // CompatibleModelConfiguration, and OpenRouter.ModelConfiguration while preserving presets.
    let responsesModels: [OpenAIResponsesModel] = [
      openAI.responsesModel(id: "gpt-6.2-sol", configure: applyCommonResponses),
      openAI.compatibleResponsesModel(id: "gw", configure: applyCommonResponses),
      openRouter.responsesModel(id: "openai/gpt-6.2-sol", configure: applyCommonResponses),
      deepSeek.responsesModel(id: "deepseek-flash", configure: applyCommonResponses),
      ollama.responsesModel(id: "qwen3:8b", configure: applyCommonResponses),
      vLLM.responsesModel(id: "Qwen/Qwen3-8B", configure: applyCommonResponses),
    ]
    for model in responsesModels {
      #expect(model.options.execution.retryPolicy == .disabled)
      #expect(model.options.maxToolCalls == 5)
    }
    // DeepSeek preset defaults survive shared helper application.
    #expect(responsesModels[3].options.reasoningScope == .allTurns)
    #expect(responsesModels[3].compatibleOptions?.replaysUnsignedReasoningText == true)

    let chatModels: [OpenAIChatCompletionsModel] = [
      openAI.chatModel(id: "gpt-6-luna", configure: applyCommonChat),
      openRouter.chatModel(id: "anthropic/claude-sonnet-4", configure: applyCommonChat),
      deepSeek.chatModel(id: "deepseek-flash", configure: applyCommonChat),
      ollama.chatModel(id: "qwen3:8b", configure: applyCommonChat),
    ]
    for model in chatModels {
      #expect(model.options.execution.requestTimeout == .seconds(45))
    }
    #expect(chatModels[2].options.structuredOutput == .jsonObject)
    #expect(chatModels[3].compatibleOptions?.usesLegacyMaxTokens == true)

    // Cross-dialect RemoteModelOptions helper across OpenAI Chat, OpenAI Responses, OpenRouter,
    // DeepSeek, Ollama, vLLM, and Gemini Interactions.
    func applyUniversal<C: RemoteModelConfigurable>(_ config: inout C) {
      config.execution.retryPolicy = .disabled
      config.imageEncoding = .losslessPNG
      config.tokenUsageObserver = observer
    }

    let geminiModel = gemini.interactionsModel(id: "gemini-3.5-flash-lite", configure: applyUniversal)
    let openAIChat = openAI.chatModel(id: "gpt-6-luna", configure: applyUniversal)
    let openRouterResp = openRouter.responsesModel(id: "openai/gpt-6.2-sol", configure: applyUniversal)
    #expect(geminiModel.apiVersion == .v1beta)
    #expect(geminiModel.options.execution.retryPolicy == .disabled)
    #expect(geminiModel.options.imageEncoding == .losslessPNG)
    #expect(openAIChat.options.execution.retryPolicy == .disabled)
    #expect(openAIChat.options.imageEncoding == .losslessPNG)
    #expect(openRouterResp.options.execution.retryPolicy == .disabled)
    #expect(openRouterResp.options.imageEncoding == .losslessPNG)
    #expect(openRouterResp.openRouterOptions == .default)

    // Unified OpenAIModelOptions helper covering both Chat Completions and Responses across all OpenAI endpoints.
    func applySharedOpenAI<C: RemoteModelConfigurable>(
      _ config: inout C
    ) where C.Options: OpenAIModelOptions {
      config.execution.requestTimeout = .seconds(75)
      config.execution.retryPolicy = .disabled
      config.imageEncoding = .losslessPNG
      config.structuredOutput = .jsonSchema(.init(strict: false))
      config.tools = .init(schema: .init(strict: false), parallelToolCalls: false)
      config.tokenUsageObserver = observer
    }

    let unifiedChatModels: [OpenAIChatCompletionsModel] = [
      openAI.chatModel(id: "gpt-6-luna", configure: applySharedOpenAI),
      openAI.compatibleChatModel(id: "gw", configure: applySharedOpenAI),
      openRouter.chatModel(id: "anthropic/claude-sonnet-4", configure: applySharedOpenAI),
      deepSeek.chatModel(id: "deepseek-flash", configure: applySharedOpenAI),
      ollama.chatModel(id: "qwen3:8b", configure: applySharedOpenAI),
      vLLM.chatModel(id: "Qwen/Qwen3-8B", configure: applySharedOpenAI),
    ]
    let unifiedResponsesModels: [OpenAIResponsesModel] = [
      openAI.responsesModel(id: "gpt-6.2-sol", configure: applySharedOpenAI),
      openAI.compatibleResponsesModel(id: "gw", configure: applySharedOpenAI),
      openRouter.responsesModel(id: "openai/gpt-6.2-sol", configure: applySharedOpenAI),
      deepSeek.responsesModel(id: "deepseek-flash", configure: applySharedOpenAI),
      ollama.responsesModel(id: "qwen3:8b", configure: applySharedOpenAI),
      vLLM.responsesModel(id: "Qwen/Qwen3-8B", configure: applySharedOpenAI),
    ]

    func assertSharedOpenAI<O: OpenAIModelOptions>(_ options: O) {
      #expect(options.execution.requestTimeout == .seconds(75))
      #expect(options.execution.retryPolicy == .disabled)
      #expect(options.imageEncoding == .losslessPNG)
      #expect(options.structuredOutput == .jsonSchema(.init(strict: false)))
      #expect(options.tools == .init(schema: .init(strict: false), parallelToolCalls: false))
    }

    for model in unifiedChatModels {
      assertSharedOpenAI(model.options)
    }
    for model in unifiedResponsesModels {
      assertSharedOpenAI(model.options)
    }
    // Dialect-specific and gateway presets remain intact alongside the shared OpenAIModelOptions helper.
    #expect(unifiedChatModels[3].compatibleOptions == .deepSeek)
    #expect(unifiedChatModels[4].compatibleOptions == .ollama)
    #expect(unifiedResponsesModels[3].options.reasoningScope == .allTurns)
    #expect(unifiedResponsesModels[3].compatibleOptions == .deepSeek)
  }
}
