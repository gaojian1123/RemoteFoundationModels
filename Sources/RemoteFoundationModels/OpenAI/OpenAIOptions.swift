import Foundation

/// Wire encoding strategy used to serialize structured output and tool parameter schemas
/// for OpenAI Chat Completions and Responses requests.
///
/// Regardless of the selected wire encoding, adapters always perform full client-side `@Guide`
/// validation against the original `GenerationSchema` for both structured outputs and tool call
/// arguments.
public enum OpenAISchemaEncoding: String, Sendable, Hashable, Codable {
  /// Full normalized JSON Schema (`json_schema` with `strict: true` for structured outputs,
  /// and full normalized schemas for tool parameters).
  ///
  /// Whether function tool definitions emit `"strict": true` is controlled independently by
  /// ``OpenAIChatCompletionsOptions/usesStrictToolSchemas`` and
  /// ``OpenAIResponsesOptions/usesStrictToolSchemas``.
  case strict
  /// 13-keyword universal JSON Schema subset folding unsupported `@Guide` constraints into
  /// `description` prose for both structured outputs (still using `json_schema` with
  /// `strict: true`) and tool parameters.
  case portable
  /// Prompt-guided `json_object` wire format with Markdown code fence stripping for structured
  /// outputs, and the 13-keyword portable JSON Schema subset for tool parameters.
  case jsonObject

  /// Default schema encoding (`.strict`).
  public static let `default`: OpenAISchemaEncoding = .strict

  var preparedEncoding: PreparedGenerationSchema.Encoding {
    switch self {
    case .strict:
      .strict
    case .portable:
      .portable
    case .jsonObject:
      .jsonObject
    }
  }
}

/// Controls how Chat Completions replays assistant reasoning across turns.
public enum OpenAIChatReasoningDialect: String, Sendable, Hashable, Codable {
  /// Automatically replays using the same dialect captured from same-origin responses.
  case auto
  /// Never replays reasoning fields on outbound assistant messages.
  case notSent
  /// Replays DeepSeek-style `reasoning_content`.
  case reasoningContent
  /// Replays Groq/Ollama/vLLM `reasoning` and OpenRouter `reasoning_details`.
  case reasoning
  /// Replays Gemini OpenAI-compat `extra_content.google.thought_signature`
  /// (substituting `"skip_thought_signature_validator"` on foreign-origin tool calls).
  case googleThoughtSignature

  /// Default reasoning replay dialect (`.auto`).
  public static let `default`: OpenAIChatReasoningDialect = .auto
}

/// Pure-value options for `OpenAIChatCompletionsModel`.
public struct OpenAIChatCompletionsOptions: Sendable, Hashable, Codable {
  /// Dialect used when replaying assistant reasoning fields across turns.
  public var reasoningDialect: OpenAIChatReasoningDialect
  /// Splits leading `<think>...</think>` / `<thinking>...</thinking>` blocks into reasoning
  /// ONLY when structured reasoning fields (`reasoning_content`, `reasoning`, `reasoning_details`) are absent.
  public var extractsTaggedReasoning: Bool
  /// When `false` (default), prunes reasoning entries preceding the last user prompt while
  /// always preserving current-turn reasoning during active tool loops.
  public var replaysPriorTurnReasoning: Bool
  /// Wire encoding strategy for structured output and tool parameter schemas (default: `.strict`).
  public var schemaEncoding: OpenAISchemaEncoding
  /// Whether function tool definitions emit `"strict": true` (default: `true`).
  public var usesStrictToolSchemas: Bool
  /// Whether token limits are serialized as legacy `max_tokens` instead of `max_completion_tokens`
  /// (default: `false`).
  public var usesLegacyMaxTokens: Bool
  /// Whether streaming requests include `stream_options: {"include_usage": true}` (default: `true`).
  public var includesStreamUsage: Bool
  /// Optional explicit `parallel_tool_calls` boolean (omitted when `nil`).
  public var parallelToolCalls: Bool?
  /// Additional HTTP headers merged into outbound requests (default: `[:]`).
  ///
  /// Supply custom authentication credentials via ``RemoteAuthentication`` rather than
  /// `extraHeaders` so ``OutboundRequestObserver`` strips them and ``URLSessionHTTPTransport``
  /// enforces redirect credential protection.
  public var extraHeaders: [String: String]
  /// Per-request HTTP timeout duration (default: 120 seconds, clamped to `>= .zero`;
  /// ``URLSessionHTTPTransport`` buckets timeouts to at least `1` second).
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
  /// Image normalization and encoding policy for vision attachments (default: ``ImageEncoding/default``).
  public var imageEncoding: ImageEncoding
  /// Opt-in inline PDF attachment configuration (disabled by default when `nil`).
  public var pdfAttachments: PDFAttachmentOptions?

