import Foundation

/// 4-state incremental `<think>...</think>` / `<thinking>...</thinking>` splitter with
/// partial-tag lookahead across arbitrary chunk boundaries.
package struct TaggedReasoningSplitter: Sendable {
    package struct Output: Sendable, Equatable {
        package var reasoningDelta: String = ""
        package var answerDelta: String = ""
    }

    private enum State: Sendable {
        case opening(buffer: String)
        case inside(openTag: String, closeTag: String, lookahead: String)
        case closed
        case answer
    }

    private static let openTags: [(open: String, close: String)] = [
        ("<think>", "</think>"),
        ("<thinking>", "</thinking>"),
    ]

    private var state: State = .opening(buffer: "")
    package private(set) var capturedVerbatimBlock: String = ""
    package private(set) var didMatchTag: Bool = false

    package init() {}

    package mutating func feed(_ chunk: String) -> Output {
        guard !chunk.isEmpty else { return Output() }
        var out = Output()

        switch state {
        case .answer:
            out.answerDelta = chunk
            return out

        case .closed:
            let trimmedLeading = dropLeadingWhitespace(chunk)
            if !trimmedLeading.isEmpty {
                state = .answer
                out.answerDelta = trimmedLeading
            }
            return out

        case .opening(var buffer):
            buffer += chunk
            // Ignore leading whitespace before an opening `<think>` / `<thinking>` tag.
            let trimmed = dropLeadingWhitespace(buffer)
            if trimmed.isEmpty {
                state = .opening(buffer: buffer)
                return out
            }

            // Check exact opening tag match.
            for pair in Self.openTags {
                if trimmed.hasPrefix(pair.open) {
                    didMatchTag = true
                    capturedVerbatimBlock += pair.open
                    let remainder = String(trimmed.dropFirst(pair.open.count))
                    state = .inside(openTag: pair.open, closeTag: pair.close, lookahead: "")
                    if !remainder.isEmpty {
                        let sub = feed(remainder)
                        out.reasoningDelta += sub.reasoningDelta
                        out.answerDelta += sub.answerDelta
                    }
                    return out
                }
            }

            // Check if `trimmed` is a valid strict prefix of any open tag.
            if Self.openTags.contains(where: { $0.open.hasPrefix(trimmed) }) {
                state = .opening(buffer: buffer)
                return out
            }

            // Cannot match any opening tag — flush everything as normal answer.
            state = .answer
            out.answerDelta = buffer
            return out

        case .inside(let openTag, let closeTag, let lookahead):
            let combined = lookahead + chunk
            if let range = combined.range(of: closeTag) {
                let thoughtPart = String(combined[..<range.lowerBound])
                if !thoughtPart.isEmpty {
                    out.reasoningDelta += thoughtPart
                    capturedVerbatimBlock += thoughtPart
                }
                capturedVerbatimBlock += closeTag
                let remainder = String(combined[range.upperBound...])
                state = .closed
                if !remainder.isEmpty {
                    let sub = feed(remainder)
                    out.reasoningDelta += sub.reasoningDelta
                    out.answerDelta += sub.answerDelta
                }
                return out
            }

            // Hold back the longest suffix that could be a prefix of `closeTag`.
            let holdLen = longestPrefixSuffixLength(of: combined, matchingPrefixOf: closeTag)
            if holdLen > 0 {
                let splitIdx = combined.index(combined.endIndex, offsetBy: -holdLen)
                let safePart = String(combined[..<splitIdx])
                let nextLookahead = String(combined[splitIdx...])
                if !safePart.isEmpty {
                    out.reasoningDelta += safePart
                    capturedVerbatimBlock += safePart
                }
                state = .inside(openTag: openTag, closeTag: closeTag, lookahead: nextLookahead)
            } else {
                out.reasoningDelta += combined
                capturedVerbatimBlock += combined
                state = .inside(openTag: openTag, closeTag: closeTag, lookahead: "")
            }
            return out
        }
    }

    package mutating func finish() -> Output {
        var out = Output()
        switch state {
        case .opening(let buffer):
            if !buffer.isEmpty {
                out.answerDelta = buffer
            }
            state = .answer
        case .inside(_, _, let lookahead):
            if !lookahead.isEmpty {
                out.reasoningDelta = lookahead
                capturedVerbatimBlock += lookahead
            }
            state = .answer
        case .closed, .answer:
            break
        }
        return out
    }

    private func dropLeadingWhitespace(_ text: String) -> String {
        var idx = text.startIndex
        while idx < text.endIndex && text[idx].isWhitespace {
            idx = text.index(after: idx)
        }
        return String(text[idx...])
    }

    private func longestPrefixSuffixLength(of text: String, matchingPrefixOf tag: String) -> Int {
        let maxLen = min(text.count, tag.count - 1)
        guard maxLen > 0 else { return 0 }
        for len in stride(from: maxLen, through: 1, by: -1) {
            let suffix = text.suffix(len)
            if tag.hasPrefix(suffix) {
                return len
            }
        }
        return 0
    }
}

