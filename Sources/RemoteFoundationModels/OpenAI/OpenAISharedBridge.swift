import Foundation
import FoundationModels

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
