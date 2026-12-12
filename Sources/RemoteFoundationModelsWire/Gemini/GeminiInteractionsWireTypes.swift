package import Foundation

/// Aggregated token usage reported by Gemini Interactions (`interaction.completed` / unary response).
/// Note: `totalOutputTokens` on the wire EXCLUDES `totalThoughtTokens`; the bridge maps
/// `output.totalTokenCount = totalOutputTokens + totalThoughtTokens`.
package struct GeminiInteractionsUsage: Sendable, Equatable {
    package var totalInputTokens: Int
    package var totalCachedTokens: Int
    package var totalOutputTokens: Int
    package var totalThoughtTokens: Int
    package var totalToolUseTokens: Int
    package var totalTokens: Int

    package init(
        totalInputTokens: Int = 0,
        totalCachedTokens: Int = 0,
        totalOutputTokens: Int = 0,
        totalThoughtTokens: Int = 0,
        totalToolUseTokens: Int = 0,
        totalTokens: Int = 0
    ) {
        self.totalInputTokens = totalInputTokens
        self.totalCachedTokens = totalCachedTokens
        self.totalOutputTokens = totalOutputTokens
        self.totalThoughtTokens = totalThoughtTokens
        self.totalToolUseTokens = totalToolUseTokens
        self.totalTokens = totalTokens
    }

    package init?(from object: JSONObject?) {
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
            totalTokens: total
        )
    }

    package mutating func formAccumulate(_ other: GeminiInteractionsUsage) {
        totalInputTokens += other.totalInputTokens
        totalCachedTokens += other.totalCachedTokens
        totalOutputTokens += other.totalOutputTokens
        totalThoughtTokens += other.totalThoughtTokens
        totalToolUseTokens += other.totalToolUseTokens
        totalTokens += other.totalTokens
    }
}

/// Decoded wire event from a Gemini Interactions SSE stream.
package enum GeminiInteractionsWireEvent: Sendable, Equatable {
    case interactionCreated(interaction: JSONObject?)
    case interactionStatusUpdate(status: String?, continuationToken: String?, usage: GeminiInteractionsUsage?)
    case stepStart(index: Int, step: JSONObject)
    case stepDelta(index: Int, delta: JSONObject)
    case stepStop(index: Int)
    case interactionCompleted(interaction: JSONObject)
    case error(payload: JSONObject, rawData: Data)
    case done
    case unknown

    package static func parse(from sseEvent: SSEEvent) throws -> GeminiInteractionsWireEvent {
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
                return .error(
                    payload: JSONObject([("message", .string(trimmedData))]),
                    rawData: rawData
                )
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
            let status = root["status"]?.stringValue
                ?? root["interaction"]?["status"]?.stringValue
            let continuationToken = root["continuation_token"]?.stringValue
                ?? root["interaction"]?["continuation_token"]?.stringValue
            let usage = GeminiInteractionsUsage(
                from: root["usage"]?.objectValue ?? root["interaction"]?["usage"]?.objectValue
            )
            return .interactionStatusUpdate(
                status: status,
                continuationToken: continuationToken,
                usage: usage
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
            return .interactionCompleted(interaction: interaction)

        case "error":
            return .error(payload: root, rawData: rawData)

        case "done":
            return .done

        default:
            // Forward-compatible: unknown event types MUST be silently ignored.
            return .unknown
        }
    }
}

/// Maps Gemini Interactions semantic error codes (e.g. from mid-stream SSE `error` or
/// `interaction.completed` `status == "failed"`) to an appropriate HTTP status code for
/// `WireErrorDecoder.decode`.
package enum GeminiInteractionsErrorHelpers {
    package static func inferredHTTPStatus(from payload: JSONObject) -> Int {
        let errorObj = payload["error"]?.objectValue ?? payload
        if let numeric = errorObj["code"]?.intValue, (400...599).contains(numeric) {
            return numeric
        }
        let code = (
            errorObj["code"]?.stringValue
                ?? errorObj["status"]?.stringValue
                ?? errorObj["type"]?.stringValue
                ?? ""
        ).lowercased()

        switch code {
        case "authentication", "unauthenticated", "api_key_invalid", "api_key_expired":
            return 401
        case "payment_required":
            return 402
        case "permission_denied", "forbidden":
            return 403
        case "not_found", "model_not_found":
            return 404
        case "rate_limit_exceeded", "too_many_requests", "quota_exceeded", "resource_exhausted":
            return 429
        case "cancelled", "canceled":
            return 499
        case "service_unavailable":
            return 503
        case "deadline_exceeded", "timeout":
            return 504
        case "invalid_request", "invalid_argument", "parameter_unknown", "failed_precondition":
            return 400
        case "api_error", "internal", "internal_error":
            return 500
        default:
            return 500
        }
    }
}