  /// Default Chat Completions options.
  public static let `default` = OpenAIChatCompletionsOptions()

  /// Creates pure-value configuration options for `OpenAIChatCompletionsModel`.
  public init(
    reasoningDialect: OpenAIChatReasoningDialect = .auto,
    extractsTaggedReasoning: Bool = true,
    replaysPriorTurnReasoning: Bool = false,
    schemaEncoding: OpenAISchemaEncoding = .strict,
    usesStrictToolSchemas: Bool = true,
    usesLegacyMaxTokens: Bool = false,
    includesStreamUsage: Bool = true,
    parallelToolCalls: Bool? = nil,
    extraHeaders: [String: String] = [:],
    requestTimeout: Duration = .seconds(120),
    sseIdleTimeout: Duration? = .seconds(60),
    retryPolicy: RetryPolicy = .default,
    imageEncoding: ImageEncoding = .default,
    pdfAttachments: PDFAttachmentOptions? = nil,
  ) {
    self.reasoningDialect = reasoningDialect
    self.extractsTaggedReasoning = extractsTaggedReasoning
    self.replaysPriorTurnReasoning = replaysPriorTurnReasoning
    self.schemaEncoding = schemaEncoding
    self.usesStrictToolSchemas = usesStrictToolSchemas
    self.usesLegacyMaxTokens = usesLegacyMaxTokens
    self.includesStreamUsage = includesStreamUsage
    self.parallelToolCalls = parallelToolCalls
    self.extraHeaders = extraHeaders
    self.requestTimeout = max(.zero, requestTimeout)
    self.sseIdleTimeout = Duration.normalizedPositiveTimeout(sseIdleTimeout)
    self.retryPolicy = retryPolicy
    self.imageEncoding = imageEncoding
    self.pdfAttachments = pdfAttachments
  }

  /// Decodes Chat Completions options, sanitizing decoded timeout bounds.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      reasoningDialect: try container.decode(OpenAIChatReasoningDialect.self, forKey: .reasoningDialect),
      extractsTaggedReasoning: try container.decode(Bool.self, forKey: .extractsTaggedReasoning),
      replaysPriorTurnReasoning: try container.decode(Bool.self, forKey: .replaysPriorTurnReasoning),
      schemaEncoding: try container.decode(OpenAISchemaEncoding.self, forKey: .schemaEncoding),
      usesStrictToolSchemas: try container.decode(Bool.self, forKey: .usesStrictToolSchemas),
      usesLegacyMaxTokens: try container.decode(Bool.self, forKey: .usesLegacyMaxTokens),
      includesStreamUsage: try container.decode(Bool.self, forKey: .includesStreamUsage),
      parallelToolCalls: try container.decodeIfPresent(Bool.self, forKey: .parallelToolCalls),
      extraHeaders: try container.decode([String: String].self, forKey: .extraHeaders),
      requestTimeout: try container.decode(Duration.self, forKey: .requestTimeout),
      sseIdleTimeout: try container.decodeIfPresent(Duration.self, forKey: .sseIdleTimeout),
      retryPolicy: try container.decode(RetryPolicy.self, forKey: .retryPolicy),
      imageEncoding: try container.decode(ImageEncoding.self, forKey: .imageEncoding),
      pdfAttachments: try container.decodeIfPresent(PDFAttachmentOptions.self, forKey: .pdfAttachments),
    )
  }
}

