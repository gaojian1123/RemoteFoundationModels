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

extension OpenAIChatCompletionsModel.Options {
  /// Default request options for DeepSeek Chat Completions (`json_object` structured output
  /// and non-strict function tools matching `https://api.deepseek.com`).
  ///
  /// DeepSeek's default `/chat/completions` endpoint supports `response_format.type = "json_object"`
  /// rather than `"json_schema"`, and strict tool calling is a separate Beta capability requiring
  /// `https://api.deepseek.com/beta`.
  public static let deepSeek = Self(
    structuredOutput: .jsonObject,
    tools: .init(schema: .init(strict: false)),
  )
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
  ///
  /// Defaults to ``Options/deepSeek`` (`json_object` structured output and non-strict function tools)
  /// and ``CompatibleOptions/deepSeek`` (`max_tokens` and all-turn `reasoning_content` replay).
  public static func deepSeek(
    id: String,
    endpoint: OpenAIEndpoint,
    support: ModelSupport = .openAIChatCompletions,
    options: Options = .deepSeek,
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
  ///
  /// Defaults to ``Options/deepSeek`` (`json_object` structured output and non-strict function tools)
  /// and ``CompatibleOptions/deepSeek`` (`max_tokens` and all-turn `reasoning_content` replay).
  public static func deepSeek(
    id: String,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
    support: ModelSupport = .openAIChatCompletions,
    options: Options = .deepSeek,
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

extension OpenAIResponsesModel.Options {
  /// Default request options for DeepSeek Responses (`allTurns` reasoning replay scope
  /// and non-strict function tools matching `https://api.deepseek.com/responses`).
  public static let deepSeek = Self(
    tools: .init(schema: .init(strict: false)),
    reasoningScope: .allTurns,
  )
}

extension OpenAIResponsesModel.CompatibleOptions {
  /// Default wire variations for DeepSeek Responses thinking mode, replaying same-origin
  /// unsigned `reasoning_text` items across turns.
  public static let deepSeek = Self(replaysUnsignedReasoningText: true)
}

extension OpenAIResponsesModel {
  /// Creates an `OpenAIResponsesModel` targeting a DeepSeek-compatible endpoint.
  ///
  /// Defaults to ``Options/deepSeek`` (`.allTurns` reasoning scope and non-strict function tools)
  /// and ``CompatibleOptions/deepSeek`` so unsigned `reasoning_text` items replay across DeepSeek
  /// thinking-mode tool loops.
  public static func deepSeek(
    id: String,
    endpoint: OpenAIEndpoint,
    support: ModelSupport = .openAIResponses,
    hostedTools: [HostedTool] = [],
    options: Options = .deepSeek,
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
  /// Defaults to ``Options/deepSeek`` (`.allTurns` reasoning scope and non-strict function tools)
  /// and ``CompatibleOptions/deepSeek`` so unsigned `reasoning_text` items replay across DeepSeek
  /// thinking-mode tool loops.
  public static func deepSeek(
    id: String,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
    support: ModelSupport = .openAIResponses,
    hostedTools: [HostedTool] = [],
    options: Options = .deepSeek,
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
