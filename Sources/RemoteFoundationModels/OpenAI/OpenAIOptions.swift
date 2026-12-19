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
  /// Function strictness is controlled independently by ``OpenAIToolOptions/usesStrictToolSchemas``.
  case normalized
  /// Reduced schemas with hints about omitted constraints in `description`.
  ///
  /// Structured outputs still use `json_schema` with `strict: true`. Supported keywords vary by server.
  case reduced
  /// Prompt-guided `json_object` wire format with Markdown code fence stripping for structured
  /// outputs, and the reduced JSON Schema subset for tool parameters.
  case jsonObject

  /// Default schema encoding (`.normalized`).
  public static let `default`: OpenAISchemaEncoding = .normalized

  var preparedEncoding: PreparedGenerationSchema.Encoding {
    switch self {
    case .normalized:
      .strict
    case .reduced:
      .portable
    case .jsonObject:
      .jsonObject
    }
  }
}

/// Server-side function settings shared by Chat Completions and Responses.
public struct OpenAIToolOptions: Sendable, Hashable {
  /// Request strict function parameters.
  ///
  /// When disabled, Chat omits `strict` and Responses sends `false`.
  public var usesStrictToolSchemas: Bool
  /// Whether the model may request multiple tools at once, or `nil` to omit `parallel_tool_calls`.
  public var parallelToolCalls: Bool?

  /// Request strict tools and leave parallelism to the server.
  public static let `default` = OpenAIToolOptions()

  /// Configures tool generation, independently of the local validation of arguments.
  public init(usesStrictToolSchemas: Bool = true, parallelToolCalls: Bool? = nil) {
    self.usesStrictToolSchemas = usesStrictToolSchemas
    self.parallelToolCalls = parallelToolCalls
  }
}

extension OpenAIChatCompletionsModel {
  /// Controls how Chat Completions replays assistant reasoning across turns.
  public enum ReasoningDialect: String, Sendable, Hashable, Codable {
    /// Automatically replays using the same dialect captured from same-origin responses.
    case auto
    /// Replays DeepSeek-style `reasoning_content`.
    case reasoningContent
    /// Replays Groq/Ollama/vLLM `reasoning` and OpenRouter `reasoning_details`.
    case reasoning
    /// Replays Gemini OpenAI-compat `extra_content.google.thought_signature`
    /// (substituting `"skip_thought_signature_validator"` on foreign-origin tool calls).
    case googleThoughtSignature

    /// Default reasoning replay dialect (`.auto`).
    public static let `default`: ReasoningDialect = .auto
  }

  /// Selects both which reasoning to replay and how to express it.
  public enum ReasoningReplay: Sendable, Hashable {
    /// Never send reasoning fields or thought signatures with prior assistant messages.
    case disabled
    /// Replay same-origin reasoning in the selected scope and dialect.
    case replay(scope: ReasoningReplayScope = .currentTurn, dialect: ReasoningDialect = .auto)

    var scope: ReasoningReplayScope? {
      guard case .replay(let scope, _) = self else { return nil }
      return scope
    }

    var dialect: ReasoningDialect? {
      guard case .replay(_, let dialect) = self else { return nil }
      return dialect
    }
  }

  /// Explicit wire variations for Chat Completions servers.
  public struct Compatibility: Sendable, Hashable {
    /// Split leading `<think>` or `<thinking>` blocks only if structured reasoning is absent.
    public var extractsTaggedReasoning: Bool
    /// Send a token limit as `max_tokens` instead of `max_completion_tokens`.
    public var usesLegacyMaxTokens: Bool
    /// Request the final usage chunk without suppressing unsolicited usage when disabled.
    public var includesStreamUsage: Bool

    /// Configures independent request and response variations without runtime probing.
    public init(
      extractsTaggedReasoning: Bool = false,
      usesLegacyMaxTokens: Bool = false,
      includesStreamUsage: Bool = true,
    ) {
      self.extractsTaggedReasoning = extractsTaggedReasoning
      self.usesLegacyMaxTokens = usesLegacyMaxTokens
      self.includesStreamUsage = includesStreamUsage
    }
  }

  /// Pure-value options for `OpenAIChatCompletionsModel`.
  public struct Options: Sendable, Hashable {
    /// Inference timeouts and retries.
    public var execution: ExecutionPolicy
    /// Local image encoding and opt-in PDF input.
    public var attachments: AttachmentPolicy
    /// Wire encoding for structured output and tool parameters.
    public var schemaEncoding: OpenAISchemaEncoding
    /// Function strictness and parallelism.
    public var tools: OpenAIToolOptions
    /// Replay policy for outgoing assistant messages.
    public var reasoningReplay: ReasoningReplay
    /// Explicit Chat Completions wire variations.
    public var compatibility: Compatibility

    /// Default Chat Completions options.
    public static let `default` = Options()

    /// Creates options for Chat Completions.
    public init(
      execution: ExecutionPolicy = .default,
      attachments: AttachmentPolicy = .default,
      schemaEncoding: OpenAISchemaEncoding = .default,
      tools: OpenAIToolOptions = .default,
      reasoningReplay: ReasoningReplay = .replay(),
      compatibility: Compatibility = .init(),
    ) {
      self.execution = execution
      self.attachments = attachments
      self.schemaEncoding = schemaEncoding
      self.tools = tools
      self.reasoningReplay = reasoningReplay
      self.compatibility = compatibility
    }
  }
}

extension OpenAIResponsesModel {
  /// Pure-value options for `OpenAIResponsesModel`.
  public struct Options: Sendable, Hashable {
    /// Inference timeouts and retries.
    public var execution: ExecutionPolicy
    /// Local image encoding and opt-in PDF input.
    public var attachments: AttachmentPolicy
    /// Wire encoding for structured output and tool parameters.
    public var schemaEncoding: OpenAISchemaEncoding
    /// Function strictness and parallelism.
    public var tools: OpenAIToolOptions
    /// Which same-origin encrypted reasoning items to replay.
    public var reasoningScope: ReasoningReplayScope
    /// Explicitly request `reasoning.encrypted_content` in `include` on each Responses request.
    ///
    /// Defaults to `false` (omit `include`). Enable for servers that require the selector.
    /// This doesn't change which returned reasoning items are replayed; see ``reasoningScope``.
    public var requestsEncryptedReasoning: Bool

    /// Default Responses API options.
    public static let `default` = Options()

    /// Creates pure-value configuration options for `OpenAIResponsesModel`.
    public init(
      execution: ExecutionPolicy = .default,
      attachments: AttachmentPolicy = .default,
      schemaEncoding: OpenAISchemaEncoding = .default,
      tools: OpenAIToolOptions = .default,
      reasoningScope: ReasoningReplayScope = .currentTurn,
      requestsEncryptedReasoning: Bool = false,
    ) {
      self.execution = execution
      self.attachments = attachments
      self.schemaEncoding = schemaEncoding
      self.tools = tools
      self.reasoningScope = reasoningScope
      self.requestsEncryptedReasoning = requestsEncryptedReasoning
    }
  }
}
