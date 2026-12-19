extension GeminiInteractionsModel {
  /// Controls implicit prefix cache writes independently of conversation storage.
  public enum CacheWrites: String, Sendable, Hashable, Codable {
    /// Omits `"cache_control"`, delegating to the provider default.
    case providerDefault
    /// Request no new writes for this turn while still allowing reads of cached prefixes.
    case off

    /// Leave cache writes to the provider.
    public static let `default`: CacheWrites = .providerDefault
  }

  /// How to request function arguments from Gemini.
  public enum FunctionCallArguments: String, Sendable, Hashable, Codable {
    /// Omit the streaming parameter.
    case providerDefault
    /// Request argument fragments for active functions on `v1beta` only.
    case streamingPreview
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
    case normalized
    /// Send a reduced set of keywords, folding selected constraints into `description` hints.
    case reduced

    /// Default schema encoding (`.normalized`).
    public static let `default`: SchemaEncoding = .normalized

    var preparedEncoding: PreparedGenerationSchema.Encoding {
      switch self {
      case .normalized:
        .strict
      case .reduced:
        .portable
      }
    }
  }

  /// Pure-value protocol options for `GeminiInteractionsModel` (zero credentials or closures).
  public struct Options: Sendable, Hashable {
    /// Inference timeouts and retries.
    public var execution: ExecutionPolicy
    /// Local image encoding and opt-in PDF input.
    public var attachments: AttachmentPolicy
    /// Wire encoding for structured output and tool parameters.
    public var schemaEncoding: SchemaEncoding
    /// Whether to request that the service skip new prefix cache writes.
    public var cacheWrites: CacheWrites
    /// Controls `generation_config.thinking_summaries` (default: `.auto`).
    public var thinkingSummaries: ThinkingSummaries
    /// Controls inline image `resolution` (default: `.providerDefault`).
    public var imageResolution: ImageResolution
    /// Maximum automatic intra-turn `requires_continuation` hops (default: `4`, clamped to `>= 0`;
    /// `0` disables continuations).
    public var maxContinuations: Int {
      didSet { maxContinuations = max(0, maxContinuations) }
    }
    /// Opt in to streaming function arguments without changing when a tool may run.
    public var functionCallArguments: FunctionCallArguments

    /// Default Gemini Interactions options.
    public static let `default` = Options()

    /// Creates pure-value protocol options for ``GeminiInteractionsModel`` with clamped bounds.
    public init(
      execution: ExecutionPolicy = .default,
      attachments: AttachmentPolicy = .default,
      schemaEncoding: SchemaEncoding = .default,
      cacheWrites: CacheWrites = .providerDefault,
      thinkingSummaries: ThinkingSummaries = .auto,
      imageResolution: ImageResolution = .providerDefault,
      maxContinuations: Int = 4,
      functionCallArguments: FunctionCallArguments = .providerDefault,
    ) {
      self.execution = execution
      self.attachments = attachments
      self.schemaEncoding = schemaEncoding
      self.cacheWrites = cacheWrites
      self.thinkingSummaries = thinkingSummaries
      self.imageResolution = imageResolution
      self.maxContinuations = max(0, maxContinuations)
      self.functionCallArguments = functionCallArguments
    }
  }
}
