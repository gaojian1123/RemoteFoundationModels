import Foundation

/// Controls whether OpenAI protocol adapters operate strictly per specification
/// or adaptively strip unsupported parameters and fall back on quirky gateways.
public enum CompatibilityPolicy: String, Sendable, Hashable, Codable {
  /// Strict specification compliance (package default).
  ///
  /// Performs Tier 1 -> Tier 2 `portableSchema` fallback on schema constraint rejections
  /// and pre-first-byte transient retries, without L1/L2 parameter stripping.
  case strict
  /// Adaptive gateway compatibility mode.
  ///
  /// Permits up to 8 pre-visible-output L1 parameter strips, L2 non-streaming tool fallback
  /// with buffered tool JSON validation, and L3 unsupported tool-calling latching.
  case adaptive

  /// Default policy (`.strict`).
  public static let `default`: CompatibilityPolicy = .strict
}

/// Pure-value capability state for OpenAI-compatible endpoints.
///
/// Used both as initial known capabilities in `Executor.Configuration` and as
/// runtime latches under `CompatibilityPolicy.adaptive`.
public struct OpenAICompatibilityCapabilities: Sendable, Hashable, Codable {
  /// Level of native tool-calling support exposed by an endpoint.
  public enum ToolCallingSupport: String, Sendable, Hashable, Codable {
    /// Supports native tool calling with `strict: true` JSON schemas.
    case nativeStrict
    /// Supports native tool calling without `strict: true` schema enforcement.
    case nativeNonStrict
    /// Endpoint does not support tool calling.
    case unsupported
  }

  /// Whether tool-calling turns can stream incrementally or require non-streaming buffering.
  public enum ToolStreamingSupport: String, Sendable, Hashable, Codable {
    /// Streams tool-calling turns via SSE.
    case streaming
    /// Buffers tool-calling turns with `stream: false`.
    case nonStreamingTools
  }

  /// Whether streaming requests may send `stream_options: {"include_usage": true}`.
  public enum StreamUsageSupport: String, Sendable, Hashable, Codable {
    /// Sends `stream_options.include_usage = true` on streaming requests.
    case includeUsage
    /// Omits `stream_options` from streaming requests.
    case omitStreamOptions
  }

  /// Current tool-calling capability level.
  public var toolCalling: ToolCallingSupport
  /// Current streaming behavior for tool-calling turns.
  public var toolStreaming: ToolStreamingSupport
  /// Current `stream_options` behavior on streaming requests.
  public var streamUsage: StreamUsageSupport
  /// Whether `temperature` is omitted from outbound requests.
  public var omitsTemperature: Bool
  /// Whether legacy `max_tokens` is sent instead of `max_completion_tokens`.
  public var usesLegacyMaxTokens: Bool
  /// Whether `include: ["reasoning.encrypted_content"]` is omitted on Responses requests.
  public var omitsEncryptedReasoningInclude: Bool
  /// Whether `tool_stream: true` is omitted on Chat Completions requests.
  public var omitsToolStreamParameter: Bool
  /// Whether `parallel_tool_calls` is accepted by the endpoint.
  public var supportsParallelToolCalls: Bool
  /// Whether non-`"auto"` `tool_choice` values are downgraded to `"auto"`.
  public var avoidsNonAutoToolChoice: Bool
  /// Whether server-assigned item IDs are stripped when replaying Responses input items.
  public var stripsReplayItemIDs: Bool
  /// Whether structured output uses Tier 3 `json_object` mode instead of JSON Schema mode.
  public var usesJSONObjectStructuredOutput: Bool

  /// Default capability state assuming full OpenAI specification support.
  public static let `default` = OpenAICompatibilityCapabilities()

  /// Creates an OpenAI endpoint capability state snapshot.
  public init(
    toolCalling: ToolCallingSupport = .nativeStrict,
    toolStreaming: ToolStreamingSupport = .streaming,
    streamUsage: StreamUsageSupport = .includeUsage,
    omitsTemperature: Bool = false,
    usesLegacyMaxTokens: Bool = false,
    omitsEncryptedReasoningInclude: Bool = false,
    omitsToolStreamParameter: Bool = false,
    supportsParallelToolCalls: Bool = true,
    avoidsNonAutoToolChoice: Bool = false,
    stripsReplayItemIDs: Bool = false,
    usesJSONObjectStructuredOutput: Bool = false,
  ) {
    self.toolCalling = toolCalling
    self.toolStreaming = toolStreaming
    self.streamUsage = streamUsage
    self.omitsTemperature = omitsTemperature
    self.usesLegacyMaxTokens = usesLegacyMaxTokens
    self.omitsEncryptedReasoningInclude = omitsEncryptedReasoningInclude
    self.omitsToolStreamParameter = omitsToolStreamParameter
    self.supportsParallelToolCalls = supportsParallelToolCalls
    self.avoidsNonAutoToolChoice = avoidsNonAutoToolChoice
    self.stripsReplayItemIDs = stripsReplayItemIDs
    self.usesJSONObjectStructuredOutput = usesJSONObjectStructuredOutput
  }
}

