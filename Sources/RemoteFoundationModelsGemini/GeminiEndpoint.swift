public import Foundation
public import RemoteFoundationModelsCore

/// Gemini REST API version shared by model discovery and inference.
@nonexhaustive
public enum GeminiAPIVersion: String, Sendable, Hashable, Codable {
  /// Stable Gemini REST API.
  case v1
  /// Gemini REST API with preview features.
  case v1beta

  /// Default API version segment (`.v1beta`).
  public static let `default`: Self = .v1beta
}

/// The native Gemini protocol family tag, serving Interactions and versioned model discovery.
public enum GeminiAPI: Sendable {}

/// An endpoint for native Gemini model discovery and Interactions.
public typealias GeminiEndpoint = RemoteEndpoint<GeminiAPI>

struct GeminiInferenceRoutes: Sendable {
  let apiVersion: GeminiAPIVersion
  let interactions: InferenceRoute
}

extension RemoteEndpoint where API == GeminiAPI {
  /// The official Gemini service root, without a version or operation suffix.
  public static let geminiBaseURL: URL = {
    guard let url = URL(string: "https://generativelanguage.googleapis.com") else {
      preconditionFailure("Invalid Gemini base URL literal.")
    }
    return url
  }()

  var geminiRoutes: GeminiInferenceRoutes {
    customPayload(as: GeminiInferenceRoutes.self)
  }

  /// The API version shared by discovery and inference.
  public var apiVersion: GeminiAPIVersion { geminiRoutes.apiVersion }

  /// Creates an endpoint at the official Gemini service root for discovery and inference.
  public static func gemini(
    apiVersion: GeminiAPIVersion = .default,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) -> Self {
    guard
      let endpoint = try? gemini(
        baseURL: geminiBaseURL,
        apiVersion: apiVersion,
        authentication: authentication,
        extraHeaders: extraHeaders,
        transport: transport,
      )
    else {
      preconditionFailure("Invalid built-in Gemini endpoint.")
    }
    return endpoint
  }

  /// Creates a native Gemini endpoint at a caller-supplied service root or proxy prefix.
  ///
  /// Supply a service root or proxy prefix. The endpoint always appends the version,
  /// then `models` or `interactions`, even if the prefix already contains these segments.
  ///
  /// - Throws: `RemoteModelError.invalidConfiguration(message:)` for an invalid HTTP(S) address.
  public static func gemini(
    baseURL: URL,
    apiVersion: GeminiAPIVersion = .default,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) throws -> Self {
    let prefix = try EndpointURLResolver.requestPrefix(baseURL)
      .appending(component: apiVersion.rawValue, directoryHint: .notDirectory)
    let models = prefix.appending(path: "models", directoryHint: .notDirectory)
    guard var components = URLComponents(url: models, resolvingAgainstBaseURL: true) else {
      throw RemoteModelError.invalidConfiguration(message: "Invalid Gemini catalog address.")
    }
    EndpointURLResolver.setPaginationItem(
      URLQueryItem(name: "pageSize", value: "1000"), in: &components, removing: ["pageToken"],
    )
    guard let catalogURL = components.url else {
      throw RemoteModelError.invalidConfiguration(message: "Unable to construct the Gemini catalog address.")
    }
    return try Self(
      baseURL: baseURL,
      customPayload: GeminiInferenceRoutes(
        apiVersion: apiVersion,
        interactions: InferenceRoute(prefix: prefix, path: "interactions"),
      ),
      authentication: authentication,
      authStyle: .googleAPIKey,
      extraHeaders: extraHeaders,
      transport: transport,
      catalog: Catalog(
        url: catalogURL,
        pageTokenName: "pageToken",
        resourcePrefix: "models/",
      ),
    )
  }
}