/// Collision-safe Chat Completions tool call assembler keyed by `Place(index, order)`.
/// Handles:
/// 1. Distinct `index` values.
/// 2. Omitted `index` (continues last place unless a new distinct `id` arrives).
/// 3. Colliding `index: 0` across parallel calls (bumps `order += 1` on distinct `id`,
///    different `name`, or new `{`/`[` once existing arguments form a valid JSON object).
/// 4. Arguments arriving before `name`.
/// 5. Missing `id` (synthesizes `call_<UUID>`).
/// 6. Empty arguments normalized to `"{}"`.
package struct OpenAIChatToolCallAssembler: Sendable {
    package struct Place: Hashable, Comparable, Sendable {
        package var index: Int
        package var order: Int

        package init(index: Int, order: Int) {
            self.index = index
            self.order = order
        }

        package static func < (lhs: Place, rhs: Place) -> Bool {
            if lhs.index != rhs.index {
                return lhs.index < rhs.index
            }
            return lhs.order < rhs.order
        }
    }

    package struct AssembledToolCall: Sendable, Equatable {
        package var place: Place
        package var id: String
        package var name: String
        package var arguments: String
        package var googleThoughtSignature: String?
    }

    private struct Slot: Sendable {
        var id: String = ""
        var name: String = ""
        var arguments: String = ""
        var googleThoughtSignature: String?
    }

    private var slots: [Place: Slot] = [:]
    private var maxOrderForIndex: [Int: Int] = [:]
    private var lastPlace: Place?
    private var nextSyntheticIndex: Int = 0

    package init() {}

    package var isEmpty: Bool {
        slots.isEmpty
    }

    package mutating func ingest(deltaToolCall obj: JSONObject) {
        let incomingIndex = obj["index"]?.intValue
        let incomingID = obj["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let functionObj = obj["function"]?.objectValue
        let incomingName = functionObj?["name"]?.stringValue ?? ""
        let incomingArgs = functionObj?["arguments"]?.stringValue ?? ""
        let thoughtSig = extractGoogleThoughtSignature(from: obj)

        let place = resolvePlace(
            incomingIndex: incomingIndex,
            incomingID: incomingID,
            incomingName: incomingName,
            incomingArgs: incomingArgs
        )

        var slot = slots[place] ?? Slot()
        if !incomingID.isEmpty && slot.id.isEmpty {
            slot.id = incomingID
        }
        if !incomingName.isEmpty {
            // Some gateways stream function name in fragments or repeat the full name;
            // if the slot name is empty, set it; if a non-empty fragment arrives on the same call,
            // only append when it's not an identical repeat.
            if slot.name.isEmpty {
                slot.name = incomingName
            } else if slot.name != incomingName {
                slot.name += incomingName
            }
        }
        if !incomingArgs.isEmpty {
            slot.arguments += incomingArgs
        }
        if let thoughtSig, !thoughtSig.isEmpty {
            slot.googleThoughtSignature = thoughtSig
        }

        slots[place] = slot
        lastPlace = place
        if place.index >= nextSyntheticIndex {
            nextSyntheticIndex = place.index + 1
        }
    }

    package func finalize() -> [AssembledToolCall] {
        slots.keys.sorted().map { place in
            let slot = slots[place] ?? Slot()
            let finalID: String
            if !slot.id.isEmpty {
                finalID = slot.id
            } else {
                let raw = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24)
                finalID = "call_\(raw)"
            }
            let trimmedArgs = slot.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveArgs = trimmedArgs.isEmpty ? "{}" : trimmedArgs
            return AssembledToolCall(
                place: place,
                id: finalID,
                name: slot.name.trimmingCharacters(in: .whitespacesAndNewlines),
                arguments: effectiveArgs,
                googleThoughtSignature: slot.googleThoughtSignature
            )
        }
    }

    private mutating func resolvePlace(
        incomingIndex: Int?,
        incomingID: String,
        incomingName: String,
        incomingArgs: String
    ) -> Place {
        if let idx = incomingIndex {
            let currentOrder = maxOrderForIndex[idx] ?? 0
            let candidate = Place(index: idx, order: currentOrder)
            if let existing = slots[candidate],
               shouldSplitCollision(existing: existing, incomingID: incomingID, incomingName: incomingName, incomingArgs: incomingArgs)
            {
                let nextOrder = currentOrder + 1
                maxOrderForIndex[idx] = nextOrder
                return Place(index: idx, order: nextOrder)
            }
            if maxOrderForIndex[idx] == nil {
                maxOrderForIndex[idx] = 0
            }
            return candidate
        }

        // Omitted index: continue `lastPlace` unless a new distinct `id` or collision arrives.
        if let last = lastPlace, let existing = slots[last] {
            if !incomingID.isEmpty && !existing.id.isEmpty && incomingID != existing.id {
                let nextIdx = nextSyntheticIndex
                nextSyntheticIndex += 1
                maxOrderForIndex[nextIdx] = 0
                return Place(index: nextIdx, order: 0)
            }
            if shouldSplitCollision(existing: existing, incomingID: incomingID, incomingName: incomingName, incomingArgs: incomingArgs) {
                let nextOrder = (maxOrderForIndex[last.index] ?? last.order) + 1
                maxOrderForIndex[last.index] = nextOrder
                return Place(index: last.index, order: nextOrder)
            }
            return last
        }

        let allocated = nextSyntheticIndex
        nextSyntheticIndex += 1
        maxOrderForIndex[allocated] = 0
        return Place(index: allocated, order: 0)
    }

    private func shouldSplitCollision(
        existing: Slot,
        incomingID: String,
        incomingName: String,
        incomingArgs: String
    ) -> Bool {
        // 1. Distinct non-empty tool call ID at the same index -> parallel collision.
        if !incomingID.isEmpty && !existing.id.isEmpty && incomingID != existing.id {
            return true
        }
        // 2. Existing already has a complete JSON object for arguments:
        //    either a new name arrives OR a new JSON object/array opening arrives.
        let hasWholeArguments = OpenAIWireFormatting.isValidJSONObjectString(existing.arguments)
        if hasWholeArguments {
            if !incomingName.isEmpty && !existing.name.isEmpty {
                return true
            }
            let trimmedIncomingArgs = incomingArgs.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedIncomingArgs.hasPrefix("{") || trimmedIncomingArgs.hasPrefix("[") {
                return true
            }
        }
        // 3. Different non-empty name when existing already has arguments or a distinct complete name
        //    and incoming starts fresh with a new ID or already-formed JSON arguments.
        if !incomingName.isEmpty && !existing.name.isEmpty && incomingName != existing.name {
            let trimmedExisting = existing.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedExisting.isEmpty {
                return true
            }
        }
        return false
    }

    private func extractGoogleThoughtSignature(from obj: JSONObject) -> String? {
        obj["extra_content"]?["google"]?["thought_signature"]?.stringValue
    }
}

