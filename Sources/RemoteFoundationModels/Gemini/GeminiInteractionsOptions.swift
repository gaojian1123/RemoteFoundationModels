import Foundation

/// API version path segment used by `GeminiInteractionsModel`.
public enum GeminiInteractionsAPIVersion: Sendable, Hashable, Codable {
  /// Default REST path segment (`v1beta`) used by the Gemini Interactions endpoint.
  ///
  /// The `v1beta` segment identifies Google's REST URL routing path rather than API maturity;
  /// the Gemini Interactions API is generally available (GA) while remaining served under
  /// `/v1beta/interactions`.
  case v1beta
  /// Stable Interactions API segment (`v1`).
  case v1
  /// Alpha Interactions API segment (`v1alpha`).
  case v1alpha
  /// Custom version segment supplied by the caller.
  case custom(String)

  /// Default API version segment (`.v1beta`).
  public static let `default`: GeminiInteractionsAPIVersion = .v1beta

  /// Normalized path segment string without leading or trailing slashes.
  public var pathSegment: String {
    switch self {
    case .v1beta:
      return "v1beta"
    case .v1:
      return "v1"
    case .v1alpha:
      return "v1alpha"
    case .custom(let raw):
      let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\r\n"))
      return trimmed.isEmpty ? "v1beta" : trimmed
    }
  }
}

/// Controls `generation_config.thinking_summaries` on Gemini Interactions requests.
public enum GeminiThinkingSummaries: String, Sendable, Hashable, Codable {
  /// Allows Gemini to emit thinking summaries automatically.
  case auto
  /// Requests no thinking summaries in response streams.
  case none

  /// Default thinking summaries policy (`.auto`).
  public static let `default`: GeminiThinkingSummaries = .auto
}

/// Optional default `generation_config.thinking_level` used when `ContextOptions.reasoningLevel`
/// is not specified on an individual request.
public enum GeminiThinkingLevel: Sendable, Hashable, Codable {
  /// Minimal reasoning budget (`"minimal"`).
  case minimal
  /// Low reasoning budget (`"low"`).
  case low
  /// Medium reasoning budget (`"medium"`).
  case medium
  /// High reasoning budget (`"high"`).
  case high
  /// Extra-high reasoning budget (`"xhigh"`).
  case xhigh
  /// Custom provider-specific thinking level string.
  case custom(String)

  /// Wire string value serialized into `generation_config.thinking_level`.
  public var wireValue: String {
    switch self {
    case .minimal:
      return "minimal"
    case .low:
      return "low"
    case .medium:
      return "medium"
    case .high:
      return "high"
    case .xhigh:
      return "xhigh"
    case .custom(let value):
      return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
  }
}

/// Controls the `resolution` field on inline image content blocks for Gemini Interactions.
public enum GeminiImageResolution: String, Sendable, Hashable, Codable {
  /// Omits `"resolution"`, letting the Gemini endpoint choose its default.
  case providerDefault
  /// Low image tokenization resolution (`"low"`).
  case low
  /// Medium image tokenization resolution (`"medium"`).
  case medium
  /// High image tokenization resolution (`"high"`).
  case high
  /// Ultra-high image tokenization resolution (`"ultra_high"`).
  case ultraHigh = "ultra_high"

  /// Default resolution policy (`.providerDefault`).
  public static let `default`: GeminiImageResolution = .providerDefault

  /// Optional wire string value serialized into inline image blocks, or `nil` when omitted.
  public var wireValue: String? {
    switch self {
    case .providerDefault:
      return nil
    case .low:
      return "low"
    case .medium:
      return "medium"
    case .high:
      return "high"
    case .ultraHigh:
      return "ultra_high"
    }
  }
}

/// Wire encoding strategy used to serialize structured output and tool parameter schemas
/// for Gemini Interactions requests.
///
/// Regardless of the selected wire encoding, ``GeminiInteractionsExecutor`` always performs full
/// client-side `@Guide` validation against the original `GenerationSchema` for both structured
/// outputs and tool call arguments.
public enum GeminiSchemaEncoding: String, Sendable, Hashable, Codable {
  /// Full normalized JSON Schema for both `response_format.schema` and tool parameters.
  case strict
  /// 13-keyword universal JSON Schema subset folding unsupported `@Guide` constraints into
  /// `description` prose for both `response_format.schema` and tool parameters.
  case portable

  /// Default schema encoding (`.strict`).
  public static let `default`: GeminiSchemaEncoding = .strict

