package import Foundation
import FoundationModels
package import RemoteFoundationModelsCore

/// Keep malformed wire values invalid until the driver reports usage and validates all calls.
struct OpenAIToolArguments: Sendable, Equatable {
  private(set) var text = ""
  private(set) var corruptionDetail: String?

  var trimmed: String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  mutating func append(_ fragment: JSONValue?) {
    guard let fragment, !fragment.isNull else { return }
    guard let string = fragment.stringValue else {
      corruptionDetail = "non-string argument fragment"
      return
    }
    text += string
  }

  mutating func mergeFinal(_ value: JSONValue?) {
    guard let value else { return }
    guard let raw = value.stringValue else {
      corruptionDetail = "non-string final arguments"
      return
    }
    let final = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let streamed = trimmed
    if final.isEmpty {
      if !streamed.isEmpty {
        corruptionDetail = "conflicting done arguments"
      } else {
        text = ""
      }
      return
    }
    if !streamed.isEmpty && streamed != final {
      guard let earlier = try? JSONValue.parse(streamed), let later = try? JSONValue.parse(final),
        earlier.isJSONSchemaEqual(to: later)
      else {
        corruptionDetail = "conflicting done arguments"
        return
      }
    }
    text = final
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
package enum OpenAIReplayMetadata {
  static let origin = "rfm.origin"
  static let wireKind = "rfm.wire_kind"
  static let rawArguments = "rfm.raw_arguments"
  package static let itemJSON = "rfm.item_json"
  package static let encryptedContent = "rfm.encrypted_content"
  static let phase = "rfm.phase"
  static let outputOrder = "rfm.output_order"
  // Keep the persisted key for transcripts that only held commentary.
  static let heldMessagesJSON = "rfm.held_commentary_json"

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

  static func stringValues(in metadata: [String: GeneratedContent]) -> [String: String] {
    var values: [String: String] = [:]
    for (key, value) in metadata {
      if let decoded = try? value.value(String.self), !decoded.isEmpty {
        values[key] = decoded
      }
    }
    return values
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

/// Resolves normalized Canonical Origins consistently across requested and served model identifiers.
package enum OpenAIReplayOrigin {
  package static func effectiveOrigin(
    endpointURL: URL,
    protocolID: String,
    modelID: String,
    wireExtension: AnyOpenAICompatibleExtension?,
  ) -> String {
    let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
    let canonical =
      (wireExtension?.base.canonicalOriginModelID(for: trimmed) ?? trimmed)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return EndpointURLResolver.makeCanonicalOrigin(
      endpointURL: endpointURL,
      protocolID: protocolID,
      modelID: canonical.isEmpty ? trimmed : canonical,
    )
  }

  package static func effectiveOrigin(
    resolvedEndpoint: ResolvedInferenceEndpoint,
    protocolID: String,
    servedModelID: String?,
    wireExtension: AnyOpenAICompatibleExtension?,
  ) -> String {
    guard let served = servedModelID?.trimmingCharacters(in: .whitespacesAndNewlines), !served.isEmpty else {
      return resolvedEndpoint.canonicalOrigin
    }
    return effectiveOrigin(
      endpointURL: resolvedEndpoint.url,
      protocolID: protocolID,
      modelID: served,
      wireExtension: wireExtension,
    )
  }
}
