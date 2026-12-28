public import Foundation
public import RemoteFoundationModelsCore
public import RemoteFoundationModelsOpenAI

extension RemoteEndpoint where API == OpenAICompatible {
  /// The canonical DeepSeek OpenAI-compatible API prefix (`https://api.deepseek.com`).
  public static let deepSeekBaseURL: URL = {
    guard let url = URL(string: "https://api.deepseek.com") else {
      preconditionFailure("Invalid DeepSeek base URL literal.")
    }
    return url
  }()

  /// Creates an endpoint targeting DeepSeek's canonical API prefix (`https://api.deepseek.com`).
  public static func deepSeek(
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) -> Self {
    guard
      let endpoint = try? deepSeek(
        baseURL: deepSeekBaseURL,
        authentication: authentication,
        extraHeaders: extraHeaders,
        transport: transport,
      )
    else {
      preconditionFailure("Invalid built-in DeepSeek endpoint.")
    }
    return endpoint
  }

  /// Creates a DeepSeek OpenAI-compatible endpoint at a caller-supplied API prefix
  /// (such as `https://api.deepseek.com/v1` or a reverse proxy).
  ///
  /// - Throws: `RemoteModelError.invalidConfiguration(message:)` for an invalid HTTP(S) address.
  public static func deepSeek(
    baseURL: URL,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) throws -> Self {
    try openAI(
      baseURL: baseURL,
      authentication: authentication,
      extraHeaders: extraHeaders,
      transport: transport,
    )
  }
}

extension OpenAIChatCompletionsModel.CompatibleOptions {
  /// Default wire variations for DeepSeek Chat Completions (`max_tokens` and all-turn
  /// `reasoning_content` replay required by DeepSeek thinking mode with tools).
  public static let deepSeek = Self(
    usesLegacyMaxTokens: true,
    includesStreamUsage: true,
    extractsTaggedReasoning: false,
    reasoningReplay: .replay(scope: .allTurns, dialect: .reasoningContent),
    schema: .default,
  )
}

extension OpenAIChatCompletionsModel {
  /// DeepSeek Chat Completions `finish_reason` values indicating an interrupted generation
  /// rather than a normal completion.
  private static let deepSeekInterruptedFinishReasons: Set<String> = [
    "insufficient_system_resource",
    "aborted",
  ]

  /// Creates an `OpenAIChatCompletionsModel` configured with DeepSeek wire variations on an existing endpoint.
  public static func deepSeek(
    id: String,
    endpoint: OpenAIEndpoint,
    support: ModelSupport = .openAIChatCompletions,
    options: Options = .default,
    compatible: CompatibleOptions = .deepSeek,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) -> OpenAIChatCompletionsModel {
    OpenAIChatCompletionsModel(
      id: id,
      endpoint: endpoint,
      support: support,
      options: options,
      tokenUsageObserver: tokenUsageObserver,
      wireExtension: AnyOpenAICompatibleExtension(
        GenericChatCompatibleExtension(
          options: compatible,
          interruptedFinishReasons: deepSeekInterruptedFinishReasons,
        )
      ),
      responseMetadataObserver: nil,
    )
  }

  /// Creates an `OpenAIChatCompletionsModel` targeting DeepSeek's default endpoint (`https://api.deepseek.com`)
  /// with DeepSeek wire variations.
  public static func deepSeek(
    id: String,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
    support: ModelSupport = .openAIChatCompletions,
    options: Options = .default,
    compatible: CompatibleOptions = .deepSeek,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) -> OpenAIChatCompletionsModel {
    .deepSeek(
      id: id,
      endpoint: .deepSeek(
        authentication: authentication,
        extraHeaders: extraHeaders,
        transport: transport,
      ),
      support: support,
      options: options,
      compatible: compatible,
      tokenUsageObserver: tokenUsageObserver,
    )
  }
}

extension OpenAIResponsesModel.CompatibleOptions {
  /// Default wire variations for DeepSeek Responses thinking mode, replaying same-origin
  /// unsigned `reasoning_text` items across turns.
  public static let deepSeek = Self(replaysUnsignedReasoningText: true)
}

extension OpenAIResponsesModel {
  /// Creates an `OpenAIResponsesModel` targeting a DeepSeek-compatible endpoint.
  ///
  /// Defaults to `.allTurns` reasoning scope and `CompatibleOptions.deepSeek` so unsigned
  /// `reasoning_text` items replay across DeepSeek thinking-mode tool loops.
  public static func deepSeek(
    id: String,
    endpoint: OpenAIEndpoint,
    support: ModelSupport = .openAIResponses,
    hostedTools: [HostedTool] = [],
    options: Options = Options(reasoningScope: .allTurns),
    compatible: CompatibleOptions = .deepSeek,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) -> OpenAIResponsesModel {
    .compatible(
      id: id,
      endpoint: endpoint,
      support: support,
      hostedTools: hostedTools,
      options: options,
      compatible: compatible,
      tokenUsageObserver: tokenUsageObserver,
    )
  }

  /// Creates an `OpenAIResponsesModel` targeting DeepSeek's default endpoint (`https://api.deepseek.com`).
  ///
  /// Defaults to `.allTurns` reasoning scope and `CompatibleOptions.deepSeek` so unsigned
  /// `reasoning_text` items replay across DeepSeek thinking-mode tool loops.
  public static func deepSeek(
    id: String,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
    support: ModelSupport = .openAIResponses,
    hostedTools: [HostedTool] = [],
    options: Options = Options(reasoningScope: .allTurns),
    compatible: CompatibleOptions = .deepSeek,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) -> OpenAIResponsesModel {
    .deepSeek(
      id: id,
      endpoint: .deepSeek(
        authentication: authentication,
        extraHeaders: extraHeaders,
        transport: transport,
      ),
      support: support,
      hostedTools: hostedTools,
      options: options,
      compatible: compatible,
      tokenUsageObserver: tokenUsageObserver,
    )
  }
}
