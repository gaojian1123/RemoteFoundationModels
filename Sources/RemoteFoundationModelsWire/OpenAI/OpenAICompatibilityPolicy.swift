import Foundation

/// Controls whether OpenAI protocol adapters operate strictly per specification
/// or adaptively strip unsupported parameters and fall back on quirky gateways.
public enum CompatibilityPolicy: String, Sendable, Hashable, Codable {
    /// Strict specification compliance (package default).
    /// Performs Tier 1 -> Tier 2 `portableSchema` fallback on schema constraint rejections
    /// and pre-first-byte transient retries, without L1/L2 parameter stripping.
    case strict
    /// Adaptive gateway compatibility mode.
    /// Permits up to 8 pre-visible-output L1 parameter strips, L2 non-streaming tool fallback
    /// with buffered tool JSON validation, and L3 unsupported tool-calling latching.
    case adaptive

    public static let `default`: CompatibilityPolicy = .strict
}

/// Pure-value capability state for OpenAI-compatible endpoints.
/// Used both as initial known capabilities in `Executor.Configuration` and as
/// runtime latches under `CompatibilityPolicy.adaptive`.
public struct OpenAICompatibilityCapabilities: Sendable, Hashable, Codable {
    public enum ToolCallingSupport: String, Sendable, Hashable, Codable {
        case nativeStrict
        case nativeNonStrict
        case unsupported
    }

    public enum ToolStreamingSupport: String, Sendable, Hashable, Codable {
        case streaming
        case nonStreamingTools
    }

    public enum StreamUsageSupport: String, Sendable, Hashable, Codable {
        case includeUsage
        case omitStreamOptions
    }

    public var toolCalling: ToolCallingSupport
    public var toolStreaming: ToolStreamingSupport
    public var streamUsage: StreamUsageSupport
    public var omitsTemperature: Bool
    public var usesLegacyMaxTokens: Bool
    public var omitsEncryptedReasoningInclude: Bool
    public var omitsToolStreamParameter: Bool
    public var supportsParallelToolCalls: Bool
    public var avoidsNonAutoToolChoice: Bool
    public var stripsReplayItemIDs: Bool
    public var usesJSONObjectStructuredOutput: Bool

    public static let `default` = OpenAICompatibilityCapabilities()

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
        usesJSONObjectStructuredOutput: Bool = false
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
    case omittedTemperature(reason: String)
    case switchedToLegacyMaxTokens(reason: String)
    case omittedEncryptedReasoningInclude(reason: String)
    case omittedToolStreamParameter(reason: String)
    case omittedStreamOptions(reason: String)
    case downgradedToolSchemaToNonStrict(reason: String)
    case omittedParallelToolCalls(reason: String)
    case downgradedToolChoiceToAuto(reason: String)
    case strippedReplayItemIDs(reason: String)
    case switchedToNonStreamingTools(reason: String)
    case downgradedStructuredOutputToPortableSchema(reason: String)
    case downgradedStructuredOutputToJSONObject(reason: String)
    case latchedToolCallingUnsupported(reason: String)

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

    public static let `default`: OpenAIChatReasoningDialect = .auto
}

/// Pure-value options for `OpenAIChatCompletionsModel`.
public struct OpenAIChatCompletionsOptions: Sendable, Hashable, Codable {
    public var reasoningDialect: OpenAIChatReasoningDialect
    /// Splits leading `<think>...</think>` / `<thinking>...</thinking>` blocks into reasoning
    /// ONLY when structured reasoning fields (`reasoning_content`, `reasoning`, `reasoning_details`) are absent.
    public var extractsTaggedReasoning: Bool
    /// When `false` (default), prunes reasoning entries preceding the last user prompt while
    /// always preserving current-turn reasoning during active tool loops.
    public var replaysPriorTurnReasoning: Bool
    /// Opt-in Tier 3 structured output fallback (`response_format: {"type": "json_object"}` with
    /// Markdown code fence stripping). Defaults to `false`.
    public var allowsJSONObjectFallback: Bool
    /// Opt-in `tool_stream: true` parameter for compatible gateways (strippable under `.adaptive`).
    public var sendsToolStreamParameter: Bool
    /// Opt-in Tier 2 portable-schema fallback on HTTP 400 schema rejection. Defaults to `true`.
    public var allowsPortableSchemaFallback: Bool
    /// Optional explicit `parallel_tool_calls` boolean (strippable under `.adaptive`).
    public var parallelToolCalls: Bool?
    public var extraHeaders: [String: String]
    public var requestTimeout: Duration
    public var sseIdleTimeout: Duration
    public var retryPolicy: RetryPolicy
    public var compatibilityPolicy: CompatibilityPolicy
    public var initialCapabilities: OpenAICompatibilityCapabilities
    public var imageEncoding: ImageEncoding

    public static let `default` = OpenAIChatCompletionsOptions()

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
        imageEncoding: ImageEncoding = .default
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
    }
}

/// Pure-value options for `OpenAIResponsesModel`.
public struct OpenAIResponsesOptions: Sendable, Hashable, Codable {
    /// Server-side storage policy. Defaults to `.notStored` (explicit `"store": false`).
    public var storagePolicy: ServerStoragePolicy
    /// When `storagePolicy == .notStored`, includes `"include": ["reasoning.encrypted_content"]`
    /// by default (strippable under `.adaptive`).
    public var includesEncryptedReasoning: Bool
    /// When `false` (default), prunes reasoning entries preceding the last user prompt while
    /// always preserving current-turn reasoning during active tool loops.
    public var replaysPriorTurnReasoning: Bool
    /// Opt-in Tier 3 structured output fallback (`text: {"format": {"type": "json_object"}}` with
    /// Markdown code fence stripping). Defaults to `false`.
    public var allowsJSONObjectFallback: Bool
    /// Opt-in Tier 2 portable-schema fallback on HTTP 400 schema rejection. Defaults to `true`.
    public var allowsPortableSchemaFallback: Bool
    /// Optional explicit `parallel_tool_calls` boolean (strippable under `.adaptive`).
    public var parallelToolCalls: Bool?
    public var extraHeaders: [String: String]
    public var requestTimeout: Duration
    public var sseIdleTimeout: Duration
    public var retryPolicy: RetryPolicy
    public var compatibilityPolicy: CompatibilityPolicy
    public var initialCapabilities: OpenAICompatibilityCapabilities
    public var imageEncoding: ImageEncoding

    public static let `default` = OpenAIResponsesOptions()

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
        imageEncoding: ImageEncoding = .default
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
    }
}
