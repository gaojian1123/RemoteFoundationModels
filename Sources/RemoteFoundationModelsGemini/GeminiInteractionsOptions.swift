public import RemoteFoundationModelsCore

extension ModelSupport {
  /// Default support for ``GeminiInteractionsModel``, including text, PDFs, Office/OpenDocument
  /// files, Gemini audio inputs, and image, audio, citation, and hosted-tool data outputs.
  public static let geminiInteractions = ModelSupport(
    fileInputs: [
      .utf8Text, .document(.pdf), .document(.doc), .document(.docx), .document(.dotx),
      .document(.xls), .document(.xlsx), .document(.ppt), .document(.pptx),
      .document(.odt), .document(.ods), .document(.odp),
      .audio(.wav), .audio(.mp3), .audio(.aiff), .audio(.aac), .audio(.ogg),
      .audio(.flac), .audio(.m4a), .audio(.opus), .audio(.webm), .audio(.linearPCM),
    ],
    dataOutputs: Set<DataOutput>([.image(.png), .image(.jpeg), .image(.webp), .citations, .hostedToolOutputs])
      .union(DataOutput.allAudio),
  )
}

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
    /// Request argument fragments for active functions (currently requires a `v1beta` Gemini endpoint).
    case streaming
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

  /// Extensible `resolution` identifier serialized on inline image content blocks for Gemini Interactions.
  public struct ImageResolution: RawRepresentable, ExpressibleByStringLiteral, Sendable, Hashable, Codable {
    /// Wire image tokenization resolution string (for example `"high"` or `"ultra_high"`).
    public let rawValue: String

    /// Creates an image resolution from its wire string.
    public init(rawValue: String) {
      self.rawValue = rawValue
    }

    /// Creates an image resolution from a string literal.
    public init(stringLiteral value: String) {
      self.rawValue = value
    }

    /// Low image tokenization resolution (`"low"`).
    public static let low = Self(rawValue: "low")
    /// Medium image tokenization resolution (`"medium"`).
    public static let medium = Self(rawValue: "medium")
    /// High image tokenization resolution (`"high"`).
    public static let high = Self(rawValue: "high")
    /// Ultra-high image tokenization resolution (`"ultra_high"`).
    public static let ultraHigh = Self(rawValue: "ultra_high")
  }

  /// Pure-value protocol options for `GeminiInteractionsModel` (zero credentials or closures).
  public struct Options: RemoteModelOptions {
    /// Inference timeouts and retries.
    public var execution: ExecutionPolicy
    /// Local image encoding, independent of the server's ``imageResolution`` setting.
    public var imageEncoding: ImageEncoding
    /// Whether to request that the service skip new prefix cache writes.
    public var cacheWrites: CacheWrites
    /// Controls `generation_config.thinking_summaries` (default: `.auto`).
    public var thinkingSummaries: ThinkingSummaries
    /// Optional inline image `resolution` (`nil` omits `"resolution"` so Gemini chooses its default).
    public var imageResolution: ImageResolution?
    /// Maximum automatic intra-turn `requires_continuation` hops (default: `4`, clamped to `>= 0`;
    /// `0` disables continuations).
    public var maxContinuations: Int {
      didSet { maxContinuations = max(0, maxContinuations) }
    }
    /// Opt in to streaming function arguments without changing when a tool may run.
    public var functionCallArguments: FunctionCallArguments
    /// Default output formats inherited by ``TurnControls/responseFormats``.
    ///
    /// These defaults do not restrict which formats a turn can request. `nil` leaves the format
    /// unspecified or lets a structured request supply its text schema. `[]` sends an empty array.
    /// Explicit formats must include `.text` for structured output.
    public var responseFormats: [ResponseFormat]?
    /// Default speech synthesis voice or speaker mapping, overridable via ``TurnControls/speechConfig``.
    public var speechConfig: SpeechConfig?
    /// Controls same-origin stateless replay of historical `model_output` media steps (default `.allTurns`).
    public var mediaReplay: MediaReplay

    /// Default Gemini Interactions options.
    public static let `default` = Options()

    /// Creates pure-value protocol options for ``GeminiInteractionsModel`` with clamped bounds.
    public init(
      execution: ExecutionPolicy = .default,
      imageEncoding: ImageEncoding = .default,
      cacheWrites: CacheWrites = .providerDefault,
      thinkingSummaries: ThinkingSummaries = .auto,
      imageResolution: ImageResolution? = nil,
      maxContinuations: Int = 4,
      functionCallArguments: FunctionCallArguments = .providerDefault,
      responseFormats: [ResponseFormat]? = nil,
      speechConfig: SpeechConfig? = nil,
      mediaReplay: MediaReplay = .default,
    ) {
      self.execution = execution
      self.imageEncoding = imageEncoding
      self.cacheWrites = cacheWrites
      self.thinkingSummaries = thinkingSummaries
      self.imageResolution = imageResolution
      self.maxContinuations = max(0, maxContinuations)
      self.functionCallArguments = functionCallArguments
      self.responseFormats = responseFormats
      self.speechConfig = speechConfig
      self.mediaReplay = mediaReplay
    }
  }
}