/// Read-only notification emitted when an OpenAI model adapter downgrades a parameter
/// or latches an endpoint compatibility constraint.
public enum CompatibilityEvent: Sendable, Equatable, Hashable {
  /// Omitted `temperature` after the endpoint rejected it.
  case omittedTemperature(reason: String)
  /// Switched from `max_completion_tokens` to legacy `max_tokens`.
  case switchedToLegacyMaxTokens(reason: String)
  /// Omitted `include: ["reasoning.encrypted_content"]` on a Responses request.
  case omittedEncryptedReasoningInclude(reason: String)
  /// Omitted `tool_stream: true` on a Chat Completions request.
  case omittedToolStreamParameter(reason: String)
  /// Omitted `stream_options` from streaming requests.
  case omittedStreamOptions(reason: String)
  /// Downgraded tool parameter schemas from `strict: true` to non-strict mode.
  case downgradedToolSchemaToNonStrict(reason: String)
  /// Omitted `parallel_tool_calls` after the endpoint rejected it.
  case omittedParallelToolCalls(reason: String)
  /// Downgraded `tool_choice` to `"auto"`.
  case downgradedToolChoiceToAuto(reason: String)
  /// Stripped replayed item IDs on Responses API requests.
  case strippedReplayItemIDs(reason: String)
  /// Switched tool-calling turns to non-streaming buffered requests.
  case switchedToNonStreamingTools(reason: String)
  /// Downgraded structured output from Tier 1 strict schema to Tier 2 portable schema.
  case downgradedStructuredOutputToPortableSchema(reason: String)
  /// Downgraded structured output to Tier 3 `json_object` mode.
  case downgradedStructuredOutputToJSONObject(reason: String)
  /// Latched that the endpoint does not support tool calling.
  case latchedToolCallingUnsupported(reason: String)

  /// Diagnostic explanation describing why the compatibility downgrade occurred.
  public var reason: String {
    switch self {
    case .omittedTemperature(let reason),
      .switchedToLegacyMaxTokens(let reason),
      .omittedEncryptedReasoningInclude(let reason),
      .omittedToolStreamParameter(let reason),
      .omittedStreamOptions(let reason),
      .downgradedToolSchemaToNonStrict(let reason),
      .omittedParallelToolCalls(let reason),
      .downgradedToolChoiceToAuto(let reason),
      .strippedReplayItemIDs(let reason),
      .switchedToNonStreamingTools(let reason),
      .downgradedStructuredOutputToPortableSchema(let reason),
      .downgradedStructuredOutputToJSONObject(let reason),
      .latchedToolCallingUnsupported(let reason):
      return reason
    }
  }
}

/// Read-only callback observing compatibility downgrades during OpenAI execution.
public typealias CompatibilityEventObserver = @Sendable (CompatibilityEvent) -> Void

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
  /// Opt-in Tier 3 structured output fallback (`response_format: {"type": "json_object"}` with
  /// Markdown code fence stripping).
  ///
  /// Defaults to `false`.
  public var allowsJSONObjectFallback: Bool
  /// Opt-in `tool_stream: true` parameter for compatible gateways (strippable under `.adaptive`).
  public var sendsToolStreamParameter: Bool
  /// Opt-in Tier 2 portable-schema fallback on HTTP 400 schema rejection.
  ///
  /// Defaults to `true`.
  public var allowsPortableSchemaFallback: Bool
  /// Optional explicit `parallel_tool_calls` boolean (strippable under `.adaptive`).
  public var parallelToolCalls: Bool?
  /// Additional HTTP headers merged into outbound requests.
  public var extraHeaders: [String: String]
  /// Per-request HTTP timeout duration.
  public var requestTimeout: Duration
  /// Maximum idle duration between SSE events before aborting the stream.
  public var sseIdleTimeout: Duration
  /// Pre-first-byte retry policy for transient failures.
  public var retryPolicy: RetryPolicy
  /// Specification compliance versus adaptive gateway compatibility mode.
  public var compatibilityPolicy: CompatibilityPolicy
  /// Initial known endpoint capability flags.
  public var initialCapabilities: OpenAICompatibilityCapabilities
  /// Image normalization and encoding policy for vision attachments.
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
    allowsJSONObjectFallback: Bool = false,
    allowsPortableSchemaFallback: Bool = true,
    sendsToolStreamParameter: Bool = false,
    parallelToolCalls: Bool? = nil,
    extraHeaders: [String: String] = [:],
    requestTimeout: Duration = .seconds(120),
    sseIdleTimeout: Duration = .seconds(60),
    retryPolicy: RetryPolicy = .default,
    compatibilityPolicy: CompatibilityPolicy = .strict,
    initialCapabilities: OpenAICompatibilityCapabilities = .default,
    imageEncoding: ImageEncoding = .default,
    pdfAttachments: PDFAttachmentOptions? = nil,
  ) {
    self.reasoningDialect = reasoningDialect
    self.extractsTaggedReasoning = extractsTaggedReasoning
    self.replaysPriorTurnReasoning = replaysPriorTurnReasoning
    self.allowsJSONObjectFallback = allowsJSONObjectFallback
    self.allowsPortableSchemaFallback = allowsPortableSchemaFallback
    self.sendsToolStreamParameter = sendsToolStreamParameter
    self.parallelToolCalls = parallelToolCalls
    self.extraHeaders = extraHeaders
    self.requestTimeout = requestTimeout
    self.sseIdleTimeout = sseIdleTimeout
    self.retryPolicy = retryPolicy
    self.compatibilityPolicy = compatibilityPolicy
    self.initialCapabilities = initialCapabilities
    self.imageEncoding = imageEncoding
    self.pdfAttachments = pdfAttachments
  }
}

