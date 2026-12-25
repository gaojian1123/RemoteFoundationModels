public import RemoteFoundationModelsCore

extension ModelSupport {
  /// Default support for ``OpenAIChatCompletionsModel``, including UTF-8 text, PDF, WAV/MP3 audio
  /// inputs, and Chat Completions audio and citation data outputs.
  public static let openAIChatCompletions = ModelSupport(
    fileInputs: [.utf8Text, .document(.pdf), .audio(.wav), .audio(.mp3)],
    dataOutputs: [
      .audio(.wav), .audio(.mp3), .audio(.flac), .audio(.opus), .audio(.aac), .audio(.linearPCM),
      .citations,
    ],
  )

  /// Default support for ``OpenAIResponsesModel``, including text, PDFs, Office/ODT documents,
  /// Responses audio inputs, and image, citation, and hosted-tool data outputs.
  public static let openAIResponses = ModelSupport(
    fileInputs: [
      .utf8Text, .document(.pdf), .document(.doc), .document(.docx), .document(.xls),
      .document(.xlsx), .document(.ppt), .document(.pptx), .document(.odt),
      .audio(.wav), .audio(.mp3), .audio(.m4a), .audio(.ogg), .audio(.webm), .audio(.linearPCM),
    ],
    dataOutputs: DataOutput.allImages.union([.citations, .hostedToolOutputs]),
  )
}

/// How to express value constraints in an OpenAI-compatible schema.
///
/// Select this independently for structured output and function parameters. Both are always
/// validated locally against the original `GenerationSchema`.
public enum OpenAIConstraintEncoding: String, Sendable, Hashable, Codable {
  /// Keep value constraints such as `minimum`, `maxItems`, and `pattern` as schema keywords.
  case keywords
  /// Move bounds, counts, lengths, patterns, and formats into `description` for limited endpoints.
  case descriptionHints

  var coreEncoding: PreparedGenerationSchema.ConstraintEncoding {
    switch self {
    case .keywords: .keywords
    case .descriptionHints: .descriptionHints
    }
  }
}

/// JSON Schema settings for an OpenAI structured answer or a function's parameters.
public struct OpenAIJSONSchemaOptions: Sendable, Hashable {
  /// Request strict adherence to the schema.
  ///
  /// Strict schemas close every object and require optional properties to appear, allowing `null`
  /// for absent values. With `false`, optional properties may be omitted.
  public var strict: Bool
  /// How to express value constraints in this schema.
  public var constraintEncoding: OpenAIConstraintEncoding

  /// Strict adherence with value constraints expressed as keywords.
  public static let `default` = Self()

  /// Configures the schema sent to the server without changing local validation.
  public init(strict: Bool = true, constraintEncoding: OpenAIConstraintEncoding = .keywords) {
    self.strict = strict
    self.constraintEncoding = constraintEncoding
  }

  var coreEncoding: PreparedGenerationSchema.Encoding {
    .jsonSchema(strict: strict, constraintEncoding: constraintEncoding.coreEncoding)
  }
}

/// How Chat Completions and Responses request a structured answer, independent of function tools.
public enum OpenAIStructuredOutput: Sendable, Hashable {
  /// Send a `json_schema` response format with the specified schema settings.
  ///
  /// Strict scalar and array answers use a single required `value` property on the wire.
  /// Set `wrapsNonObjectRoots` to `false` for gateways that accept bare roots. This option
  /// has no effect on non-strict output, object roots, or function parameters.
  case jsonSchema(OpenAIJSONSchemaOptions = .default, wrapsNonObjectRoots: Bool = true)

  /// Request `json_object` with a keyword-based schema in the prompt, not in the format field.
  ///
  /// Hold the answer until validation and strip one outer Markdown code fence if present.
  case jsonObject

  /// Strict JSON Schema with value constraints expressed as keywords.
  public static let `default`: Self = .jsonSchema()

  var coreEncoding: PreparedGenerationSchema.Encoding {
    switch self {
    case .jsonSchema(let options, _):
      options.coreEncoding
    case .jsonObject:
      .jsonObject
    }
  }

  var wrapsNonObjectRoots: Bool {
    switch self {
    case .jsonSchema(_, let wraps):
      wraps
    case .jsonObject:
      false
    }
  }
}

