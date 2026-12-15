import Foundation

/// Aggregated token usage reported by Gemini Interactions (`interaction.completed` / unary response).
///
/// Note: `totalOutputTokens` on the wire EXCLUDES `totalThoughtTokens`; the bridge maps
/// `output.totalTokenCount = totalOutputTokens + totalThoughtTokens`.
struct GeminiInteractionsUsage: Sendable, Equatable {
  var totalInputTokens: Int
  var totalCachedTokens: Int
  var totalOutputTokens: Int
  var totalThoughtTokens: Int
  var totalToolUseTokens: Int
  var totalTokens: Int

  init(
    totalInputTokens: Int = 0,
    totalCachedTokens: Int = 0,
    totalOutputTokens: Int = 0,
    totalThoughtTokens: Int = 0,
    totalToolUseTokens: Int = 0,
    totalTokens: Int = 0,
  ) {
    self.totalInputTokens = totalInputTokens
    self.totalCachedTokens = totalCachedTokens
    self.totalOutputTokens = totalOutputTokens
    self.totalThoughtTokens = totalThoughtTokens
    self.totalToolUseTokens = totalToolUseTokens
    self.totalTokens = totalTokens
  }

  init?(from object: JSONObject?) {
    guard let object else { return nil }
    let input = object["total_input_tokens"]?.intValue ?? 0
    let cached = object["total_cached_tokens"]?.intValue ?? 0
    let output = object["total_output_tokens"]?.intValue ?? 0
    let thought = object["total_thought_tokens"]?.intValue ?? 0
    let toolUse = object["total_tool_use_tokens"]?.intValue ?? 0
    let total = object["total_tokens"]?.intValue ?? (input + output + thought + toolUse)
    self.init(
      totalInputTokens: input,
      totalCachedTokens: cached,
      totalOutputTokens: output,
      totalThoughtTokens: thought,
      totalToolUseTokens: toolUse,
      totalTokens: total,
    )
  }

  mutating func formAccumulate(_ other: GeminiInteractionsUsage) {
    totalInputTokens += other.totalInputTokens
    totalCachedTokens += other.totalCachedTokens
    totalOutputTokens += other.totalOutputTokens
    totalThoughtTokens += other.totalThoughtTokens
    totalToolUseTokens += other.totalToolUseTokens
    totalTokens += other.totalTokens
  }
}

/// Decoded wire event from a Gemini Interactions SSE stream.
enum GeminiInteractionsWireEvent: Sendable, Equatable {
  case interactionCreated(interaction: JSONObject?)
  case interactionStatusUpdate(status: String?, continuationToken: String?, usage: GeminiInteractionsUsage?)
  case stepStart(index: Int, step: JSONObject)
  case stepDelta(index: Int, delta: JSONObject)
  case stepStop(index: Int)
  case interactionCompleted(interaction: JSONObject)
  case error(payload: JSONObject)
  case done
  case unknown

  static func parse(from sseEvent: SSEEvent) throws -> GeminiInteractionsWireEvent {
    if sseEvent.isDoneSentinel {
      return .done
    }
    let trimmedData = sseEvent.data.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedData.isEmpty {
      return .unknown
    }

    let rawData = Data(trimmedData.utf8)
    let root: JSONObject
    do {
      root = try JSONObject.parse(rawData)
    } catch {
      // If server tagged `event: error` with non-JSON body, preserve as error payload.
      if sseEvent.event?.lowercased() == "error" {
        return .error(payload: JSONObject([("message", .string(trimmedData))]))
      }
      throw error
    }

    let eventType = (root["event_type"]?.stringValue ?? sseEvent.event ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()

    switch eventType {
    case "interaction.created":
      return .interactionCreated(interaction: root["interaction"]?.objectValue)

    case "interaction.status_update":
      let status =
        root["status"]?.stringValue
        ?? root["interaction"]?["status"]?.stringValue
      let continuationToken =
        root["continuation_token"]?.stringValue
        ?? root["interaction"]?["continuation_token"]?.stringValue
      let usage = GeminiInteractionsUsage(
        from: root["usage"]?.objectValue ?? root["interaction"]?["usage"]?.objectValue
      )
      return .interactionStatusUpdate(
        status: status,
        continuationToken: continuationToken,
        usage: usage,
      )

    case "step.start":
      let index = root["index"]?.intValue ?? 0
      let step = root["step"]?.objectValue ?? JSONObject()
      return .stepStart(index: index, step: step)

    case "step.delta":
      let index = root["index"]?.intValue ?? 0
      let delta = root["delta"]?.objectValue ?? JSONObject()
      return .stepDelta(index: index, delta: delta)

    case "step.stop":
      let index = root["index"]?.intValue ?? 0
      return .stepStop(index: index)

    case "interaction.completed":
      let interaction = root["interaction"]?.objectValue ?? root
      let status = (interaction["status"]?.stringValue ?? root["status"]?.stringValue ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
      if status != "cancelled", status != "canceled",
        RemoteHTTPClient.isNonEmptyErrorValue(root["error"]) || RemoteHTTPClient.isNonEmptyErrorValue(root["errors"])
      {
        return .error(payload: root)
      }
      return .interactionCompleted(interaction: interaction)

    case "error":
      return .error(payload: root)

    case "done":
      return .done

    default:
      if RemoteHTTPClient.hasExplicitEmbeddedError(in: root) {
        return .error(payload: root)
      }
      if eventType.isEmpty,
        root["interaction"] == nil,
        root["steps"] == nil,
        root["step"] == nil,
        root["delta"] == nil,
        RemoteHTTPClient.hasFlatErrorEnvelope(in: root)
      {
        return .error(payload: root)
      }
      // Forward-compatible: unknown event types MUST be silently ignored.
      return .unknown
    }
  }
}