/// Pure-value options for `OpenAIResponsesModel`.
public struct OpenAIResponsesOptions: Sendable, Hashable, Codable {
  /// Server-side storage policy.
  ///
  /// Defaults to `.notStored` (explicit `"store": false`).
  public var storagePolicy: ServerStoragePolicy
  /// When `storagePolicy == .notStored`, includes `"include": ["reasoning.encrypted_content"]`
  /// by default (strippable under `.adaptive`).
  public var includesEncryptedReasoning: Bool
  /// When `false` (default), prunes reasoning entries preceding the last user prompt while
  /// always preserving current-turn reasoning during active tool loops.
  public var replaysPriorTurnReasoning: Bool
  /// Opt-in Tier 3 structured output fallback (`text: {"format": {"type": "json_object"}}` with
  /// Markdown code fence stripping).
  ///
  /// Defaults to `false`.
  public var allowsJSONObjectFallback: Bool
  /// Opt-in Tier 2 portable-schema fallback on HTTP 400 schema rejection.
  ///
  /// Defaults to `true`.
  public var allowsPortableSchemaFallback: Bool
  /// Optional explicit `parallel_tool_calls` boolean (strippable under `.adaptive`).
  public var parallelToolCalls: Bool?
  /// Additional HTTP headers merged into outbound requests.
  public var extraHeaders: [String: String]
  /// Per-request HTTP timeout duration.
  public var requestTimeout: Duration
  /// Maximum idle duration between SSE events before aborting the stream.
  public var sseIdleTimeout: Duration
  /// Pre-first-byte retry policy for transient failures.
  public var retryPolicy: RetryPolicy
  /// Specification compliance versus adaptive gateway compatibility mode.
  public var compatibilityPolicy: CompatibilityPolicy
  /// Initial known endpoint capability flags.
  public var initialCapabilities: OpenAICompatibilityCapabilities
  /// Image normalization and encoding policy for vision attachments.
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
    allowsJSONObjectFallback: Bool = false,
    allowsPortableSchemaFallback: Bool = true,
    parallelToolCalls: Bool? = nil,
    extraHeaders: [String: String] = [:],
    requestTimeout: Duration = .seconds(120),
    sseIdleTimeout: Duration = .seconds(60),
    retryPolicy: RetryPolicy = .default,
    compatibilityPolicy: CompatibilityPolicy = .strict,
    initialCapabilities: OpenAICompatibilityCapabilities = .default,
    imageEncoding: ImageEncoding = .default,
    pdfAttachments: PDFAttachmentOptions? = nil,
  ) {
    self.storagePolicy = storagePolicy
    self.includesEncryptedReasoning = includesEncryptedReasoning
    self.replaysPriorTurnReasoning = replaysPriorTurnReasoning
    self.allowsJSONObjectFallback = allowsJSONObjectFallback
    self.allowsPortableSchemaFallback = allowsPortableSchemaFallback
    self.parallelToolCalls = parallelToolCalls
    self.extraHeaders = extraHeaders
    self.requestTimeout = requestTimeout
    self.sseIdleTimeout = sseIdleTimeout
    self.retryPolicy = retryPolicy
    self.compatibilityPolicy = compatibilityPolicy
    self.initialCapabilities = initialCapabilities
    self.imageEncoding = imageEncoding
    self.pdfAttachments = pdfAttachments
  }
}
