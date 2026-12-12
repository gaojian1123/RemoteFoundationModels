package import Foundation

/// Smart URL resolver and wire-level JSON/usage utilities shared by OpenAI protocols.
package enum OpenAIEndpointURL {
    package enum ProtocolEndpoint: String, Sendable {
        case chatCompletions = "chat_completions"
        case responses = "responses"
    }

    package static func validate(baseURL: URL, modelID: String) throws {
        guard let scheme = baseURL.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = baseURL.host, !host.isEmpty
        else {
            throw RemoteModelError.incompatibleEndpoint(
                statusCode: nil,
                message: "Invalid base URL '\(baseURL.absoluteString)': expected http or https URL with host."
            )
        }
        if modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw RemoteModelError.incompatibleEndpoint(
                statusCode: nil,
                message: "Model ID must not be empty."
            )
        }
    }

    /// Resolves `/chat/completions` or `/responses` from a caller-provided base URL without
    /// duplicating version/stage segments (`v1`, `v2`, `v3`, `v4`, `v1beta`, `openai`, `beta`, `compatible-mode`).
    package static func resolve(baseURL: URL, endpoint: ProtocolEndpoint) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = components.host, !host.isEmpty
        else {
            throw RemoteModelError.incompatibleEndpoint(
                statusCode: nil,
                message: "Invalid base URL '\(baseURL.absoluteString)'."
            )
        }

        var segments = components.path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }

        switch endpoint {
        case .chatCompletions:
            if segments.count >= 2,
               segments[segments.count - 2].lowercased() == "chat",
               segments[segments.count - 1].lowercased() == "completions"
            {
                // Keep explicit endpoint path.
            } else {
                if let last = segments.last?.lowercased(), last == "responses" {
                    segments.removeLast()
                }
                if let last = segments.last?.lowercased(), isVersionOrStageSegment(last) {
                    segments.append("chat")
                    segments.append("completions")
                } else {
                    segments.append("v1")
                    segments.append("chat")
                    segments.append("completions")
                }
            }

        case .responses:
            if let last = segments.last?.lowercased(), last == "responses" {
                // Keep explicit endpoint path.
            } else {
                if segments.count >= 2,
                   segments[segments.count - 2].lowercased() == "chat",
                   segments[segments.count - 1].lowercased() == "completions"
                {
                    segments.removeLast(2)
                }
                if let last = segments.last?.lowercased(), isVersionOrStageSegment(last) {
                    segments.append("responses")
                } else {
                    segments.append("v1")
                    segments.append("responses")
                }
            }
        }

        components.path = "/" + segments.joined(separator: "/")
        guard let url = components.url else {
            throw RemoteModelError.incompatibleEndpoint(
                statusCode: nil,
                message: "Unable to construct endpoint URL from '\(baseURL.absoluteString)'."
            )
        }
        return url
    }

    private static func isVersionOrStageSegment(_ segment: String) -> Bool {
        if segment == "openai" || segment == "beta" || segment == "compatible-mode" {
            return true
        }
        guard segment.hasPrefix("v"), segment.count >= 2 else { return false }
        let rest = segment.dropFirst()
        let digitsEnd = rest.firstIndex(where: { !($0.isASCII && ($0.isNumber || $0 == ".")) }) ?? rest.endIndex
        guard digitsEnd > rest.startIndex else { return false }
        let suffix = rest[digitsEnd...]
        return suffix.isEmpty || suffix == "alpha" || suffix == "beta"
    }
}

package struct OpenAITokenUsage: Sendable, Equatable {
    package var inputTokens: Int
    package var cachedInputTokens: Int
    package var outputTokens: Int
    package var reasoningTokens: Int

    package static let zero = OpenAITokenUsage(
        inputTokens: 0,
        cachedInputTokens: 0,
        outputTokens: 0,
        reasoningTokens: 0
    )

    package init(
        inputTokens: Int,
        cachedInputTokens: Int,
        outputTokens: Int,
        reasoningTokens: Int
    ) {
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.reasoningTokens = reasoningTokens
    }

    package var hasAnyNonZero: Bool {
        inputTokens > 0 || cachedInputTokens > 0 || outputTokens > 0 || reasoningTokens > 0
    }

    package static func parse(from usage: JSONObject) -> OpenAITokenUsage {
        let inputTokens = max(0, usage["input_tokens"]?.intValue ?? usage["prompt_tokens"]?.intValue ?? 0)
        var outputTokens = max(0, usage["output_tokens"]?.intValue ?? usage["completion_tokens"]?.intValue ?? 0)
        let totalTokens = max(0, usage["total_tokens"]?.intValue ?? 0)

        let inputDetails = usage["input_tokens_details"]?.objectValue
            ?? usage["prompt_tokens_details"]?.objectValue
        let outputDetails = usage["output_tokens_details"]?.objectValue
            ?? usage["completion_tokens_details"]?.objectValue

        let cachedTokens = max(
            0,
            inputDetails?["cached_tokens"]?.intValue
                ?? usage["prompt_cache_hit_tokens"]?.intValue
                ?? 0
        )
        var reasoningTokens = max(0, outputDetails?["reasoning_tokens"]?.intValue ?? 0)

        // Unlisted reasoning token accounting (e.g. Gemini OpenAI-compat where
        // total_tokens > prompt_tokens + completion_tokens and reasoning_tokens is omitted).
        if reasoningTokens == 0, totalTokens > inputTokens + outputTokens {
            let unlisted = totalTokens - inputTokens - outputTokens
            reasoningTokens = unlisted
            outputTokens += unlisted
        }

        return OpenAITokenUsage(
            inputTokens: inputTokens,
            cachedInputTokens: cachedTokens,
            outputTokens: outputTokens,
            reasoningTokens: reasoningTokens
        )
    }
}

package enum OpenAIWireFormatting {
    package static func sanitizeSchemaName(_ raw: String) -> String {
        let mapped = raw.map { ch -> Character in
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-") {
                return ch
            }
            return "_"
        }
        let trimmed = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if trimmed.isEmpty {
            return "structured_output"
        }
        return String(trimmed.prefix(64))
    }

    package static func isValidJSONObjectString(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let value = try? JSONValue.parse(trimmed),
              case .object = value
        else {
            return false
        }
        return true
    }

    /// Strips a single outer Markdown code fence (e.g. ```json ... ```) for opt-in Tier 3 `json_object` mode.
    package static func stripMarkdownCodeFence(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else {
            return trimmed
        }
        let afterOpen = trimmed.dropFirst(3)
        guard let firstNewline = afterOpen.firstIndex(of: "\n") else {
            return trimmed
        }
        var inner = afterOpen[afterOpen.index(after: firstNewline)...]
        if let closeRange = inner.range(of: "```", options: .backwards) {
            let trailing = inner[closeRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if trailing.isEmpty {
                inner = inner[..<closeRange.lowerBound]
            }
        }
        return inner.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
