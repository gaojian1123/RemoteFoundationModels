import Foundation

/// Incremental SSE & unary JSON accumulator for the OpenAI Responses API (`POST .../responses`).
package struct OpenAIResponsesSSEAccumulator: Sendable {
    package struct DecodedReasoningItem: Sendable, Equatable {
        package var outputIndex: Int
        package var itemID: String?
        package var visibleText: String
        package var encryptedContent: String?
        package var verbatimJSON: String?
    }

    package struct DecodedFunctionCall: Sendable, Equatable {
        package var outputIndex: Int
        package var itemID: String?
        package var callID: String
        package var name: String
        package var arguments: String
        package var verbatimJSON: String?
        package var hasConflictingDoneArguments: Bool
    }

    package struct DecodedMessageItem: Sendable, Equatable {
        package var outputIndex: Int
        package var itemID: String?
        package var phase: String?
        package var text: String
        package var verbatimJSON: String?
    }

    package enum Emission: Sendable, Equatable {
        case reasoningDelta(outputIndex: Int, text: String)
        case textDelta(entryID: String, text: String)
    }

    private struct ItemSlot: Sendable {
        var outputIndex: Int
        var type: String = ""
        var itemID: String?
        var callID: String?
        var name: String?
        var arguments: String = ""
        var phase: String?
        var text: String = ""
        var reasoningText: String = ""
        var refusal: String = ""
        var encryptedContent: String?
        var doneItemJSON: String?
        var streamedTextDelta: Bool = false
        var hasConflictingDoneArguments: Bool = false
    }

    package var suppressesCommentaryForStructuredOutput: Bool
    private var itemsByIndex: [Int: ItemSlot] = [:]
    private var indexByItemID: [String: Int] = [:]

    package private(set) var usage: OpenAITokenUsage = .zero
    package private(set) var fallbackOutputText: String = ""
    package private(set) var seenCompleted: Bool = false
    package private(set) var seenDoneSentinel: Bool = false
    package private(set) var incompleteReason: String?
    package private(set) var failedError: WireErrorClassification?

    package init(suppressesCommentaryForStructuredOutput: Bool = false) {
        self.suppressesCommentaryForStructuredOutput = suppressesCommentaryForStructuredOutput
    }

    package mutating func process(event: SSEEvent) -> [Emission] {
        let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if event.isDoneSentinel {
            seenDoneSentinel = true
            return []
        }

        guard let obj = try? JSONObject.parse(trimmed) else {
            return []
        }

        let eventType = (obj["type"]?.stringValue ?? event.event ?? "").lowercased()

        switch eventType {
        case "response.created", "response.in_progress":
            if let usageObj = obj["response"]?["usage"]?.objectValue {
                usage = OpenAITokenUsage.parse(from: usageObj)
            }
            return []

        case "response.output_item.added":
            let outputIndex = obj["output_index"]?.intValue ?? itemsByIndex.count
            if let item = obj["item"]?.objectValue {
                var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex)
                applyAddedItem(item, to: &slot)
                itemsByIndex[outputIndex] = slot
                if let itemID = slot.itemID, !itemID.isEmpty {
                    indexByItemID[itemID] = outputIndex
                }
            }
            return []

        case "response.output_text.delta":
            guard let delta = obj["delta"]?.stringValue, !delta.isEmpty else { return [] }
            let outputIndex = resolveOutputIndex(from: obj)
            var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "message")
            if slot.type.isEmpty { slot.type = "message" }
            if let itemID = obj["item_id"]?.stringValue, !itemID.isEmpty {
                slot.itemID = itemID
                indexByItemID[itemID] = outputIndex
            }
            slot.text += delta
            if shouldSuppressText(for: slot) {
                itemsByIndex[outputIndex] = slot
                return []
            }
            slot.streamedTextDelta = true
            itemsByIndex[outputIndex] = slot
            let entryID = slot.itemID ?? "resp_msg_\(outputIndex)"
            return [.textDelta(entryID: entryID, text: delta)]

        case "response.output_text.done":
            let outputIndex = resolveOutputIndex(from: obj)
            var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "message")
            if slot.type.isEmpty { slot.type = "message" }
            if let itemID = obj["item_id"]?.stringValue, !itemID.isEmpty {
                slot.itemID = itemID
                indexByItemID[itemID] = outputIndex
            }
            if let fullText = obj["text"]?.stringValue, !fullText.isEmpty {
                if slot.text.isEmpty {
                    slot.text = fullText
                }
                if !shouldSuppressText(for: slot), !slot.streamedTextDelta {
                    slot.streamedTextDelta = true
                    itemsByIndex[outputIndex] = slot
                    let entryID = slot.itemID ?? "resp_msg_\(outputIndex)"
                    return [.textDelta(entryID: entryID, text: fullText)]
                }
            }
            itemsByIndex[outputIndex] = slot
            return []

        case "response.refusal.delta":
            if let delta = obj["delta"]?.stringValue, !delta.isEmpty {
                let outputIndex = resolveOutputIndex(from: obj)
                var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "message")
                slot.refusal += delta
                itemsByIndex[outputIndex] = slot
            }
            return []

        case "response.refusal.done":
            if let refusal = obj["refusal"]?.stringValue, !refusal.isEmpty {
                let outputIndex = resolveOutputIndex(from: obj)
                var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "message")
                if slot.refusal.isEmpty { slot.refusal = refusal }
                itemsByIndex[outputIndex] = slot
            }
            return []

        case "response.reasoning_text.delta", "response.reasoning_summary_text.delta":
            guard let delta = obj["delta"]?.stringValue, !delta.isEmpty else { return [] }
            let outputIndex = resolveOutputIndex(from: obj)
            var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "reasoning")
            if slot.type.isEmpty { slot.type = "reasoning" }
            if let itemID = obj["item_id"]?.stringValue, !itemID.isEmpty {
                slot.itemID = itemID
                indexByItemID[itemID] = outputIndex
            }
            slot.reasoningText += delta
            itemsByIndex[outputIndex] = slot
            return [.reasoningDelta(outputIndex: outputIndex, text: delta)]

        case "response.function_call_arguments.delta":
            guard let delta = obj["delta"]?.stringValue else { return [] }
            let outputIndex = resolveOutputIndex(from: obj)
            var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "function_call")
            if slot.type.isEmpty { slot.type = "function_call" }
            if let itemID = obj["item_id"]?.stringValue, !itemID.isEmpty {
                slot.itemID = itemID
                indexByItemID[itemID] = outputIndex
            }
            slot.arguments += delta
            itemsByIndex[outputIndex] = slot
            return []

        case "response.function_call_arguments.done":
            let outputIndex = resolveOutputIndex(from: obj)
            var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "function_call")
            if slot.type.isEmpty { slot.type = "function_call" }
            if let itemID = obj["item_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !itemID.isEmpty {
                slot.itemID = itemID
                indexByItemID[itemID] = outputIndex
            }
            if let callID = obj["call_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !callID.isEmpty {
                slot.callID = callID
            }
            if let name = obj["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                slot.name = name
            }
            if let args = obj["arguments"]?.stringValue {
                Self.mergeAuthoritativeArguments(args, into: &slot)
            }
            itemsByIndex[outputIndex] = slot
            return []

        case "response.output_item.done":
            let outputIndex = obj["output_index"]?.intValue ?? resolveOutputIndex(from: obj)
            guard let item = obj["item"]?.objectValue else { return [] }
            var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex)
            let emissions = applyDoneItem(item, to: &slot)
            itemsByIndex[outputIndex] = slot
            if let itemID = slot.itemID, !itemID.isEmpty {
                indexByItemID[itemID] = outputIndex
            }
            return emissions

        case "response.completed":
            seenCompleted = true
            if let resp = obj["response"]?.objectValue {
                if let usageObj = resp["usage"]?.objectValue {
                    usage = OpenAITokenUsage.parse(from: usageObj)
                }
                if let outputText = resp["output_text"]?.stringValue, !outputText.isEmpty {
                    fallbackOutputText = outputText
                }
                return backfillOutput(from: resp)
            }
            return []

        case "response.incomplete":
            if let resp = obj["response"]?.objectValue {
                if let usageObj = resp["usage"]?.objectValue {
                    usage = OpenAITokenUsage.parse(from: usageObj)
                }
                incompleteReason = resp["incomplete_details"]?["reason"]?.stringValue ?? "unknown"
                return backfillOutput(from: resp)
            } else {
                incompleteReason = "unknown"
            }
            return []

        case "response.failed", "error":
            if let usageObj = obj["response"]?["usage"]?.objectValue {
                usage = OpenAITokenUsage.parse(from: usageObj)
            }
            let errorPayload: Data
            if let errObj = obj["response"]?["error"]?.objectValue ?? obj["error"]?.objectValue {
                errorPayload = JSONObject([("error", .object(errObj))]).encodedData()
            } else {
                errorPayload = obj.encodedData()
            }
            failedError = WireErrorDecoder.decode(
                statusCode: 500,
                headers: HTTPHeaders(["Content-Type": "application/json"]),
                body: errorPayload
            )
            return []

        default:
            return []
        }
    }

    package mutating func ingestNonStreamingJSON(_ root: JSONObject) -> [Emission] {
        if let usageObj = root["usage"]?.objectValue {
            usage = OpenAITokenUsage.parse(from: usageObj)
        }
        let status = root["status"]?.stringValue?.lowercased()
        if status == "failed" {
            let errorPayload: Data
            if let errObj = root["error"]?.objectValue {
                errorPayload = JSONObject([("error", .object(errObj))]).encodedData()
            } else {
                errorPayload = root.encodedData()
            }
            failedError = WireErrorDecoder.decode(
                statusCode: 500,
                headers: HTTPHeaders(["Content-Type": "application/json"]),
                body: errorPayload
            )
            return []
        }
        if status == "incomplete" {
            incompleteReason = root["incomplete_details"]?["reason"]?.stringValue ?? "unknown"
        } else {
            seenCompleted = true
        }
        if let outputText = root["output_text"]?.stringValue, !outputText.isEmpty {
            fallbackOutputText = outputText
        }
        return backfillOutput(from: root)
    }

    // MARK: - Extraction

    package func extractReasoningItems() -> [DecodedReasoningItem] {
        itemsByIndex.keys.sorted().compactMap { idx in
            guard let slot = itemsByIndex[idx], slot.type == "reasoning" else { return nil }
            let hasContent = !slot.reasoningText.isEmpty
                || !(slot.encryptedContent?.isEmpty ?? true)
                || !(slot.doneItemJSON?.isEmpty ?? true)
            guard hasContent else { return nil }
            return DecodedReasoningItem(
                outputIndex: slot.outputIndex,
                itemID: slot.itemID,
                visibleText: slot.reasoningText,
                encryptedContent: slot.encryptedContent,
                verbatimJSON: slot.doneItemJSON
            )
        }
    }

    package func extractFunctionCalls() -> [DecodedFunctionCall] {
        itemsByIndex.keys.sorted().compactMap { idx in
            guard let slot = itemsByIndex[idx], slot.type == "function_call" else { return nil }
            let trimmedArgs = slot.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveArgs = trimmedArgs.isEmpty ? "{}" : trimmedArgs
            return DecodedFunctionCall(
                outputIndex: slot.outputIndex,
                itemID: slot.itemID,
                callID: (slot.callID ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                name: (slot.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                arguments: effectiveArgs,
                verbatimJSON: slot.doneItemJSON,
                hasConflictingDoneArguments: slot.hasConflictingDoneArguments
            )
        }
    }

    package func extractHeldCommentaryItems() -> [DecodedMessageItem] {
        guard suppressesCommentaryForStructuredOutput else { return [] }
        return itemsByIndex.keys.sorted().compactMap { idx in
            guard let slot = itemsByIndex[idx],
                  slot.type == "message",
                  shouldSuppressText(for: slot)
            else {
                return nil
            }
            return DecodedMessageItem(
                outputIndex: slot.outputIndex,
                itemID: slot.itemID,
                phase: slot.phase,
                text: slot.text,
                verbatimJSON: slot.doneItemJSON
            )
        }
    }

    package func extractVisibleMessages() -> [DecodedMessageItem] {
        itemsByIndex.keys.sorted().compactMap { idx in
            guard let slot = itemsByIndex[idx],
                  slot.type == "message",
                  !shouldSuppressText(for: slot)
            else {
                return nil
            }
            return DecodedMessageItem(
                outputIndex: slot.outputIndex,
                itemID: slot.itemID,
                phase: slot.phase,
                text: slot.text,
                verbatimJSON: slot.doneItemJSON
            )
        }
    }

    package func extractPreferredMessageText() -> String {
        let visible = extractVisibleMessages().map(\.text).filter { !$0.isEmpty }
        if !visible.isEmpty {
            return visible.joined(separator: "\n")
        }
        return fallbackOutputText
    }

    package func extractRefusals() -> [String] {
        itemsByIndex.keys.sorted().compactMap { idx in
            guard let slot = itemsByIndex[idx], !slot.refusal.isEmpty else { return nil }
            return slot.refusal
        }
    }

    // MARK: - Internal Helpers

    private func shouldSuppressText(for slot: ItemSlot) -> Bool {
        guard suppressesCommentaryForStructuredOutput else { return false }
        guard let phase = slot.phase?.lowercased(), !phase.isEmpty else { return false }
        return phase != "final_answer"
    }

    private func resolveOutputIndex(from obj: JSONObject) -> Int {
        if let explicit = obj["output_index"]?.intValue {
            return explicit
        }
        if let itemID = obj["item_id"]?.stringValue, let known = indexByItemID[itemID] {
            return known
        }
        return itemsByIndex.keys.max() ?? 0
    }

    private mutating func applyAddedItem(_ item: JSONObject, to slot: inout ItemSlot) {
        if let type = item["type"]?.stringValue, !type.isEmpty {
            slot.type = type
        }
        if let id = item["id"]?.stringValue, !id.isEmpty {
            slot.itemID = id
        }
        if let callID = item["call_id"]?.stringValue, !callID.isEmpty {
            slot.callID = callID
        }
        if let name = item["name"]?.stringValue, !name.isEmpty {
            slot.name = name
        }
        if let phase = item["phase"]?.stringValue, !phase.isEmpty {
            slot.phase = phase
        }
        if let enc = item["encrypted_content"]?.stringValue, !enc.isEmpty {
            slot.encryptedContent = enc
        }
        if let args = item["arguments"]?.stringValue, !args.isEmpty, slot.arguments.isEmpty {
            slot.arguments = args
        }
    }

    private mutating func applyDoneItem(_ item: JSONObject, to slot: inout ItemSlot) -> [Emission] {
        applyAddedItem(item, to: &slot)
        slot.doneItemJSON = item.encodedString()

        var emissions: [Emission] = []

        switch slot.type {
        case "reasoning":
            if slot.reasoningText.isEmpty, let summary = item["summary"]?.arrayValue {
                let joined = summary.compactMap { part -> String? in
                    part["text"]?.stringValue
                }.joined(separator: "\n")
                if !joined.isEmpty {
                    slot.reasoningText = joined
                    emissions.append(.reasoningDelta(outputIndex: slot.outputIndex, text: joined))
                }
            }
            if let enc = item["encrypted_content"]?.stringValue, !enc.isEmpty {
                slot.encryptedContent = enc
            }

        case "function_call":
            if let args = item["arguments"]?.stringValue {
                Self.mergeAuthoritativeArguments(args, into: &slot)
            }

        case "message":
            if let contentArr = item["content"]?.arrayValue {
                var extractedText = ""
                for part in contentArr {
                    let partType = part["type"]?.stringValue ?? ""
                    if partType == "output_text" || partType == "text",
                       let t = part["text"]?.stringValue
                    {
                        extractedText += t
                    } else if partType == "refusal",
                              let r = part["refusal"]?.stringValue,
                              slot.refusal.isEmpty
                    {
                        slot.refusal += r
                    }
                }
                if slot.text.isEmpty && !extractedText.isEmpty {
                    slot.text = extractedText
                }
                if !shouldSuppressText(for: slot), !slot.streamedTextDelta, !slot.text.isEmpty {
                    slot.streamedTextDelta = true
                    let entryID = slot.itemID ?? "resp_msg_\(slot.outputIndex)"
                    emissions.append(.textDelta(entryID: entryID, text: slot.text))
                }
            }

        default:
            break
        }

        return emissions
    }

    private mutating func backfillOutput(from responseObj: JSONObject) -> [Emission] {
        guard let output = responseObj["output"]?.arrayValue else {
            return []
        }
        var emissions: [Emission] = []
        for (idx, rawItem) in output.enumerated() {
            guard case .object(let item) = rawItem else { continue }
            var slot = itemsByIndex[idx] ?? ItemSlot(outputIndex: idx)
            emissions.append(contentsOf: applyDoneItem(item, to: &slot))
            itemsByIndex[idx] = slot
            if let itemID = slot.itemID, !itemID.isEmpty {
                indexByItemID[itemID] = idx
            }
        }
        return emissions
    }

    private static func mergeAuthoritativeArguments(_ doneArgs: String, into slot: inout ItemSlot) {
        let trimmedStreamed = slot.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDone = doneArgs.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedStreamed.isEmpty {
            slot.arguments = doneArgs
            return
        }
        if trimmedDone.isEmpty {
            return
        }
        if trimmedStreamed == trimmedDone {
            return
        }
        // Compare parsed JSON equality if both parse cleanly; if they disagree, flag corruption so L2 can retry!
        if let streamedVal = try? JSONValue.parse(trimmedStreamed),
           let doneVal = try? JSONValue.parse(trimmedDone),
           streamedVal == doneVal
        {
            slot.arguments = doneArgs
        } else {
            slot.hasConflictingDoneArguments = true
        }
    }
}
