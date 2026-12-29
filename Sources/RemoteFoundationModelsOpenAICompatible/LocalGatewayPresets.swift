public import Foundation
public import RemoteFoundationModelsCore
public import RemoteFoundationModelsOpenAI

/// The Ollama OpenAI-compatible API tag for ``RemoteEndpoint``.
public enum OllamaAPI: OpenAICompatibleAPI {}

/// An Ollama endpoint for model discovery, Chat Completions, and Responses.
public typealias OllamaEndpoint = RemoteEndpoint<OllamaAPI>

/// The vLLM OpenAI-compatible API tag for ``RemoteEndpoint``.
public enum VLLMAPI: OpenAICompatibleAPI {}

/// A vLLM endpoint for model discovery, Chat Completions, and Responses.
public typealias VLLMEndpoint = RemoteEndpoint<VLLMAPI>

extension RemoteEndpoint where API == OllamaAPI {
  /// The default local Ollama OpenAI-compatible API prefix (`http://localhost:11434/v1`).
  public static let ollamaBaseURL: URL = {
    guard let url = URL(string: "http://localhost:11434/v1") else {
      preconditionFailure("Invalid Ollama base URL literal.")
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
    try makeOpenAICompatible(
      baseURL: baseURL,
      authentication: authentication,
      extraHeaders: extraHeaders,
      transport: transport,
    )
  }

  /// Creates an `OpenAIChatCompletionsModel` configured with Ollama wire variations on this endpoint.
  ///
  /// The `configure` closure receives a ``CompatibleModelConfiguration`` seeded with
  /// ``OpenAIChatCompletionsModel/Options/default`` (forwarded via `@dynamicMemberLookup`) and
  /// ``OpenAIChatCompletionsModel/CompatibleOptions/ollama`` under `compatible`.
  public func chatModel(
    id: String,
    support: ModelSupport = .openAIChatCompletions,
    configure: (
      inout CompatibleModelConfiguration<
        OpenAIChatCompletionsModel.Options, OpenAIChatCompletionsModel.CompatibleOptions
      >
    ) -> Void = { _ in },
  ) -> OpenAIChatCompletionsModel {
    makeCompatibleChatModel(
      id: id,
      support: support,
      defaultCompatible: .ollama,
      configure: configure,
    )
  }

  /// Creates an `OpenAIResponsesModel` targeting this Ollama Responses endpoint.
  ///
  /// The `configure` closure receives a ``CompatibleModelConfiguration`` seeded with
  /// ``OpenAIResponsesModel/Options/default`` (forwarded via `@dynamicMemberLookup`) and
  /// ``OpenAIResponsesModel/CompatibleOptions/default`` under `compatible`.
  public func responsesModel(
    id: String,
    support: ModelSupport = .openAIResponses,
    hostedTools: [OpenAIResponsesModel.HostedTool] = [],
    configure: (
      inout CompatibleModelConfiguration<
        OpenAIResponsesModel.Options, OpenAIResponsesModel.CompatibleOptions
      >
    ) -> Void = { _ in },
  ) -> OpenAIResponsesModel {
    makeCompatibleResponsesModel(
      id: id,
      support: support,
      hostedTools: hostedTools,
      configure: configure,
    )
  }
}

extension RemoteEndpoint where API == VLLMAPI {
  /// The default local vLLM OpenAI-compatible API prefix (`http://localhost:8000/v1`).
  public static let vLLMBaseURL: URL = {
    guard let url = URL(string: "http://localhost:8000/v1") else {
      preconditionFailure("Invalid vLLM base URL literal.")
    }
    return url
  }()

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
    try makeOpenAICompatible(
      baseURL: baseURL,
      authentication: authentication,
      extraHeaders: extraHeaders,
      transport: transport,
    )
  }

  /// Creates an `OpenAIChatCompletionsModel` configured with vLLM wire variations on this endpoint.
  ///
  /// The `configure` closure receives a ``CompatibleModelConfiguration`` seeded with
  /// ``OpenAIChatCompletionsModel/Options/default`` (forwarded via `@dynamicMemberLookup`) and
  /// ``OpenAIChatCompletionsModel/CompatibleOptions/vLLM`` under `compatible`.
  public func chatModel(
    id: String,
    support: ModelSupport = .openAIChatCompletions,
    configure: (
      inout CompatibleModelConfiguration<
        OpenAIChatCompletionsModel.Options, OpenAIChatCompletionsModel.CompatibleOptions
      >
    ) -> Void = { _ in },
  ) -> OpenAIChatCompletionsModel {
    makeCompatibleChatModel(
      id: id,
      support: support,
      defaultCompatible: .vLLM,
      configure: configure,
    )
  }

  /// Creates an `OpenAIResponsesModel` targeting this vLLM Responses endpoint.
  ///
  /// The `configure` closure receives a ``CompatibleModelConfiguration`` seeded with
  /// ``OpenAIResponsesModel/Options/default`` (forwarded via `@dynamicMemberLookup`) and
  /// ``OpenAIResponsesModel/CompatibleOptions/default`` under `compatible`.
  public func responsesModel(
    id: String,
    support: ModelSupport = .openAIResponses,
    hostedTools: [OpenAIResponsesModel.HostedTool] = [],
    configure: (
      inout CompatibleModelConfiguration<
        OpenAIResponsesModel.Options, OpenAIResponsesModel.CompatibleOptions
      >
    ) -> Void = { _ in },
  ) -> OpenAIResponsesModel {
    makeCompatibleResponsesModel(
      id: id,
      support: support,
      hostedTools: hostedTools,
      configure: configure,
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
