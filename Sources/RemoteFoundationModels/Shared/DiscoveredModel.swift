public import Foundation

/// Normalized model metadata returned by `ModelDiscoveryClient`.
///
/// Capability flags are tri-state (`Bool?`): absent provider metadata MUST stay `nil`
/// rather than fabricating `false`.
public struct DiscoveredModel: Sendable, Hashable, Codable {
  /// Lifecycle state reported for a discovered model.
  public enum LifecycleStatus: Sendable, Hashable, Codable {
    /// The model is currently active and available for use.
    case active
    /// The model is deprecated, with an optional sunset date.
    case deprecated(Date?)
    /// The provider did not report lifecycle metadata.
    case unknown
  }

  /// Provider-assigned model identifier.
  public var id: String
  /// Human-readable display name, if provided by the server.
  public var displayName: String?
  /// Organization or vendor owning the model, if reported.
  public var ownedBy: String?
  /// Maximum input context window in tokens, if reported.
  public var contextWindow: Int?
  /// Maximum generated output length in tokens, if reported.
  public var maxOutputTokens: Int?
  /// Whether the model accepts image/vision inputs, if reported.
  public var supportsVision: Bool?
  /// Whether the model supports tool/function calling, if reported.
  public var supportsToolCalling: Bool?
  /// Whether the model supports structured JSON output, if reported.
  public var supportsStructuredOutput: Bool?
  /// Whether the model exposes reasoning/thinking capabilities, if reported.
  public var supportsReasoning: Bool?
  /// Lifecycle state of the model.
  public var lifecycleStatus: LifecycleStatus
  /// Non-destructive heuristic hint indicating whether this model appears suitable for chat/text generation.
  public var isLikelyChatModel: Bool
  /// Verbatim raw provider object for downstream vendor-specific enrichment.
  public var rawMetadata: JSONObject?

  /// Creates a normalized discovered model descriptor.
  public init(
    id: String,
    displayName: String? = nil,
    ownedBy: String? = nil,
    contextWindow: Int? = nil,
    maxOutputTokens: Int? = nil,
    supportsVision: Bool? = nil,
    supportsToolCalling: Bool? = nil,
    supportsStructuredOutput: Bool? = nil,
    supportsReasoning: Bool? = nil,
    lifecycleStatus: LifecycleStatus = .unknown,
    isLikelyChatModel: Bool = true,
    rawMetadata: JSONObject? = nil,
  ) {
    self.id = id
    self.displayName = displayName
    self.ownedBy = ownedBy
    self.contextWindow = contextWindow
    self.maxOutputTokens = maxOutputTokens
    self.supportsVision = supportsVision
    self.supportsToolCalling = supportsToolCalling
    self.supportsStructuredOutput = supportsStructuredOutput
    self.supportsReasoning = supportsReasoning
    self.lifecycleStatus = lifecycleStatus
    self.isLikelyChatModel = isLikelyChatModel
    self.rawMetadata = rawMetadata
  }
}

/// Standard remote discovery protocol family.
public enum ModelDiscoveryProtocol: Sendable, Hashable, Codable {
  /// OpenAI-compatible `GET .../models` with smart version-segment normalization and lenient envelopes.
  case openAICompatible
  /// Google Gemini native `GET .../{apiVersion}/models?pageSize=1000` with `x-goog-api-key` and `nextPageToken`.
  case geminiNative(apiVersion: GeminiAPIVersion = .v1beta)
}

/// Authentication header style for custom discovery endpoints.
public enum ModelDiscoveryAuthStyle: String, Sendable, Hashable, Codable {
  /// Sends credentials as `Authorization: Bearer <token>`.
  case bearer
  /// Sends credentials via Google's `x-goog-api-key` header.
  case googleAPIKey

  /// Default authentication header style (`.bearer`).
  public static let `default`: ModelDiscoveryAuthStyle = .bearer

  var wireStyle: ProtocolAuthHeaderStyle {
    switch self {
    case .bearer: return .bearer
    case .googleAPIKey: return .googleAPIKey
    }
  }
}

/// Single page returned by a custom discovery response parser.
public struct ModelDiscoveryPage: Sendable, Hashable, Codable {
  /// Normalized models parsed from this page.
  public var models: [DiscoveredModel]
  /// Direct URL for fetching the next page, if any.
  public var nextPageURL: URL?
  /// Opaque pagination token for the next page, if any.
  public var nextPageToken: String?
  /// Cursor model ID for cursor-based pagination, if any.
  public var nextCursorID: String?

  /// Creates a single parsed model-discovery page.
  public init(
    models: [DiscoveredModel],
    nextPageURL: URL? = nil,
    nextPageToken: String? = nil,
    nextCursorID: String? = nil,
  ) {
    self.models = models
    self.nextPageURL = nextPageURL
    self.nextPageToken = nextPageToken
    self.nextCursorID = nextCursorID
  }
}

/// Escape hatch allowing callers to inject vendor-specific discovery URLs, headers,
/// or response parsers without embedding vendor logic inside `RemoteFoundationModels`.
public struct ModelDiscoveryCustomEndpoint: Sendable {
  /// Explicit discovery endpoint URL to query.
  public var requestURL: URL
  /// Additional HTTP headers sent with each discovery request.
  public var extraHeaders: [String: String]
  /// Header format used to attach authentication credentials.
  public var authStyle: ModelDiscoveryAuthStyle
  /// Optional custom parser converting raw response bytes into a ``ModelDiscoveryPage``.
  ///
  /// When `nil`, ``ModelDiscoveryClient`` uses its built-in lenient multi-envelope JSON parser.
  public var responseParser: (@Sendable (Data) throws -> ModelDiscoveryPage)?

  /// Creates a custom model-discovery endpoint specification.
  public init(
    requestURL: URL,
    extraHeaders: [String: String] = [:],
    authStyle: ModelDiscoveryAuthStyle = .bearer,
    responseParser: (@Sendable (Data) throws -> ModelDiscoveryPage)? = nil,
  ) {
    self.requestURL = requestURL
    self.extraHeaders = extraHeaders
    self.authStyle = authStyle
    self.responseParser = responseParser
  }
}
