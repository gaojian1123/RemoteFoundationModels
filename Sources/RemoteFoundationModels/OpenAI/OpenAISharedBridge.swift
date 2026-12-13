import Foundation
import FoundationModels
import Synchronization

/// Per-model Mutex box holding learned adaptive capabilities so concurrent tests and sessions
/// remain completely isolated while multi-round tool loops share latches cleanly.
final class OpenAIAdaptiveStateBox: Sendable {
  private let mutex: Mutex<OpenAICompatibilityCapabilities>

  init(initial: OpenAICompatibilityCapabilities) {
    self.mutex = Mutex(initial)
  }

  func snapshot() -> OpenAICompatibilityCapabilities {
    mutex.withLock { $0 }
  }

  @discardableResult
  func update(
    _ mutation: (inout OpenAICompatibilityCapabilities) -> Bool
  ) -> Bool {
    mutex.withLock { state in
      mutation(&state)
    }
  }
}

/// Parses OpenAI Chat Completions and Responses usage objects into `RemoteTokenUsage`.
enum OpenAITokenUsageParser {
  static func parse(from usage: JSONObject) -> RemoteTokenUsage {
    let inputTokens = max(0, usage["input_tokens"]?.intValue ?? usage["prompt_tokens"]?.intValue ?? 0)
    var outputTokens = max(0, usage["output_tokens"]?.intValue ?? usage["completion_tokens"]?.intValue ?? 0)
    let totalTokens = max(0, usage["total_tokens"]?.intValue ?? 0)

    let inputDetails =
      usage["input_tokens_details"]?.objectValue
      ?? usage["prompt_tokens_details"]?.objectValue
    let outputDetails =
      usage["output_tokens_details"]?.objectValue
      ?? usage["completion_tokens_details"]?.objectValue

    let cachedTokens = max(
      0,
      inputDetails?["cached_tokens"]?.intValue
        ?? usage["prompt_cache_hit_tokens"]?.intValue
        ?? 0,
    )
    var reasoningTokens = max(0, outputDetails?["reasoning_tokens"]?.intValue ?? 0)

    // Unlisted reasoning token accounting (e.g. Gemini OpenAI-compat where
    // total_tokens > prompt_tokens + completion_tokens and reasoning_tokens is omitted).
    if reasoningTokens == 0, totalTokens > inputTokens + outputTokens {
      let unlisted = totalTokens - inputTokens - outputTokens
      reasoningTokens = unlisted
      outputTokens += unlisted
    }

    return RemoteTokenUsage(
      inputTokens: inputTokens,
      outputTokens: outputTokens,
      cachedInputTokens: cachedTokens,
      reasoningTokens: reasoningTokens,
    )
  }
}

/// Metadata keys persisted inside `Transcript.Entry` metadata for same-origin lossless replay.
enum OpenAIReplayMetadata {
  static let origin = "rfm.origin"
  static let wireKind = "rfm.wire_kind"
  static let reasoningDialect = "rfm.reasoning_dialect"
  static let reasoningContent = "rfm.reasoning_content"
  static let reasoningText = "rfm.reasoning_text"
  static let reasoningDetailsJSON = "rfm.reasoning_details_json"
  static let taggedReasoningVerbatim = "rfm.tagged_reasoning_verbatim"
  static let googleThoughtSignature = "rfm.google_thought_signature"
  static let rawArguments = "rfm.raw_arguments"
  static let itemJSON = "rfm.item_json"
  static let encryptedContent = "rfm.encrypted_content"
  static let phase = "rfm.phase"
  static let outputOrder = "rfm.output_order"
  static let heldCommentaryJSON = "rfm.held_commentary_json"

  static func string(for key: String, in metadata: [String: GeneratedContent]) -> String? {
    guard let value = metadata[key],
      let decoded = try? value.value(String.self),
      !decoded.isEmpty
    else {
      return nil
    }
    return decoded
  }

  static func int(for key: String, in metadata: [String: GeneratedContent]) -> Int? {
    guard let value = metadata[key] else { return nil }
    if let decoded = try? value.value(Int.self) {
      return decoded
    }
    if let str = try? value.value(String.self), let parsed = Int(str) {
      return parsed
    }
    return nil
  }

  /// Strict origin match: metadata with an absent or mismatched `rfm.origin` is NEVER replayed.
  static func matchesOrigin(
    _ metadata: [String: GeneratedContent],
    expectedOrigin: String,
  ) -> Bool {
    guard let recorded = string(for: origin, in: metadata) else {
      return false
    }
    return recorded == expectedOrigin
  }
}

/// Tracks which features were active on an outbound OpenAI request so adaptive L1/L2/L3
/// degradation rules only strip parameters that were actually sent.
struct OpenAISentRequestFeatures: Sendable {
  var isChatCompletions: Bool
  var streaming: Bool
  var tools: Bool
  var strictTools: Bool
  var parallelToolCalls: Bool
  var nonAutoToolChoice: Bool
  var streamOptions: Bool
  var includeEncryptedReasoning: Bool
  var toolStream: Bool
  var temperature: Bool
  var maxCompletionTokens: Bool
  var replayItemIDs: Bool
  var structuredTier: PreparedGenerationSchema.Tier?
  var allowsPortableSchemaFallback: Bool
  var allowsJSONObjectFallback: Bool
}

