public import Foundation

/// Normalized model metadata returned by `ModelDiscoveryClient`.
/// Capability flags are tri-state (`Bool?`): absent provider metadata MUST stay `nil`
/// rather than fabricating `false`.
public struct DiscoveredModel: Sendable, Hashable, Codable {
    public enum LifecycleStatus: Sendable, Hashable, Codable {
        case active
        case deprecated(Date?)
        case unknown
    }

    public var id: String
    public var displayName: String?
    public var ownedBy: String?
    public var contextWindow: Int?
    public var maxOutputTokens: Int?
    public var supportsVision: Bool?
    public var supportsToolCalling: Bool?
    public var supportsStructuredOutput: Bool?
    public var supportsReasoning: Bool?
    public var lifecycleStatus: LifecycleStatus
    /// Non-destructive heuristic hint indicating whether this model appears suitable for chat/text generation.
    public var isLikelyChatModel: Bool
    /// Verbatim raw provider object for downstream vendor-specific enrichment.
    public var rawMetadata: JSONObject?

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
        rawMetadata: JSONObject? = nil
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
public enum ModelDiscoveryProtocol: Sendable, Hashable {
    /// OpenAI-compatible `GET .../models` with smart version-segment normalization and lenient envelopes.
    case openAICompatible
    /// Google Gemini native `GET .../{apiVersion}/models?pageSize=1000` with `x-goog-api-key` and `nextPageToken`.
    case geminiNative(apiVersion: String = "v1beta")
}

/// Authentication header style for custom discovery endpoints.
public enum ModelDiscoveryAuthStyle: Sendable, Hashable {
    case bearer
    case googleAPIKey

    package var wireStyle: ProtocolAuthHeaderStyle {
        switch self {
        case .bearer: return .bearer
        case .googleAPIKey: return .googleAPIKey
        }
    }
}

/// Single page returned by a custom discovery response parser.
public struct ModelDiscoveryPage: Sendable, Equatable {
    public var models: [DiscoveredModel]
    public var nextPageURL: URL?
    public var nextPageToken: String?
    public var nextCursorID: String?

    public init(
        models: [DiscoveredModel],
        nextPageURL: URL? = nil,
        nextPageToken: String? = nil,
        nextCursorID: String? = nil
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
    public var requestURL: URL
    public var extraHeaders: [String: String]
    public var authHeaderStyle: ModelDiscoveryAuthStyle
    public var responseParser: (@Sendable (Data) throws -> ModelDiscoveryPage)?

    public init(
        requestURL: URL,
        extraHeaders: [String: String] = [:],
        authHeaderStyle: ModelDiscoveryAuthStyle = .bearer,
        responseParser: (@Sendable (Data) throws -> ModelDiscoveryPage)? = nil
    ) {
        self.requestURL = requestURL
        self.extraHeaders = extraHeaders
        self.authHeaderStyle = authHeaderStyle
        self.responseParser = responseParser
    }
}
