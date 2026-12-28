public import Foundation
public import RemoteFoundationModelsCore
public import RemoteFoundationModelsOpenAI

extension RemoteEndpoint where API == OpenAICompatible {
  /// Default classic Azure OpenAI REST API version (`"2024-10-21"`).
  public static let defaultAzureOpenAIAPIVersion = "2024-10-21"

  /// Creates an Azure OpenAI endpoint using classic deployment-based routing.
  ///
  /// Appends Azure's fixed paths to `baseURL` without inspecting hostnames:
  /// Chat Completions routes to `<baseURL>/openai/deployments/<deployment>/chat/completions?api-version=<apiVersion>`,
  /// Responses routes to `<baseURL>/openai/responses?api-version=<apiVersion>`, and model discovery routes to
  /// `<baseURL>/openai/models?api-version=<apiVersion>`.
  ///
  /// `.apiKey(_:)` and `.apiKey(provider:)` resolve to the Azure `api-key` header. Pass
  /// `.headers(["Authorization": "Bearer <token>"])` or `.headers(provider:)` for Microsoft Entra ID
  /// or other custom header authentication.
  ///
  /// - Throws: `RemoteModelError.invalidConfiguration(message:)` if `baseURL` is not a valid HTTP(S) address
  ///   with a host, `deployment` is empty or contains invalid path characters, or `apiVersion` is invalid.
  public static func azureOpenAI(
    baseURL: URL,
    deployment: String,
    apiVersion: String = defaultAzureOpenAIAPIVersion,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) throws -> Self {
    let prefix = try EndpointURLResolver.requestPrefix(baseURL)
    let validatedDeployment = try validateAzureDeployment(deployment)
    let validatedVersion = try validateAzureAPIVersion(apiVersion)
    let versionItem = URLQueryItem(name: "api-version", value: validatedVersion)

    let chatURL = try EndpointURLResolver.settingQueryItem(
      versionItem,
      in:
        prefix
        .appending(path: "openai/deployments", directoryHint: .isDirectory)
        .appending(component: validatedDeployment, directoryHint: .isDirectory)
        .appending(path: "chat/completions", directoryHint: .notDirectory),
    )
    let responsesURL = try EndpointURLResolver.settingQueryItem(
      versionItem,
      in: prefix.appending(path: "openai/responses", directoryHint: .notDirectory),
    )
    let catalogURL = try EndpointURLResolver.settingQueryItem(
      versionItem,
      in: prefix.appending(path: "openai/models", directoryHint: .notDirectory),
    )

    return try makeOpenAICompatible(
      baseURL: baseURL,
      chatCompletionsURL: chatURL,
      responsesURL: responsesURL,
      catalogURL: catalogURL,
      authentication: authentication,
      authStyle: .azureAPIKey,
      boundChatDeployment: validatedDeployment,
      extraHeaders: extraHeaders,
      transport: transport,
    )
  }

  /// Creates an Azure OpenAI endpoint using the Azure OpenAI v1 API (`/openai/v1/...`).
  ///
  /// Routes Chat Completions to `<baseURL>/openai/v1/chat/completions`, Responses to
  /// `<baseURL>/openai/v1/responses`, and model discovery to `<baseURL>/openai/v1/models`, allowing one
  /// endpoint to serve multiple deployments via each model's identifier. Pass `apiVersion` (such as
  /// `"preview"`) only when an explicit `api-version` query parameter is required.
  ///
  /// `.apiKey(_:)` and `.apiKey(provider:)` resolve to the Azure `api-key` header. Pass
  /// `.headers(["Authorization": "Bearer <token>"])` or `.headers(provider:)` for Microsoft Entra ID
  /// or other custom header authentication.
  ///
  /// - Throws: `RemoteModelError.invalidConfiguration(message:)` if `baseURL` is not a valid HTTP(S) address
  ///   with a host, or if a supplied `apiVersion` is blank or malformed.
  public static func azureOpenAI(
    baseURL: URL,
    apiVersion: String? = nil,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) throws -> Self {
    let prefix = try EndpointURLResolver.requestPrefix(baseURL)
    let versionItem: URLQueryItem?
    if let apiVersion {
      versionItem = URLQueryItem(name: "api-version", value: try validateAzureAPIVersion(apiVersion))
    } else {
      versionItem = nil
    }

    let v1Prefix = prefix.appending(path: "openai/v1", directoryHint: .isDirectory)
    let chatBase = v1Prefix.appending(path: "chat/completions", directoryHint: .notDirectory)
    let responsesBase = v1Prefix.appending(path: "responses", directoryHint: .notDirectory)
    let catalogBase = v1Prefix.appending(path: "models", directoryHint: .notDirectory)

    let chatURL = try versionItem.map { try EndpointURLResolver.settingQueryItem($0, in: chatBase) } ?? chatBase
    let responsesURL =
      try versionItem.map { try EndpointURLResolver.settingQueryItem($0, in: responsesBase) } ?? responsesBase
    let catalogURL =
      try versionItem.map { try EndpointURLResolver.settingQueryItem($0, in: catalogBase) } ?? catalogBase

    return try makeOpenAICompatible(
      baseURL: baseURL,
      chatCompletionsURL: chatURL,
      responsesURL: responsesURL,
      catalogURL: catalogURL,
      authentication: authentication,
      authStyle: .azureAPIKey,
      extraHeaders: extraHeaders,
      transport: transport,
    )
  }
}

