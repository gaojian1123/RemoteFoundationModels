public import RemoteFoundationModelsCore
public import RemoteFoundationModelsOpenAI

extension OpenAIChatCompletionsModel {
  /// OpenRouter options attached to this model, or `nil` for official or non-OpenRouter instances.
  public var openRouterOptions: OpenRouterOptions? {
    compatibleExtension(as: OpenRouterExtension.self)?.options
  }

  /// Creates an `OpenAIChatCompletionsModel` configured with OpenRouter routing and fallback options.
  public static func openRouter(
    id: String,
    endpoint: OpenAIEndpoint,
    support: ModelSupport = .openAIChatCompletions,
    options: Options = .default,
    openRouter: OpenRouterOptions = .default,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) -> OpenAIChatCompletionsModel {
    OpenAIChatCompletionsModel(
      id: id,
      endpoint: endpoint,
      support: support,
      options: options,
      tokenUsageObserver: tokenUsageObserver,
      wireExtension: AnyOpenAICompatibleExtension(OpenRouterExtension(options: openRouter)),
      responseMetadataObserver: nil,
    )
  }
}

extension OpenAIResponsesModel {
  /// OpenRouter options attached to this model, or `nil` for official or non-OpenRouter instances.
  public var openRouterOptions: OpenRouterOptions? {
    compatibleExtension(as: OpenRouterExtension.self)?.options
  }

  /// Creates an `OpenAIResponsesModel` configured with OpenRouter routing and fallback options.
  public static func openRouter(
    id: String,
    endpoint: OpenAIEndpoint,
    support: ModelSupport = .openAIResponses,
    hostedTools: [HostedTool] = [],
    options: Options = .default,
    openRouter: OpenRouterOptions = .default,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) -> OpenAIResponsesModel {
    OpenAIResponsesModel(
      id: id,
      endpoint: endpoint,
      support: support,
      hostedTools: hostedTools,
      options: options,
      tokenUsageObserver: tokenUsageObserver,
      wireExtension: AnyOpenAICompatibleExtension(OpenRouterExtension(options: openRouter)),
      responseMetadataObserver: nil,
    )
  }
}

/// Independent `OpenAICompatibleExtension` conformance dedicated exclusively to OpenRouter.
struct OpenRouterExtension: OpenAICompatibleExtension {
  let options: OpenRouterOptions

  func validateConfiguration(modelID: String) throws {
    try EndpointURLResolver.validate(modelID: modelID)
    try options.validate()
  }

  func prepareRequest(
    _ body: inout JSONObject,
    context: OpenAIRequestPreparationContext,
  ) throws {
    try options.validate()
    options.apply(to: &body)
  }
}