/// Merged OpenRouter `reasoning_details` entry accumulator.
package struct OpenRouterReasoningDetailsMerger: Sendable {
    private struct Key: Hashable, Sendable {
        var type: String
        var index: Int
        var id: String
    }

    private var orderedKeys: [Key] = []
    private var entries: [Key: JSONObject] = [:]

    package init() {}

    package var isEmpty: Bool { orderedKeys.isEmpty }

    package mutating func ingest(_ details: [JSONValue]) {
        for (fallbackIdx, raw) in details.enumerated() {
            guard case .object(let obj) = raw else { continue }
            let type = obj["type"]?.stringValue ?? "reasoning.text"
            let index = obj["index"]?.intValue ?? fallbackIdx
            let id = obj["id"]?.stringValue ?? ""
            let key = Key(type: type, index: index, id: id)

            if var existing = entries[key] {
                if let text = obj["text"]?.stringValue, !text.isEmpty {
                    let prev = existing["text"]?.stringValue ?? ""
                    existing["text"] = .string(prev + text)
                }
                if let summary = obj["summary"]?.stringValue, !summary.isEmpty {
                    let prev = existing["summary"]?.stringValue ?? ""
                    existing["summary"] = .string(prev + summary)
                }
                if let data = obj["data"]?.stringValue, !data.isEmpty {
                    let prev = existing["data"]?.stringValue ?? ""
                    existing["data"] = .string(prev + data)
                }
                if let sig = obj["signature"]?.stringValue, !sig.isEmpty {
                    existing["signature"] = .string(sig)
                }
                if let format = obj["format"]?.stringValue, !format.isEmpty {
                    existing["format"] = .string(format)
                }
                entries[key] = existing
            } else {
                orderedKeys.append(key)
                entries[key] = obj
            }
        }
    }

    package func mergedArray() -> [JSONValue] {
        orderedKeys.compactMap { key in
            entries[key].map { .object($0) }
        }
    }

    /// Filters merged `reasoning_details` for replay, dropping unsigned `reasoning.text` items
    /// for `anthropic-claude-v1` and `google-gemini-v1` formats.
    package static func filteredForReplay(_ rawDetails: [JSONValue]) -> [JSONValue] {
        rawDetails.filter { item in
            guard case .object(let obj) = item else { return false }
            let type = obj["type"]?.stringValue ?? ""
            let format = obj["format"]?.stringValue?.lowercased() ?? ""
            if type == "reasoning.text",
               (format == "anthropic-claude-v1" || format == "google-gemini-v1")
            {
                let sig = obj["signature"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return !sig.isEmpty
            }
            return true
        }
    }
}

/// Incremental SSE & unary JSON accumulator for OpenAI Chat Completions.
package struct OpenAIChatSSEAccumulator: Sendable {
    package enum Emission: Sendable, Equatable {
        case reasoningDelta(String)
        case textDelta(String)
    }

    package var extractsTaggedReasoning: Bool
    private var taggedSplitter = TaggedReasoningSplitter()
    package private(set) var hasStructuredReasoning: Bool = false

    package private(set) var reasoningContentText: String = ""
    package private(set) var genericReasoningText: String = ""
    package private(set) var reasoningDetailsMerger = OpenRouterReasoningDetailsMerger()
    package private(set) var messageGoogleThoughtSignature: String?
    package private(set) var taggedReasoningText: String = ""
    package private(set) var taggedVerbatimBlock: String = ""

    package private(set) var answerText: String = ""
    package private(set) var refusalText: String = ""
    package private(set) var finishReason: String?
    package private(set) var seenDoneSentinel: Bool = false
    package private(set) var usage: OpenAITokenUsage?
    package private(set) var toolCallAssembler = OpenAIChatToolCallAssembler()
    package private(set) var streamError: WireErrorClassification?

    package init(extractsTaggedReasoning: Bool = true) {
        self.extractsTaggedReasoning = extractsTaggedReasoning
    }

    package mutating func process(event: SSEEvent) -> [Emission] {
        let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if event.isDoneSentinel {
            seenDoneSentinel = true
            return []
        }

        if event.event?.lowercased() == "error" {
            streamError = WireErrorDecoder.decode(
                statusCode: 500,
                headers: HTTPHeaders(["Content-Type": "application/json"]),
                body: Data(trimmed.utf8)
            )
            return []
        }

        guard let obj = try? JSONObject.parse(trimmed) else {
            return []
        }

        if obj["error"] != nil {
            let status = obj["error"]?["status"]?.intValue ?? 500
            streamError = WireErrorDecoder.decode(
                statusCode: status,
                headers: HTTPHeaders(["Content-Type": "application/json"]),
                body: Data(trimmed.utf8)
            )
            return []
        }

        if let usageObj = obj["usage"]?.objectValue {
            usage = OpenAITokenUsage.parse(from: usageObj)
        }

        guard let choices = obj["choices"]?.arrayValue,
              let firstChoice = choices.first?.objectValue
        else {
            return []
        }

        if let reason = firstChoice["finish_reason"]?.stringValue, !reason.isEmpty {
            finishReason = reason
        }

        let deltaObj = firstChoice["delta"]?.objectValue ?? firstChoice["message"]?.objectValue
        guard let delta = deltaObj else {
            return []
        }

        return ingestMessageOrDelta(delta)
    }

    package mutating func ingestNonStreamingJSON(_ root: JSONObject) -> [Emission] {
        if root["error"] != nil {
            streamError = WireErrorDecoder.decode(
                statusCode: 500,
                headers: HTTPHeaders(["Content-Type": "application/json"]),
                body: root.encodedData()
            )
            return []
        }
        if let usageObj = root["usage"]?.objectValue {
            usage = OpenAITokenUsage.parse(from: usageObj)
        }
        guard let choices = root["choices"]?.arrayValue,
              let firstChoice = choices.first?.objectValue
        else {
            return []
        }
        if let reason = firstChoice["finish_reason"]?.stringValue, !reason.isEmpty {
            finishReason = reason
        }
        guard let message = firstChoice["message"]?.objectValue else {
            return []
        }
        var emissions = ingestMessageOrDelta(message)
        emissions.append(contentsOf: finish())
        return emissions
    }

    package mutating func finish() -> [Emission] {
        guard extractsTaggedReasoning && !hasStructuredReasoning else {
            return []
        }
        let tail = taggedSplitter.finish()
        var emissions: [Emission] = []
        if !tail.reasoningDelta.isEmpty {
            taggedReasoningText += tail.reasoningDelta
            emissions.append(.reasoningDelta(tail.reasoningDelta))
        }
        if !tail.answerDelta.isEmpty {
            answerText += tail.answerDelta
            emissions.append(.textDelta(tail.answerDelta))
        }
        if taggedSplitter.didMatchTag {
            taggedVerbatimBlock = taggedSplitter.capturedVerbatimBlock
        }
        return emissions
    }

    private mutating func ingestMessageOrDelta(_ delta: JSONObject) -> [Emission] {
        var emissions: [Emission] = []

        // Structured reasoning fields (DeepSeek `reasoning_content`, Groq/Ollama/vLLM `reasoning`, OpenRouter `reasoning_details`)
        if let rc = delta["reasoning_content"]?.stringValue, !rc.isEmpty {
            hasStructuredReasoning = true
            reasoningContentText += rc
            emissions.append(.reasoningDelta(rc))
        }
        if let r = delta["reasoning"]?.stringValue, !r.isEmpty {
            hasStructuredReasoning = true
            genericReasoningText += r
            if delta["reasoning_content"]?.stringValue?.isEmpty ?? true {
                emissions.append(.reasoningDelta(r))
            }
        }
        if let details = delta["reasoning_details"]?.arrayValue, !details.isEmpty {
            hasStructuredReasoning = true
            reasoningDetailsMerger.ingest(details)
            // Extract visible reasoning text when neither `reasoning_content` nor `reasoning` carried it
            if (delta["reasoning_content"]?.stringValue?.isEmpty ?? true)
                && (delta["reasoning"]?.stringValue?.isEmpty ?? true)
            {
                for item in details {
                    if let text = item["text"]?.stringValue ?? item["summary"]?.stringValue, !text.isEmpty {
                        emissions.append(.reasoningDelta(text))
                    }
                }
            }
        }

        // Gemini OpenAI-compat message-level thought signature
        if let sig = delta["extra_content"]?["google"]?["thought_signature"]?.stringValue, !sig.isEmpty {
            messageGoogleThoughtSignature = sig
        }

        // Refusal
        if let refusal = delta["refusal"]?.stringValue, !refusal.isEmpty {
            refusalText += refusal
        }

        // Tool calls
        if let toolCalls = delta["tool_calls"]?.arrayValue {
            for rawCall in toolCalls {
                if case .object(let callObj) = rawCall {
                    toolCallAssembler.ingest(deltaToolCall: callObj)
                }
            }
        }

        // Content (either raw text or `<think>`-split when structured reasoning is absent)
        if let content = delta["content"]?.stringValue, !content.isEmpty {
            if extractsTaggedReasoning && !hasStructuredReasoning {
                let split = taggedSplitter.feed(content)
                if !split.reasoningDelta.isEmpty {
                    taggedReasoningText += split.reasoningDelta
                    emissions.append(.reasoningDelta(split.reasoningDelta))
                }
                if !split.answerDelta.isEmpty {
                    answerText += split.answerDelta
                    emissions.append(.textDelta(split.answerDelta))
                }
                if taggedSplitter.didMatchTag {
                    taggedVerbatimBlock = taggedSplitter.capturedVerbatimBlock
                }
            } else {
                answerText += content
                emissions.append(.textDelta(content))
            }
        }

        return emissions
    }
}