/// Shared adaptive L1 / L2 / L3 + Tier 1/2/3 downgrade classifier for both OpenAI protocols.
enum OpenAICompatibilityClassifier {
  enum Action: Sendable {
    case retryWithPortableSchema(reason: String)
    /// Retries with updated shared capabilities; `CompatibilityEvent` is `nil` when a concurrent
    /// session already flipped the latch while this attempt was in flight.
    case retryWithAdaptiveMutation(CompatibilityEvent?)
    case latchToolCallingUnsupported(reason: String, shouldNotify: Bool)
    case none
  }

  static func evaluateHTTPFailure(
    statusCode: Int,
    providerCode: String?,
    message: String,
    sent: OpenAISentRequestFeatures,
    policy: CompatibilityPolicy,
    stateBox: OpenAIAdaptiveStateBox,
  ) -> Action {
    let detail = message.lowercased()

    // Structured output Tier 1 -> Tier 2 -> Tier 3 classification via `PreparedGenerationSchema`.
    if let tier = sent.structuredTier {
      let rejection = PreparedGenerationSchema.classifyRejection(
        statusCode: statusCode,
        message: message,
        providerCode: providerCode,
      )
      switch (tier, rejection) {
      case (.strict, .constraintUnsupported):
        if sent.allowsPortableSchemaFallback {
          return .retryWithPortableSchema(reason: message)
        }
        let shouldYieldToL16 =
          policy == .adaptive && sent.strictTools && !mentionsStructuredFormatContext(detail: detail)
        if !shouldYieldToL16, sent.allowsJSONObjectFallback {
          let changed = latchJSONObjectStructuredOutput(stateBox: stateBox)
          return .retryWithAdaptiveMutation(changed ? .downgradedStructuredOutputToJSONObject(reason: message) : nil)
        }

      case (.strict, .wholeFormatUnsupported), (.portable, .wholeFormatUnsupported):
        if sent.allowsJSONObjectFallback {
          let changed = latchJSONObjectStructuredOutput(stateBox: stateBox)
          return .retryWithAdaptiveMutation(changed ? .downgradedStructuredOutputToJSONObject(reason: message) : nil)
        }

      case (.portable, .constraintUnsupported):
        // L1.6 conflict guard: when `tools[].strict` was sent and the error mentions no structured
        // format context, yield to L1.6 instead of prematurely entering Tier 3 `json_object`.
        let shouldYieldToL16 =
          policy == .adaptive && sent.strictTools && !mentionsStructuredFormatContext(detail: detail)
        if !shouldYieldToL16, sent.allowsJSONObjectFallback {
          let changed = latchJSONObjectStructuredOutput(stateBox: stateBox)
          return .retryWithAdaptiveMutation(changed ? .downgradedStructuredOutputToJSONObject(reason: message) : nil)
        }

      case (.jsonObject, _), (_, .unrelated):
        break
      }
    }

    guard policy == .adaptive else {
      return .none
    }

    // L1.9: Stateless Responses replay item ID 404 / 400 (check before other rules).
    if sent.replayItemIDs,
      (statusCode == 404 || statusCode == 400),
      ((detail.contains("item") && detail.contains("not found"))
        || detail.contains("fc_")
        || detail.contains("rs_"))
    {
      let changed = stateBox.update { caps in
        guard !caps.stripsReplayItemIDs else { return false }
        caps.stripsReplayItemIDs = true
        return true
      }
      return .retryWithAdaptiveMutation(changed ? .strippedReplayItemIDs(reason: message) : nil)
    }

    guard statusCode == 400 || statusCode == 422 else {
      return .none
    }

    // L1.1: Unsupported temperature
    if sent.temperature, isUnsupportedTemperature(detail: detail) {
      let changed = stateBox.update { caps in
        guard !caps.omitsTemperature else { return false }
        caps.omitsTemperature = true
        return true
      }
      return .retryWithAdaptiveMutation(changed ? .omittedTemperature(reason: message) : nil)
    }

    // L1.2: max_completion_tokens -> max_tokens on Chat Completions
    if sent.isChatCompletions,
      sent.maxCompletionTokens,
      detail.contains("max_completion_tokens")
    {
      let changed = stateBox.update { caps in
        guard !caps.usesLegacyMaxTokens else { return false }
        caps.usesLegacyMaxTokens = true
        return true
      }
      return .retryWithAdaptiveMutation(changed ? .switchedToLegacyMaxTokens(reason: message) : nil)
    }

    // L1.3: include: ["reasoning.encrypted_content"] rejected on Responses
    if sent.includeEncryptedReasoning,
      (detail.contains("encrypted_content") || detail.contains("include"))
    {
      let changed = stateBox.update { caps in
        guard !caps.omitsEncryptedReasoningInclude else { return false }
        caps.omitsEncryptedReasoningInclude = true
        return true
      }
      return .retryWithAdaptiveMutation(changed ? .omittedEncryptedReasoningInclude(reason: message) : nil)
    }

    // L1.4: tool_stream rejected
    if sent.toolStream, detail.contains("tool_stream") {
      let changed = stateBox.update { caps in
        guard !caps.omitsToolStreamParameter else { return false }
        caps.omitsToolStreamParameter = true
        return true
      }
      return .retryWithAdaptiveMutation(changed ? .omittedToolStreamParameter(reason: message) : nil)
    }

    // L1.5: stream_options / include_usage rejected
    if sent.streamOptions,
      (detail.contains("stream_options") || detail.contains("include_usage"))
    {
      let changed = stateBox.update { caps in
        guard caps.streamUsage != .omitStreamOptions else { return false }
        caps.streamUsage = .omitStreamOptions
        return true
      }
      return .retryWithAdaptiveMutation(changed ? .omittedStreamOptions(reason: message) : nil)
    }

    // L1.6: tools[].strict rejected
    if sent.strictTools,
      !detail.contains("response_format"),
      !detail.contains("text.format"),
      (detail.contains("strict")
        || detail.contains("additionalproperties")
        || (detail.contains("schema") && sent.structuredTier == nil))
    {
      let changed = stateBox.update { caps in
        guard caps.toolCalling == .nativeStrict else { return false }
        caps.toolCalling = .nativeNonStrict
        return true
      }
      return .retryWithAdaptiveMutation(changed ? .downgradedToolSchemaToNonStrict(reason: message) : nil)
    }

    // L1.7: parallel_tool_calls rejected
    if sent.parallelToolCalls, detail.contains("parallel_tool_calls") {
      let changed = stateBox.update { caps in
        guard caps.supportsParallelToolCalls else { return false }
        caps.supportsParallelToolCalls = false
        return true
      }
      return .retryWithAdaptiveMutation(changed ? .omittedParallelToolCalls(reason: message) : nil)
    }

    // L1.8: non-auto tool_choice rejected
    if sent.nonAutoToolChoice,
      (detail.contains("tool_choice")
        || (detail.contains("required")
          && (detail.contains("tool") || detail.contains("unsupported") || detail.contains("not support"))))
    {
      let changed = stateBox.update { caps in
        guard !caps.avoidsNonAutoToolChoice else { return false }
        caps.avoidsNonAutoToolChoice = true
        return true
      }
      return .retryWithAdaptiveMutation(changed ? .downgradedToolChoiceToAuto(reason: message) : nil)
    }

    // L2: streaming + tools rejected
    if sent.streaming, sent.tools, isStreamingWithToolsUnsupported(detail: detail) {
      let changed = stateBox.update { caps in
        guard caps.toolStreaming != .nonStreamingTools else { return false }
        caps.toolStreaming = .nonStreamingTools
        return true
      }
      return .retryWithAdaptiveMutation(changed ? .switchedToNonStreamingTools(reason: message) : nil)
    }

    // L3: native tool calling unsupported
    if sent.tools, isNativeToolCallingUnsupported(detail: detail) {
      let changed = stateBox.update { caps in
        guard caps.toolCalling != .unsupported else { return false }
        caps.toolCalling = .unsupported
        return true
      }
      return .latchToolCallingUnsupported(reason: message, shouldNotify: changed)
    }

    return .none
  }