extension OpenAIChatCompletionsModel {
  /// Creates an `OpenAIChatCompletionsModel` for an Azure OpenAI deployment using an existing endpoint.
  ///
  /// Works with both classic deployment-based (`RemoteEndpoint.azureOpenAI(baseURL:deployment:...)`) and
  /// Azure OpenAI v1 (`RemoteEndpoint.azureOpenAI(baseURL:...)`) endpoints.
  public static func azureOpenAI(
    deployment: String,
    endpoint: OpenAIEndpoint,
    support: ModelSupport = .openAIChatCompletions,
    options: Options = .default,
    compatible: CompatibleOptions = .default,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) -> OpenAIChatCompletionsModel {
    .compatible(
      id: deployment,
      endpoint: endpoint,
      support: support,
      options: options,
      compatible: compatible,
      tokenUsageObserver: tokenUsageObserver,
    )
  }

  /// Creates an `OpenAIChatCompletionsModel` targeting a classic Azure OpenAI deployment endpoint.
  ///
  /// - Throws: `RemoteModelError.invalidConfiguration(message:)` if `baseURL`, `deployment`, or
  ///   `apiVersion` is invalid.
  public static func azureOpenAI(
    deployment: String,
    baseURL: URL,
    apiVersion: String = OpenAIEndpoint.defaultAzureOpenAIAPIVersion,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
    support: ModelSupport = .openAIChatCompletions,
    options: Options = .default,
    compatible: CompatibleOptions = .default,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) throws -> OpenAIChatCompletionsModel {
    let endpoint = try RemoteEndpoint.azureOpenAI(
      baseURL: baseURL,
      deployment: deployment,
      apiVersion: apiVersion,
      authentication: authentication,
      extraHeaders: extraHeaders,
      transport: transport,
    )
    return .azureOpenAI(
      deployment: deployment,
      endpoint: endpoint,
      support: support,
      options: options,
      compatible: compatible,
      tokenUsageObserver: tokenUsageObserver,
    )
  }
}

extension OpenAIResponsesModel {
  /// Creates an `OpenAIResponsesModel` for an Azure OpenAI deployment using an existing endpoint.
  ///
  /// Works with both classic (`RemoteEndpoint.azureOpenAI(baseURL:deployment:...)`) and Azure OpenAI v1
  /// (`RemoteEndpoint.azureOpenAI(baseURL:...)`) endpoints.
  public static func azureOpenAI(
    deployment: String,
    endpoint: OpenAIEndpoint,
    support: ModelSupport = .openAIResponses,
    hostedTools: [HostedTool] = [],
    options: Options = .default,
    compatible: CompatibleOptions = .default,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) -> OpenAIResponsesModel {
    .compatible(
      id: deployment,
      endpoint: endpoint,
      support: support,
      hostedTools: hostedTools,
      options: options,
      compatible: compatible,
      tokenUsageObserver: tokenUsageObserver,
    )
  }

  /// Creates an `OpenAIResponsesModel` targeting the Azure OpenAI v1 Responses API
  /// (`<baseURL>/openai/v1/responses`).
  ///
  /// Pass `apiVersion` (such as `"preview"`) only when an explicit `api-version` query parameter is needed.
  /// For classic pre-v1 Azure Responses (`<baseURL>/openai/responses?api-version=...`), construct a classic
  /// endpoint with `RemoteEndpoint.azureOpenAI(baseURL:deployment:apiVersion:authentication:)` and pass it to
  /// `azureOpenAI(deployment:endpoint:)`.
  ///
  /// - Throws: `RemoteModelError.invalidConfiguration(message:)` if `baseURL` or `deployment` is invalid,
  ///   or if a supplied `apiVersion` is blank or malformed.
  public static func azureOpenAI(
    deployment: String,
    baseURL: URL,
    apiVersion: String? = nil,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
    support: ModelSupport = .openAIResponses,
    hostedTools: [HostedTool] = [],
    options: Options = .default,
    compatible: CompatibleOptions = .default,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) throws -> OpenAIResponsesModel {
    let validatedDeployment = try validateAzureDeployment(deployment)
    let endpoint = try RemoteEndpoint.azureOpenAI(
      baseURL: baseURL,
      apiVersion: apiVersion,
      authentication: authentication,
      extraHeaders: extraHeaders,
      transport: transport,
    )
    return .azureOpenAI(
      deployment: validatedDeployment,
      endpoint: endpoint,
      support: support,
      hostedTools: hostedTools,
      options: options,
      compatible: compatible,
      tokenUsageObserver: tokenUsageObserver,
    )
  }
}

private func validateAzureDeployment(_ deployment: String) throws -> String {
  let trimmed = deployment.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty else {
    throw RemoteModelError.invalidConfiguration(message: "Azure OpenAI deployment name must not be empty.")
  }
  guard trimmed == deployment,
    trimmed != ".",
    trimmed != "..",
    !trimmed.contains(where: { character in
      character.isWhitespace || character.isNewline
        || character.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        || "/\\?#".contains(character)
    })
  else {
    throw RemoteModelError.invalidConfiguration(
      message:
        "Azure OpenAI deployment name must be a single path segment without whitespace or reserved URL characters."
    )
  }
  return trimmed
}

private func validateAzureAPIVersion(_ apiVersion: String) throws -> String {
  let trimmed = apiVersion.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty else {
    throw RemoteModelError.invalidConfiguration(message: "Azure OpenAI api-version must not be empty.")
  }
  guard trimmed == apiVersion,
    !trimmed.contains(where: { character in
      character.isWhitespace || character.isNewline
        || character.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        || "/\\?#&=".contains(character)
    })
  else {
    throw RemoteModelError.invalidConfiguration(
      message: "Azure OpenAI api-version must not contain whitespace, control characters, or reserved URL delimiters."
    )
  }
  return trimmed
}