  var preparedEncoding: PreparedGenerationSchema.Encoding {
    switch self {
    case .strict:
      .strict
    case .portable:
      .portable
    }
  }
}

/// Pure-value protocol options for `GeminiInteractionsModel` (zero credentials or closures).
public struct GeminiInteractionsOptions: Sendable, Hashable, Codable {
  /// API version segment appended when the base URL omits one (default: `.v1beta`).
  public var apiVersion: GeminiInteractionsAPIVersion
  /// Server-side storage policy (default: `.notStored` -> `"store": false`).
  public var storagePolicy: ServerStoragePolicy
  /// Implicit server-side prefix caching control (default: `.providerDefault`; `.off` emits `"cache_control": "off"`).
  public var cacheControl: ImplicitCacheControl
  /// Optional fallback `thinking_level` when `ContextOptions.reasoningLevel` is `nil` (default: `nil`).
  public var thinkingLevel: GeminiThinkingLevel?
  /// Controls `generation_config.thinking_summaries` (default: `.auto`).
  public var thinkingSummaries: GeminiThinkingSummaries
  /// Controls inline image `resolution` (default: `.providerDefault`).
  public var imageResolution: GeminiImageResolution
  /// Cross-platform `CoreGraphics`/`ImageIO` image encoder settings (default: ``ImageEncoding/default``).
  public var imageEncoding: ImageEncoding
  /// Maximum automatic intra-turn `requires_continuation` hops (default: `4`; clamped to `>= 0`
  /// in ``init(apiVersion:storagePolicy:cacheControl:thinkingLevel:thinkingSummaries:imageResolution:imageEncoding:maxContinuations:replaysPriorTurnReasoning:sendsDeprecatedSamplingParameters:streamFunctionCallArguments:schemaEncoding:retryPolicy:requestTimeout:sseIdleTimeout:pdfAttachments:)``,
  /// where `0` disables continuations).
  public var maxContinuations: Int
  /// Whether to replay prior-turn `thought` steps before the last `user_input` (default: `false`).
  public var replaysPriorTurnReasoning: Bool
  /// Opt-in escape hatch to emit deprecated `temperature`, `top_p`, and `top_k` sampling fields
  /// for legacy Gemini 2.5 models (default: `false`).
  public var sendsDeprecatedSamplingParameters: Bool
  /// Opt-in flag to emit `v1beta`-only `stream_function_call_arguments: true` (default: `false`, omitted).
  public var streamFunctionCallArguments: Bool
  /// Wire encoding strategy for structured output and tool parameter schemas (default: `.strict`).
  public var schemaEncoding: GeminiSchemaEncoding
  /// Pre-commit retry policy for transient failures (default: ``RetryPolicy/default``).
  public var retryPolicy: RetryPolicy
  /// Per-request HTTP timeout duration passed to ``HTTPTransport`` (default: 120 seconds).
  public var requestTimeout: Duration
  /// Maximum idle duration between dispatched SSE frames before aborting the stream
  /// (default: 60 seconds; ignores `: keep-alive` comments).
  public var sseIdleTimeout: Duration
  /// Opt-in inline PDF attachment configuration (disabled by default when `nil`).
  public var pdfAttachments: PDFAttachmentOptions?

  /// Creates pure-value protocol options for ``GeminiInteractionsModel`` (clamping negative
  /// `maxContinuations` to `0`).
  public init(
    apiVersion: GeminiInteractionsAPIVersion = .v1beta,
    storagePolicy: ServerStoragePolicy = .notStored,
    cacheControl: ImplicitCacheControl = .providerDefault,
    thinkingLevel: GeminiThinkingLevel? = nil,
    thinkingSummaries: GeminiThinkingSummaries = .auto,
    imageResolution: GeminiImageResolution = .providerDefault,
    imageEncoding: ImageEncoding = .default,
    maxContinuations: Int = 4,
    replaysPriorTurnReasoning: Bool = false,
    sendsDeprecatedSamplingParameters: Bool = false,
    streamFunctionCallArguments: Bool = false,
    schemaEncoding: GeminiSchemaEncoding = .strict,
    retryPolicy: RetryPolicy = .default,
    requestTimeout: Duration = .seconds(120),
    sseIdleTimeout: Duration = .seconds(60),
    pdfAttachments: PDFAttachmentOptions? = nil,
  ) {
    self.apiVersion = apiVersion
    self.storagePolicy = storagePolicy
    self.cacheControl = cacheControl
    self.thinkingLevel = thinkingLevel
    self.thinkingSummaries = thinkingSummaries
    self.imageResolution = imageResolution
    self.imageEncoding = imageEncoding
    self.maxContinuations = max(0, maxContinuations)
    self.replaysPriorTurnReasoning = replaysPriorTurnReasoning
    self.sendsDeprecatedSamplingParameters = sendsDeprecatedSamplingParameters
    self.streamFunctionCallArguments = streamFunctionCallArguments
    self.schemaEncoding = schemaEncoding
    self.retryPolicy = retryPolicy
    self.requestTimeout = requestTimeout
    self.sseIdleTimeout = sseIdleTimeout
    self.pdfAttachments = pdfAttachments
  }
}
