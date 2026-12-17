import Foundation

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
/// Regardless of the selected wire encoding, ``GeminiInteractionsModel/Executor`` always performs
/// full client-side `@Guide` validation against the original `GenerationSchema` for both structured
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
  public var apiVersion: GeminiAPIVersion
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
  /// Maximum automatic intra-turn `requires_continuation` hops (default: `4`, clamped to `>= 0`;
  /// `0` disables continuations).
  public var maxContinuations: Int {
    didSet { maxContinuations = max(0, maxContinuations) }
  }
  /// Whether to replay prior-turn `thought` steps before the last `user_input` (default: `false`).
  public var replaysPriorTurnReasoning: Bool
  /// Opt-in escape hatch to emit deprecated `temperature`, `top_p`, and `top_k` sampling fields
  /// for legacy Gemini 2.5 models (default: `false`).
  public var sendsDeprecatedSamplingParameters: Bool
  /// Opt-in flag to emit `v1beta`-only `stream_function_call_arguments: true` (default: `false`, omitted).
  public var streamsFunctionCallArguments: Bool
  /// Wire encoding strategy for structured output and tool parameter schemas (default: `.strict`).
  public var schemaEncoding: GeminiSchemaEncoding
  /// Additional HTTP headers merged into outbound requests (default: `[:]`).
  ///
  /// Supply custom authentication credentials via ``RemoteAuthentication`` rather than
  /// `extraHeaders` so ``OutboundRequestObserver`` strips them and ``URLSessionHTTPTransport``
  /// enforces redirect credential protection.
  public var extraHeaders: [String: String]
  /// Per-request HTTP timeout duration passed to ``HTTPTransport`` (default: 120 seconds, clamped
  /// to `>= .zero`; ``URLSessionHTTPTransport`` buckets timeouts to at least `1` second).
  public var requestTimeout: Duration {
    didSet { requestTimeout = max(.zero, requestTimeout) }
  }
  /// Maximum idle duration between dispatched SSE frames before aborting the stream
  /// (default: 60 seconds; `nil` or non-positive values disable the watchdog; ignores
  /// `: keep-alive` comments).
  public var sseIdleTimeout: Duration? {
    didSet { sseIdleTimeout = Duration.normalizedPositiveTimeout(sseIdleTimeout) }
  }
  /// Pre-commit retry policy for transient failures (default: ``RetryPolicy/default``).
  public var retryPolicy: RetryPolicy
  /// Cross-platform `CoreGraphics`/`ImageIO` image encoder settings (default: ``ImageEncoding/default``).
  public var imageEncoding: ImageEncoding
  /// Opt-in inline PDF attachment configuration (disabled by default when `nil`).
  public var pdfAttachments: PDFAttachmentOptions?

  /// Default Gemini Interactions options.
  public static let `default` = GeminiInteractionsOptions()

  /// Creates pure-value protocol options for ``GeminiInteractionsModel`` with clamped bounds.
  public init(
    apiVersion: GeminiAPIVersion = .v1beta,
    storagePolicy: ServerStoragePolicy = .notStored,
    cacheControl: ImplicitCacheControl = .providerDefault,
    thinkingLevel: GeminiThinkingLevel? = nil,
    thinkingSummaries: GeminiThinkingSummaries = .auto,
    imageResolution: GeminiImageResolution = .providerDefault,
    maxContinuations: Int = 4,
    replaysPriorTurnReasoning: Bool = false,
    sendsDeprecatedSamplingParameters: Bool = false,
    streamsFunctionCallArguments: Bool = false,
    schemaEncoding: GeminiSchemaEncoding = .strict,
    extraHeaders: [String: String] = [:],
    requestTimeout: Duration = .seconds(120),
    sseIdleTimeout: Duration? = .seconds(60),
    retryPolicy: RetryPolicy = .default,
    imageEncoding: ImageEncoding = .default,
    pdfAttachments: PDFAttachmentOptions? = nil,
  ) {
    self.apiVersion = apiVersion
    self.storagePolicy = storagePolicy
    self.cacheControl = cacheControl
    self.thinkingLevel = thinkingLevel
    self.thinkingSummaries = thinkingSummaries
    self.imageResolution = imageResolution
    self.maxContinuations = max(0, maxContinuations)
    self.replaysPriorTurnReasoning = replaysPriorTurnReasoning
    self.sendsDeprecatedSamplingParameters = sendsDeprecatedSamplingParameters
    self.streamsFunctionCallArguments = streamsFunctionCallArguments
    self.schemaEncoding = schemaEncoding
    self.extraHeaders = extraHeaders
    self.requestTimeout = max(.zero, requestTimeout)
    self.sseIdleTimeout = Duration.normalizedPositiveTimeout(sseIdleTimeout)
    self.retryPolicy = retryPolicy
    self.imageEncoding = imageEncoding
    self.pdfAttachments = pdfAttachments
  }

  /// Decodes Gemini Interactions options, sanitizing decoded bounds.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      apiVersion: try container.decode(GeminiAPIVersion.self, forKey: .apiVersion),
      storagePolicy: try container.decode(ServerStoragePolicy.self, forKey: .storagePolicy),
      cacheControl: try container.decode(ImplicitCacheControl.self, forKey: .cacheControl),
      thinkingLevel: try container.decodeIfPresent(GeminiThinkingLevel.self, forKey: .thinkingLevel),
      thinkingSummaries: try container.decode(GeminiThinkingSummaries.self, forKey: .thinkingSummaries),
      imageResolution: try container.decode(GeminiImageResolution.self, forKey: .imageResolution),
      maxContinuations: try container.decode(Int.self, forKey: .maxContinuations),
      replaysPriorTurnReasoning: try container.decode(Bool.self, forKey: .replaysPriorTurnReasoning),
      sendsDeprecatedSamplingParameters: try container.decode(Bool.self, forKey: .sendsDeprecatedSamplingParameters),
      streamsFunctionCallArguments: try container.decode(Bool.self, forKey: .streamsFunctionCallArguments),
      schemaEncoding: try container.decode(GeminiSchemaEncoding.self, forKey: .schemaEncoding),
      extraHeaders: try container.decode([String: String].self, forKey: .extraHeaders),
      requestTimeout: try container.decode(Duration.self, forKey: .requestTimeout),
      sseIdleTimeout: try container.decodeIfPresent(Duration.self, forKey: .sseIdleTimeout),
      retryPolicy: try container.decode(RetryPolicy.self, forKey: .retryPolicy),
      imageEncoding: try container.decode(ImageEncoding.self, forKey: .imageEncoding),
      pdfAttachments: try container.decodeIfPresent(PDFAttachmentOptions.self, forKey: .pdfAttachments),
    )
  }
}
