import Foundation
import FoundationModels
import Synchronization

/// Thread-safe one-way flag tracking whether any visible channel output has been committed.
final class OpenAICommittedOutputFlag: Sendable {
  private let mutex = Mutex<Bool>(false)

  init() {}

  var isCommitted: Bool {
    mutex.withLock { $0 }
  }

  func markCommitted() {
    mutex.withLock { $0 = true }
  }
}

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

/// Shared transcript helpers for OpenAI Chat Completions and Responses bridges.
enum OpenAITranscriptHelpers {
  static func lastPromptIndex(in transcript: Transcript) -> Int? {
    var lastIdx: Int?
    for (idx, entry) in transcript.enumerated() {
      if case .prompt = entry {
        lastIdx = idx
      }
    }
    return lastIdx
  }

  static func shouldIncludeReasoning(
    at index: Int,
    lastPromptIndex: Int?,
    replaysPriorTurnReasoning: Bool,
  ) -> Bool {
    if replaysPriorTurnReasoning {
      return true
    }
    guard let lastPromptIndex else {
      return true
    }
    return index > lastPromptIndex
  }

  static func plainText(from segments: [Transcript.Segment]) -> String {
    var parts: [String] = []
    for segment in segments {
      switch segment {
      case .text(let textSeg):
        if !textSeg.content.isEmpty {
          parts.append(textSeg.content)
        }
      case .structure(let structuredSeg):
        let json = structuredSeg.content.jsonString
        if !json.isEmpty {
          parts.append(json)
        }
      case .attachment:
        break
      @unknown default:
        break
      }
    }
    return parts.joined(separator: "\n")
  }

  static func isDataEntry(_ entry: Transcript.Entry) -> Bool {
    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        if case .data = entry {
          return true
        }
      }
    #endif
    return false
  }
}

/// Outcome returned from a single HTTP attempt inside `RetryExecutor` so only genuine
/// pre-first-byte retryable errors throw `WireRetryableError` into `RetryExecutor`.
enum OpenAIAttemptOutcome: Sendable {
  case completed
  case httpFailure(OpenAIWireHTTPFailure)
  case corruptedStreamingToolCall(OpenAICorruptedStreamingToolCallError)
  case terminalError(any Error)
}

/// Non-retryable HTTP failure captured for adaptive L1/L2/L3 and Tier 1/2/3 evaluation.
struct OpenAIWireHTTPFailure: Sendable {
  var statusCode: Int
  var providerCode: String?
  var message: String
  var classification: WireErrorClassification

  init(
    statusCode: Int,
    providerCode: String?,
    message: String,
    classification: WireErrorClassification,
  ) {
    self.statusCode = statusCode
    self.providerCode = providerCode
    self.message = message
    self.classification = classification
  }
}

/// Corrupted streaming tool call signal used internally to trigger L2 non-streaming tool retry
/// under `CompatibilityPolicy.adaptive` before any channel events are emitted.
struct OpenAICorruptedStreamingToolCallError: Error, Sendable {
  var reason: String

  init(reason: String) {
    self.reason = reason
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
  var structuredTier: OpenAIStructuredOutputTier?
  var allowsJSONObjectFallback: Bool
}

enum OpenAIStructuredOutputTier: Sendable, Equatable {
  case strictSchema
  case portableSchema
  case jsonObject
}

/// Shared adaptive L1 / L2 / L3 + Tier 1/2/3 downgrade classifier for both OpenAI protocols.
enum OpenAICompatibilityClassifier {
  enum Action: Sendable {
    case retryWithPortableSchema(reason: String)
    case retryWithAdaptiveMutation(CompatibilityEvent)
    case latchToolCallingUnsupported(reason: String)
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

    // Tier 1 -> Tier 2 `portableSchema` automatic single retry (active in BOTH .strict and .adaptive)
    // when the provider rejects specific JSON Schema validation keywords (e.g. minimum/pattern/minItems).
    if sent.structuredTier == .strictSchema,
      SchemaNormalizer.isSchemaConstraintRejectionError(
        statusCode: statusCode,
        message: message,
        providerCode: providerCode,
      ),
      !isWholeJSONSchemaFormatUnsupported(detail: detail)
    {
      return .retryWithPortableSchema(reason: message)
    }

