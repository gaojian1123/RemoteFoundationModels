public import Foundation
public import RemoteFoundationModelsCore

/// Namespace for OpenRouter routing, region, model identifier, configuration, and response metadata types.
public enum OpenRouter: Sendable {}

/// The OpenRouter API tag for `RemoteEndpoint`.
public enum OpenRouterAPI: OpenAICompatibleAPI {}

/// An OpenRouter endpoint for model discovery, Chat Completions, and Responses.
public typealias OpenRouterEndpoint = RemoteEndpoint<OpenRouterAPI>

extension OpenRouter {
  /// Regional OpenRouter v1 API prefix for global or in-region routing.
  @nonexhaustive
  public enum Region: String, Sendable, Hashable, Codable, CaseIterable {
    /// Global OpenRouter routing (`https://openrouter.ai/api/v1`).
    case global
    /// EU In-Region Routing (`https://eu.openrouter.ai/api/v1`).
    case eu
    /// US In-Region Routing (`https://us.openrouter.ai/api/v1`).
    case us

    /// Complete OpenRouter v1 API prefix for this region.
    public var baseURL: URL {
      switch self {
      case .global: RemoteEndpoint.openRouterBaseURL
      case .eu: RemoteEndpoint.openRouterEUBaseURL
      case .us: RemoteEndpoint.openRouterUSBaseURL
      }
    }
  }
}

extension RemoteEndpoint where API == OpenRouterAPI {
  /// Official global OpenRouter v1 API prefix (`https://openrouter.ai/api/v1`).
  public static let openRouterBaseURL: URL = {
    guard let url = URL(string: "https://openrouter.ai/api/v1") else {
      preconditionFailure("Invalid OpenRouter base URL literal.")
    }
    return url
  }()

  /// Official EU In-Region Routing OpenRouter v1 API prefix (`https://eu.openrouter.ai/api/v1`).
  public static let openRouterEUBaseURL: URL = {
    guard let url = URL(string: "https://eu.openrouter.ai/api/v1") else {
      preconditionFailure("Invalid OpenRouter EU base URL literal.")
    }
    return url
  }()

  /// Official US In-Region Routing OpenRouter v1 API prefix (`https://us.openrouter.ai/api/v1`).
  public static let openRouterUSBaseURL: URL = {
    guard let url = URL(string: "https://us.openrouter.ai/api/v1") else {
      preconditionFailure("Invalid OpenRouter US base URL literal.")
    }
    return url
  }()

  /// Creates an OpenRouter endpoint at the official global, EU, or US v1 API prefix.
  ///
  /// Non-blank `referer` and `title` values are attached as `HTTP-Referer` and
  /// `X-OpenRouter-Title` attribution headers. Model discovery (`listModels()`) uses
  /// `GET .../models` without inference-only routing fields.
  public static func openRouter(
    region: OpenRouter.Region = .global,
    authentication: RemoteAuthentication,
    referer: String? = nil,
    title: String? = nil,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) -> Self {
    let mergedHeaders =
      (try? mergeOpenRouterAttributionHeaders(
        extraHeaders: extraHeaders,
        referer: referer,
        title: title,
        throwOnConflict: false,
      )) ?? extraHeaders
    guard
      let endpoint = try? makeOpenAICompatible(
        baseURL: region.baseURL,
        authentication: authentication,
        extraHeaders: mergedHeaders,
        transport: transport,
      )
    else {
      preconditionFailure("Invalid built-in OpenRouter endpoint.")
    }
    return endpoint
  }

  /// Creates an OpenRouter endpoint at a caller-supplied proxy or custom v1 API prefix.
  ///
  /// Non-blank `referer` and `title` values are attached as `HTTP-Referer` and
  /// `X-OpenRouter-Title` attribution headers. Model discovery (`listModels()`) uses
  /// `GET .../models` without inference-only routing fields.
  ///
  /// - Throws: `RemoteModelError.invalidConfiguration(message:)` for an invalid HTTP(S) address
  ///   or conflicting attribution headers.
  public static func openRouter(
    baseURL: URL,
    authentication: RemoteAuthentication,
    referer: String? = nil,
    title: String? = nil,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) throws -> Self {
    let mergedHeaders = try mergeOpenRouterAttributionHeaders(
      extraHeaders: extraHeaders,
      referer: referer,
      title: title,
      throwOnConflict: true,
    )
    return try makeOpenAICompatible(
      baseURL: baseURL,
      authentication: authentication,
      extraHeaders: mergedHeaders,
      transport: transport,
    )
  }

  /// Lists models filtered by the authenticated user's OpenRouter provider preferences
  /// (`GET .../models/user`).
  ///
  /// Uses the same authentication, attribution headers, pagination, timeout, retry, and error
  /// contracts as `listModels(requestTimeout:retryPolicy:maxPages:)`, targeting OpenRouter's
  /// user-filtered catalog endpoint.
  ///
  /// - Throws: The original error from a credential provider, `RemoteModelError`,
  ///   underlying transport errors (such as `URLError`), or `CancellationError`.
  public func listUserModels(
    requestTimeout: Duration = .seconds(30),
    retryPolicy: RetryPolicy = .default,
    maxPages: Int = 20,
  ) async throws -> [DiscoveredModel] {
    try await listCatalogModels(
      appendingPath: "models/user",
      requestTimeout: requestTimeout,
      retryPolicy: retryPolicy,
      maxPages: maxPages,
    )
  }
}

private func mergeOpenRouterAttributionHeaders(
  extraHeaders: [String: String],
  referer: String?,
  title: String?,
  throwOnConflict: Bool,
) throws -> [String: String] {
  var merged = extraHeaders
  try insertAttributionHeader(named: "HTTP-Referer", value: referer, into: &merged, throwOnConflict: throwOnConflict)
  try insertAttributionHeader(
    named: "X-OpenRouter-Title", value: title, into: &merged, throwOnConflict: throwOnConflict,
  )
  return merged
}

private func insertAttributionHeader(
  named canonicalName: String,
  value rawValue: String?,
  into headers: inout [String: String],
  throwOnConflict: Bool,
) throws {
  guard let trimmedValue = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
    !trimmedValue.isEmpty
  else {
    return
  }

  let loweredTarget = canonicalName.lowercased()
  let matchingKeys = headers.keys.filter {
    $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == loweredTarget
  }

  if matchingKeys.isEmpty {
    headers[canonicalName] = trimmedValue
    return
  }

  let allValuesMatch = matchingKeys.allSatisfy { headers[$0] == trimmedValue }
  if allValuesMatch {
    for key in matchingKeys {
      headers.removeValue(forKey: key)
    }
    headers[canonicalName] = trimmedValue
    return
  }

  if throwOnConflict {
    throw RemoteModelError.invalidConfiguration(
      message: "Conflicting \(canonicalName) header value in extraHeaders."
    )
  }

  // Preserve conflict so PreparedRequestHeaders throws RemoteModelError.invalidConfiguration before auth.
  var conflictKey = canonicalName
  while headers[conflictKey] != nil {
    conflictKey = " \(conflictKey)"
  }
  headers[conflictKey] = trimmedValue
}