/// Server-side function settings shared by Chat Completions and Responses.
public struct OpenAIToolOptions: Sendable, Hashable {
  /// Settings for function parameters, independent of the structured answer.
  ///
  /// When `schema.strict` is `false`, Chat omits `strict` and Responses sends `false`.
  public var schema: OpenAIJSONSchemaOptions
  /// Whether the model may request multiple tools at once, or `nil` to omit `parallel_tool_calls`.
  public var parallelToolCalls: Bool?

  /// Request strict tools and leave parallelism to the server.
  public static let `default` = OpenAIToolOptions()

  /// Configures tool generation, independently of the local validation of arguments.
  public init(schema: OpenAIJSONSchemaOptions = .default, parallelToolCalls: Bool? = nil) {
    self.schema = schema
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
    /// Local encoding for images when the model supports vision.
    public var imageEncoding: ImageEncoding
    /// Format and schema constraints for structured answers.
    public var structuredOutput: OpenAIStructuredOutput
    /// Function parameters, strictness, and parallelism.
    public var tools: OpenAIToolOptions
    /// Replay policy for outgoing assistant messages.
    public var reasoningReplay: ReasoningReplay
    /// Explicit Chat Completions wire variations.
    public var compatibility: Compatibility
    /// Native audio output configuration (`modalities: ["text", "audio"]` + `audio`), or `nil` for text only.
    public var audio: AudioOutput?
    /// Replay policy for historical assistant audio entries (default `.transcriptOnly`).
    public var audioReplay: AudioReplay
    /// Chat Completions `web_search_options` for search-capable models, or `nil` to omit.
    public var webSearch: WebSearchOptions?

    /// Default Chat Completions options.
    public static let `default` = Options()

    /// Creates options for Chat Completions.
    public init(
      execution: ExecutionPolicy = .default,
      imageEncoding: ImageEncoding = .default,
      structuredOutput: OpenAIStructuredOutput = .default,
      tools: OpenAIToolOptions = .default,
      reasoningReplay: ReasoningReplay = .replay(),
      compatibility: Compatibility = .init(),
      audio: AudioOutput? = nil,
      audioReplay: AudioReplay = .default,
      webSearch: WebSearchOptions? = nil,
    ) {
      self.execution = execution
      self.imageEncoding = imageEncoding
      self.structuredOutput = structuredOutput
      self.tools = tools
      self.reasoningReplay = reasoningReplay
      self.compatibility = compatibility
      self.audio = audio
      self.audioReplay = audioReplay
      self.webSearch = webSearch
    }
  }
}

extension OpenAIResponsesModel {
  /// Pure-value options for `OpenAIResponsesModel`.
  public struct Options: Sendable, Hashable {
    /// Inference timeouts and retries.
    public var execution: ExecutionPolicy
    /// Local encoding for images when the model supports vision.
    public var imageEncoding: ImageEncoding
    /// Format and schema constraints for structured answers.
    public var structuredOutput: OpenAIStructuredOutput
    /// Function parameters, strictness, and parallelism.
    public var tools: OpenAIToolOptions
    /// Which same-origin encrypted reasoning items to replay.
    public var reasoningScope: ReasoningReplayScope
    /// Explicitly request `reasoning.encrypted_content` in `include` on each Responses request.
    ///
    /// Defaults to `false` (omit `include`). Enable for servers that require the selector.
    /// This doesn't change which returned reasoning items are replayed; see ``reasoningScope``.
    public var requestsEncryptedReasoning: Bool
    /// Maximum total built-in tool calls processed in a single response (`max_tool_calls`), if specified.
    ///
    /// Must be at least `1` when set. Applies across all built-in tools rather than per tool.
    public var maxToolCalls: Int?

    /// Default Responses API options.
    public static let `default` = Options()

    /// Creates pure-value configuration options for `OpenAIResponsesModel`.
    public init(
      execution: ExecutionPolicy = .default,
      imageEncoding: ImageEncoding = .default,
      structuredOutput: OpenAIStructuredOutput = .default,
      tools: OpenAIToolOptions = .default,
      reasoningScope: ReasoningReplayScope = .currentTurn,
      requestsEncryptedReasoning: Bool = false,
      maxToolCalls: Int? = nil,
    ) {
      self.execution = execution
      self.imageEncoding = imageEncoding
      self.structuredOutput = structuredOutput
      self.tools = tools
      self.reasoningScope = reasoningScope
      self.requestsEncryptedReasoning = requestsEncryptedReasoning
      self.maxToolCalls = maxToolCalls
    }
  }
}
