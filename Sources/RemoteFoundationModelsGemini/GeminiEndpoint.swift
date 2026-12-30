public import Foundation
public import RemoteFoundationModelsCore

/// Extensible REST path version selected once for a native Gemini endpoint.
public struct GeminiAPIVersion: RawRepresentable, ExpressibleByStringLiteral, Sendable, Hashable, Codable {
  /// Wire REST version path segment (for example `"v1beta"` or `"v1"`).
  public let rawValue: String

  /// Creates a Gemini API version from its wire path segment.
  public init(rawValue: String) {
    self.rawValue = rawValue
  }

  /// Creates a Gemini API version from a string literal.
  public init(stringLiteral value: String) {
    self.rawValue = value
  }

  /// Default Gemini REST version, including preview features (`"v1beta"`).
  public static let v1beta = Self(rawValue: "v1beta")
  /// Stable Gemini REST API segment (`"v1"`).
  public static let v1 = Self(rawValue: "v1")

  /// Default API version segment (`.v1beta`).
  public static let `default`: Self = .v1beta

  /// Validates that this API version is a single non-empty URL path segment without separators or traversal.
  func validatedPathSegment() throws -> String {
    let trimmed = trimmedRawValue
    guard !trimmed.isEmpty,
      trimmed != ".",
      trimmed != "..",
      !trimmed.unicodeScalars.contains(where: {
        $0 == "/" || $0 == "\\" || $0 == "?" || $0 == "#"
          || $0.properties.isWhitespace || $0.value < 0x20 || $0.value == 0x7F
      })
    else {
      throw RemoteModelError.invalidConfiguration(
        message: "Gemini API version must be a single non-empty path segment."
      )
    }
    return trimmed
  }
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
    apiVersion: GeminiAPIVersion = .v1beta,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) -> Self {
    guard
      let endpoint = try? makeGemini(
        baseURL: geminiBaseURL,
        apiVersion: apiVersion,
        authentication: authentication,
        extraHeaders: extraHeaders,
        transport: transport,
        throwOnInvalidVersion: false,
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
  /// - Throws: `RemoteModelError.invalidConfiguration(message:)` for an invalid HTTP(S) address
  ///   or invalid `apiVersion`.
  public static func gemini(
    baseURL: URL,
    apiVersion: GeminiAPIVersion = .v1beta,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) throws -> Self {
    try makeGemini(
      baseURL: baseURL,
      apiVersion: apiVersion,
      authentication: authentication,
      extraHeaders: extraHeaders,
      transport: transport,
      throwOnInvalidVersion: true,
    )
  }

  private static func makeGemini(
    baseURL: URL,
    apiVersion: GeminiAPIVersion,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String],
    transport: any HTTPTransport,
    throwOnInvalidVersion: Bool,
  ) throws -> Self {
    let versionSegment: String
    let storedVersion: GeminiAPIVersion
    let versionError: String?
    do {
      versionSegment = try apiVersion.validatedPathSegment()
      storedVersion = GeminiAPIVersion(rawValue: versionSegment)
      versionError = nil
    } catch let error as RemoteModelError {
      if throwOnInvalidVersion { throw error }
      versionSegment = apiVersion.rawValue
      storedVersion = apiVersion
      versionError = error.message ?? error.description
    }
    let prefix = try EndpointURLResolver.requestPrefix(baseURL)
      .appending(component: versionSegment, directoryHint: .notDirectory)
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
        apiVersion: storedVersion,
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
        configurationError: versionError,
      ),
    )
  }
}