  private static func latchJSONObjectStructuredOutput(stateBox: OpenAIAdaptiveStateBox) -> Bool {
    stateBox.update { caps in
      guard !caps.usesJSONObjectStructuredOutput else { return false }
      caps.usesJSONObjectStructuredOutput = true
      return true
    }
  }

  private static func mentionsStructuredFormatContext(detail: String) -> Bool {
    detail.contains("response_format")
      || detail.contains("text.format")
      || detail.contains("json_schema")
      || detail.contains("structured output")
  }

  private static func isUnsupportedTemperature(detail: String) -> Bool {
    guard detail.contains("temperature") else { return false }
    let indicators = [
      "unsupported", "not support", "cannot be", "only the default",
      "does not support", "not allowed", "invalid parameter", "must be 1",
    ]
    return indicators.contains(where: { detail.contains($0) })
  }

  private static func isStreamingWithToolsUnsupported(detail: String) -> Bool {
    guard detail.contains("stream") else { return false }
    let indicators = [
      "tool", "function", "not support", "unsupported",
      "cannot be used with", "incompatible",
    ]
    return indicators.contains(where: { detail.contains($0) })
  }

  private static func isNativeToolCallingUnsupported(detail: String) -> Bool {
    guard detail.contains("tool") || detail.contains("function") else { return false }
    let indicators = [
      "not support", "unsupported", "does not support", "doesn't support",
      "not enabled", "not available", "unknown parameter", "unrecognized",
      "extra_forbidden", "not allowed", "not implemented",
    ]
    return indicators.contains(where: { detail.contains($0) })
  }
}
