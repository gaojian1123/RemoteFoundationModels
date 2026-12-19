extension GeminiInteractionsModel {
  /// Controls implicit server-side prefix caching for Gemini Interactions.
  public enum ImplicitCacheControl: String, Sendable, Hashable, Codable {
    /// Omits `"cache_control"`, delegating to the provider default.
    case providerDefault
    /// Explicitly emits `"cache_control": "off"` to disable server-side implicit prefix caching.
    case off

    /// Default policy delegating prefix caching to the provider (`.providerDefault`).
    public static let `default`: ImplicitCacheControl = .providerDefault
  }

  /// Controls `generation_config.thinking_summaries` on Gemini Interactions requests.
  public enum ThinkingSummaries: String, Sendable, Hashable, Codable {
    /// Allows Gemini to emit thinking summaries automatically.
    case auto
    /// Requests no thinking summaries in response streams.
    case none

    /// Default thinking summaries policy (`.auto`).
    public static let `default`: ThinkingSummaries = .auto
  }

  /// Controls the `resolution` field on inline image content blocks for Gemini Interactions.
  public enum ImageResolution: String, Sendable, Hashable, Codable {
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
    public static let `default`: ImageResolution = .providerDefault

    /// Optional wire string value serialized into inline image blocks, or `nil` when omitted.
    public var wireValue: String? {
      self == .providerDefault ? nil : rawValue
    }
  }

  /// Wire encoding strategy used to serialize structured output and tool parameter schemas
  /// for Gemini Interactions requests.
  ///
  /// Regardless of the selected wire encoding, ``GeminiInteractionsModel/Executor`` always performs
  /// full client-side `@Guide` validation against the original `GenerationSchema` for both structured
  /// outputs and tool call arguments.
  public enum SchemaEncoding: String, Sendable, Hashable, Codable {
    /// Full normalized JSON Schema for both `response_format.schema` and tool parameters.
    case strict
    /// 13-keyword universal JSON Schema subset folding unsupported `@Guide` constraints into
    /// `description` prose for both `response_format.schema` and tool parameters.
    case portable

    /// Default schema encoding (`.strict`).
    public static let `default`: SchemaEncoding = .strict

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
  public struct Options: Sendable, Hashable {
    /// API version segment appended when the base URL omits one (default: `.v1beta`).
    public var apiVersion: GeminiAPIVersion
    /// Implicit server-side prefix caching control (default: `.providerDefault`; `.off` emits `"cache_control": "off"`).
    public var cacheControl: ImplicitCacheControl
    /// Controls `generation_config.thinking_summaries` (default: `.auto`).
    public var thinkingSummaries: ThinkingSummaries
    /// Controls inline image `resolution` (default: `.providerDefault`).
    public var imageResolution: ImageResolution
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
    public var schemaEncoding: SchemaEncoding
    /// Per-request HTTP timeout duration passed to ``HTTPTransport`` (default: 120 seconds, clamped
    /// to `>= .zero`).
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
    public static let `default` = Options()

    /// Creates pure-value protocol options for ``GeminiInteractionsModel`` with clamped bounds.
    public init(
      apiVersion: GeminiAPIVersion = .v1beta,
      cacheControl: ImplicitCacheControl = .providerDefault,
      thinkingSummaries: ThinkingSummaries = .auto,
      imageResolution: ImageResolution = .providerDefault,
      maxContinuations: Int = 4,
      replaysPriorTurnReasoning: Bool = false,
      sendsDeprecatedSamplingParameters: Bool = false,
      streamsFunctionCallArguments: Bool = false,
      schemaEncoding: SchemaEncoding = .strict,
      requestTimeout: Duration = .seconds(120),
      sseIdleTimeout: Duration? = .seconds(60),
      retryPolicy: RetryPolicy = .default,
      imageEncoding: ImageEncoding = .default,
      pdfAttachments: PDFAttachmentOptions? = nil,
    ) {
      self.apiVersion = apiVersion
      self.cacheControl = cacheControl
      self.thinkingSummaries = thinkingSummaries
      self.imageResolution = imageResolution
      self.maxContinuations = max(0, maxContinuations)
      self.replaysPriorTurnReasoning = replaysPriorTurnReasoning
      self.sendsDeprecatedSamplingParameters = sendsDeprecatedSamplingParameters
      self.streamsFunctionCallArguments = streamsFunctionCallArguments
      self.schemaEncoding = schemaEncoding
      self.requestTimeout = max(.zero, requestTimeout)
      self.sseIdleTimeout = Duration.normalizedPositiveTimeout(sseIdleTimeout)
      self.retryPolicy = retryPolicy
      self.imageEncoding = imageEncoding
      self.pdfAttachments = pdfAttachments
    }
  }
}