    // Opt-in Tier 3 `json_object` fallback (only when explicitly enabled by caller).
    if sent.allowsJSONObjectFallback,
      let tier = sent.structuredTier,
      tier != .jsonObject,
      statusCode == 400,
      isJSONSchemaFormatRejected(detail: detail)
    {
      let changed = stateBox.update { caps in
        guard !caps.usesJSONObjectStructuredOutput else { return false }
        caps.usesJSONObjectStructuredOutput = true
        return true
      }
      if changed {
        return .retryWithAdaptiveMutation(.downgradedStructuredOutputToJSONObject(reason: message))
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
      if changed {
        return .retryWithAdaptiveMutation(.strippedReplayItemIDs(reason: message))
      }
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
      if changed {
        return .retryWithAdaptiveMutation(.omittedTemperature(reason: message))
      }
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
      if changed {
        return .retryWithAdaptiveMutation(.switchedToLegacyMaxTokens(reason: message))
      }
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
      if changed {
        return .retryWithAdaptiveMutation(.omittedEncryptedReasoningInclude(reason: message))
      }
    }

    // L1.4: tool_stream rejected
    if sent.toolStream, detail.contains("tool_stream") {
      let changed = stateBox.update { caps in
        guard !caps.omitsToolStreamParameter else { return false }
        caps.omitsToolStreamParameter = true
        return true
      }
      if changed {
        return .retryWithAdaptiveMutation(.omittedToolStreamParameter(reason: message))
      }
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
      if changed {
        return .retryWithAdaptiveMutation(.omittedStreamOptions(reason: message))
      }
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
      if changed {
        return .retryWithAdaptiveMutation(.downgradedToolSchemaToNonStrict(reason: message))
      }
    }

    // L1.7: parallel_tool_calls rejected
    if sent.parallelToolCalls, detail.contains("parallel_tool_calls") {
      let changed = stateBox.update { caps in
        guard caps.supportsParallelToolCalls else { return false }
        caps.supportsParallelToolCalls = false
        return true
      }
      if changed {
        return .retryWithAdaptiveMutation(.omittedParallelToolCalls(reason: message))
      }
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
      if changed {
        return .retryWithAdaptiveMutation(.downgradedToolChoiceToAuto(reason: message))
      }
    }

    // L2: streaming + tools rejected
    if sent.streaming, sent.tools, isStreamingWithToolsUnsupported(detail: detail) {
      let changed = stateBox.update { caps in
        guard caps.toolStreaming != .nonStreamingTools else { return false }
        caps.toolStreaming = .nonStreamingTools
        return true
      }
      if changed {
        return .retryWithAdaptiveMutation(.switchedToNonStreamingTools(reason: message))
      }
    }

    // L3: native tool calling unsupported
    if sent.tools, isNativeToolCallingUnsupported(detail: detail) {
      _ = stateBox.update { caps in
        guard caps.toolCalling != .unsupported else { return false }
        caps.toolCalling = .unsupported
        return true
      }
      return .latchToolCallingUnsupported(reason: message)
    }

    return .none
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

  private static func isWholeJSONSchemaFormatUnsupported(detail: String) -> Bool {
    let specificConstraintKeywords = [
      "minimum", "maximum", "exclusiveminimum", "exclusivemaximum",
      "minitems", "maxitems", "minlength", "maxlength",
      "multipleof", "uniqueitems", "pattern", "format",
      "additionalproperties", "x-order", "oneof", "keyword",
    ]
    // Note: `response_format` and `text.format` contain the substring "format",
    // so check standalone constraint keywords after stripping those parameter names.
    let stripped =
      detail
      .replacingOccurrences(of: "response_format", with: "")
      .replacingOccurrences(of: "text.format", with: "")
    if specificConstraintKeywords.contains(where: { stripped.contains($0) }) {
      return false
    }
    return detail.contains("json_schema") || detail.contains("response_format") || detail.contains("text.format")
  }

  private static func isJSONSchemaFormatRejected(detail: String) -> Bool {
    let mentionsFormat =
      detail.contains("json_schema")
      || detail.contains("response_format")
      || detail.contains("text.format")
      || detail.contains("structured output")
    guard mentionsFormat else { return false }
    let indicators = [
      "not support", "unsupported", "does not support", "invalid",
      "not allowed", "unavailable", "json_object",
    ]
    return indicators.contains(where: { detail.contains($0) })
  }
}