/// Pure-value options for `OpenAIResponsesModel`.
public struct OpenAIResponsesOptions: Sendable, Hashable, Codable {
  /// Server-side storage policy.
  ///
  /// Defaults to `.notStored` (explicit `"store": false`).
  public var storagePolicy: ServerStoragePolicy
  /// Whether to emit `"include": ["reasoning.encrypted_content"]` when `storagePolicy == .notStored`
  /// (default: `true`).
  public var includesEncryptedReasoning: Bool
  /// When `false` (default), prunes reasoning entries preceding the last user prompt while
  /// always preserving current-turn reasoning during active tool loops.
  public var replaysPriorTurnReasoning: Bool
  /// Whether server-assigned item IDs are preserved when replaying prior output items in
  /// `input` (default: `true`).
  ///
  /// Set to `false` for stateless gateways that reject replayed IDs.
  public var replaysItemIDs: Bool
  /// Wire encoding strategy for structured output and tool parameter schemas (default: `.strict`).
  public var schemaEncoding: OpenAISchemaEncoding
  /// Whether function tool definitions emit `"strict": true` (default: `true`).
  ///
  /// When `false`, `"strict": false` is emitted explicitly because OpenAI Responses defaults
  /// omitted `strict` to `true`.
  public var usesStrictToolSchemas: Bool
  /// Optional explicit `parallel_tool_calls` boolean (omitted when `nil`).
  public var parallelToolCalls: Bool?
  /// Additional HTTP headers merged into outbound requests (default: `[:]`).
  ///
  /// Supply custom authentication credentials via ``RemoteAuthentication`` rather than
  /// `extraHeaders` so ``OutboundRequestObserver`` strips them and ``URLSessionHTTPTransport``
  /// enforces redirect credential protection.
  public var extraHeaders: [String: String]
  /// Per-request HTTP timeout duration (default: 120 seconds, clamped to `>= .zero`;
  /// ``URLSessionHTTPTransport`` buckets timeouts to at least `1` second).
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
  /// Image normalization and encoding policy for vision attachments (default: ``ImageEncoding/default``).
  public var imageEncoding: ImageEncoding
  /// Opt-in inline PDF attachment configuration (disabled by default when `nil`).
  public var pdfAttachments: PDFAttachmentOptions?

  /// Default Responses API options.
  public static let `default` = OpenAIResponsesOptions()

  /// Creates pure-value configuration options for `OpenAIResponsesModel`.
  public init(
    storagePolicy: ServerStoragePolicy = .notStored,
    includesEncryptedReasoning: Bool = true,
    replaysPriorTurnReasoning: Bool = false,
    replaysItemIDs: Bool = true,
    schemaEncoding: OpenAISchemaEncoding = .strict,
    usesStrictToolSchemas: Bool = true,
    parallelToolCalls: Bool? = nil,
    extraHeaders: [String: String] = [:],
    requestTimeout: Duration = .seconds(120),
    sseIdleTimeout: Duration? = .seconds(60),
    retryPolicy: RetryPolicy = .default,
    imageEncoding: ImageEncoding = .default,
    pdfAttachments: PDFAttachmentOptions? = nil,
  ) {
    self.storagePolicy = storagePolicy
    self.includesEncryptedReasoning = includesEncryptedReasoning
    self.replaysPriorTurnReasoning = replaysPriorTurnReasoning
    self.replaysItemIDs = replaysItemIDs
    self.schemaEncoding = schemaEncoding
    self.usesStrictToolSchemas = usesStrictToolSchemas
    self.parallelToolCalls = parallelToolCalls
    self.extraHeaders = extraHeaders
    self.requestTimeout = max(.zero, requestTimeout)
    self.sseIdleTimeout = Duration.normalizedPositiveTimeout(sseIdleTimeout)
    self.retryPolicy = retryPolicy
    self.imageEncoding = imageEncoding
    self.pdfAttachments = pdfAttachments
  }

  /// Decodes Responses API options, sanitizing decoded timeout bounds.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      storagePolicy: try container.decode(ServerStoragePolicy.self, forKey: .storagePolicy),
      includesEncryptedReasoning: try container.decode(Bool.self, forKey: .includesEncryptedReasoning),
      replaysPriorTurnReasoning: try container.decode(Bool.self, forKey: .replaysPriorTurnReasoning),
      replaysItemIDs: try container.decode(Bool.self, forKey: .replaysItemIDs),
      schemaEncoding: try container.decode(OpenAISchemaEncoding.self, forKey: .schemaEncoding),
      usesStrictToolSchemas: try container.decode(Bool.self, forKey: .usesStrictToolSchemas),
      parallelToolCalls: try container.decodeIfPresent(Bool.self, forKey: .parallelToolCalls),
      extraHeaders: try container.decode([String: String].self, forKey: .extraHeaders),
      requestTimeout: try container.decode(Duration.self, forKey: .requestTimeout),
      sseIdleTimeout: try container.decodeIfPresent(Duration.self, forKey: .sseIdleTimeout),
      retryPolicy: try container.decode(RetryPolicy.self, forKey: .retryPolicy),
      imageEncoding: try container.decode(ImageEncoding.self, forKey: .imageEncoding),
      pdfAttachments: try container.decodeIfPresent(PDFAttachmentOptions.self, forKey: .pdfAttachments),
    )
  }
}
