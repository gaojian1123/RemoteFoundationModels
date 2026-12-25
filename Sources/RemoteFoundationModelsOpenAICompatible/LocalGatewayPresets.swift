public import Foundation
public import RemoteFoundationModelsCore
public import RemoteFoundationModelsOpenAI

extension RemoteEndpoint where API == OpenAICompatible {
  /// The default local Ollama OpenAI-compatible API prefix (`http://localhost:11434/v1`).
  public static let ollamaBaseURL: URL = {
    guard let url = URL(string: "http://localhost:11434/v1") else {
      preconditionFailure("Invalid Ollama base URL literal.")
    }
    return url
  }()

  /// The default local vLLM OpenAI-compatible API prefix (`http://localhost:8000/v1`).
  public static let vLLMBaseURL: URL = {
    guard let url = URL(string: "http://localhost:8000/v1") else {
      preconditionFailure("Invalid vLLM base URL literal.")
    }
    return url
  }()

  /// Creates an endpoint targeting a local Ollama OpenAI-compatible server (`http://localhost:11434/v1`).
  ///
  /// Defaults to `.none` authentication for local servers; supply `.apiKey(_:)` when targeting
  /// authenticated proxies or Ollama Cloud.
  public static func ollama(
    authentication: RemoteAuthentication = .none,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) -> Self {
    guard
      let endpoint = try? ollama(
        baseURL: ollamaBaseURL,
        authentication: authentication,
        extraHeaders: extraHeaders,
        transport: transport,
      )
    else {
      preconditionFailure("Invalid built-in Ollama endpoint.")
    }
    return endpoint
  }

  /// Creates an Ollama OpenAI-compatible endpoint at a caller-supplied API prefix
  /// (such as a LAN server or `https://ollama.com/v1`).
  ///
  /// - Throws: `RemoteModelError.invalidConfiguration(message:)` for an invalid HTTP(S) address.
  public static func ollama(
    baseURL: URL,
    authentication: RemoteAuthentication = .none,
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

  /// Creates an endpoint targeting a local vLLM OpenAI-compatible server (`http://localhost:8000/v1`).
  ///
  /// Defaults to `.none` authentication; supply `.apiKey(_:)` when vLLM is started with `--api-key`
  /// or `VLLM_API_KEY`.
  public static func vLLM(
    authentication: RemoteAuthentication = .none,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) -> Self {
    guard
      let endpoint = try? vLLM(
        baseURL: vLLMBaseURL,
        authentication: authentication,
        extraHeaders: extraHeaders,
        transport: transport,
      )
    else {
      preconditionFailure("Invalid built-in vLLM endpoint.")
    }
    return endpoint
  }

  /// Creates a vLLM OpenAI-compatible endpoint at a caller-supplied API prefix.
  ///
  /// - Throws: `RemoteModelError.invalidConfiguration(message:)` for an invalid HTTP(S) address.
  public static func vLLM(
    baseURL: URL,
    authentication: RemoteAuthentication = .none,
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
  /// Default wire variations for Ollama Chat Completions (`max_tokens` and `reasoning` dialect replay).
  public static let ollama = Self(
    usesLegacyMaxTokens: true,
    includesStreamUsage: true,
    extractsTaggedReasoning: false,
    reasoningReplay: .replay(scope: .currentTurn, dialect: .reasoning),
    schema: .default,
  )

  /// Default wire variations for vLLM Chat Completions (`max_tokens` and `reasoning` dialect replay).
  public static let vLLM = Self(
    usesLegacyMaxTokens: true,
    includesStreamUsage: true,
    extractsTaggedReasoning: false,
    reasoningReplay: .replay(scope: .currentTurn, dialect: .reasoning),
    schema: .default,
  )
}

extension OpenAIChatCompletionsModel {
  /// Creates an `OpenAIChatCompletionsModel` configured with Ollama wire variations.
  ///
  /// Defaults to `RemoteEndpoint.ollama()` (`http://localhost:11434/v1` without authentication) and
  /// `CompatibleOptions.ollama`. Pass a custom `endpoint` or `compatible` value to override any setting.
  public static func ollama(
    id: String,
    endpoint: OpenAIEndpoint = .ollama(),
    support: ModelSupport = .openAIChatCompletions,
    options: Options = .default,
    compatible: CompatibleOptions = .ollama,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) -> OpenAIChatCompletionsModel {
    .compatible(
      id: id,
      endpoint: endpoint,
      support: support,
      options: options,
      compatible: compatible,
      tokenUsageObserver: tokenUsageObserver,
    )
  }

  /// Creates an `OpenAIChatCompletionsModel` configured with vLLM wire variations.
  ///
  /// Defaults to `RemoteEndpoint.vLLM()` (`http://localhost:8000/v1` without authentication) and
  /// `CompatibleOptions.vLLM`. Pass a custom `endpoint` or `compatible` value to override any setting.
  public static func vLLM(
    id: String,
    endpoint: OpenAIEndpoint = .vLLM(),
    support: ModelSupport = .openAIChatCompletions,
    options: Options = .default,
    compatible: CompatibleOptions = .vLLM,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) -> OpenAIChatCompletionsModel {
    .compatible(
      id: id,
      endpoint: endpoint,
      support: support,
      options: options,
      compatible: compatible,
      tokenUsageObserver: tokenUsageObserver,
    )
  }
}

extension OpenAIResponsesModel {
  /// Creates an `OpenAIResponsesModel` targeting an Ollama Responses endpoint.
  ///
  /// Defaults to `RemoteEndpoint.ollama()` (`http://localhost:11434/v1` without authentication).
  public static func ollama(
    id: String,
    endpoint: OpenAIEndpoint = .ollama(),
    support: ModelSupport = .openAIResponses,
    hostedTools: [HostedTool] = [],
    options: Options = .default,
    compatible: CompatibleOptions = .default,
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

  /// Creates an `OpenAIResponsesModel` targeting a vLLM Responses endpoint.
  ///
  /// Defaults to `RemoteEndpoint.vLLM()` (`http://localhost:8000/v1` without authentication).
  public static func vLLM(
    id: String,
    endpoint: OpenAIEndpoint = .vLLM(),
    support: ModelSupport = .openAIResponses,
    hostedTools: [HostedTool] = [],
    options: Options = .default,
    compatible: CompatibleOptions = .default,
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
}
