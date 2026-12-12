package import Foundation
package import FoundationModels
package import RemoteFoundationModelsWire
import Synchronization

/// Stateful per-turn translator converting Gemini Interactions `steps` SSE streams
/// (or unary `application/json` responses) into `LanguageModelExecutorGenerationChannel` events.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
package final class GeminiStreamTranslator: @unchecked Sendable {
    package enum HopOutcome: Sendable, Equatable {
        case completed(status: String)
        case requiresContinuation(token: String?)
    }

    private enum StepKind {
        case thought(
            entryID: String,
            globalIndex: Int,
            rawStep: JSONObject,
            summaryText: String,
            signature: String?,
            emittedSignature: Bool
        )
        case modelOutput(
            entryID: String,
            globalIndex: Int,
            rawStep: JSONObject,
            text: String,
            suppressIncrementalStreaming: Bool
        )
        case functionCall(
            globalIndex: Int,
            rawStep: JSONObject,
            callID: String,
            name: String,
            initialArgumentsObject: JSONObject?,
            initialArgumentsString: String?,
            argumentsBuffer: String
        )
        case unknown
    }

    private let turnID: String
    private let canonicalOrigin: String
    private let isStructuredOutput: Bool
    private let channel: LanguageModelExecutorGenerationChannel

    private let structuredResponseEntryID: String
    private let structuredSegmentID: String
    private let freeTextResponseEntryID: String
    private let toolCallsEntryID: String

    private var nextGlobalStepIndex = 0
    private var activeSteps: [Int: StepKind] = [:]
    private var recordedResponseSteps: [(at: Int, step: JSONObject)] = []

    private var lastSubstantiveStructuredText: String?
    private var latestStructuredText: String?

    private var accumulatedUsage = GeminiInteractionsUsage()
    private var hasUsage = false

    private var lastResponseEntryID: String?
    private var lastToolCallsEntryID: String?
    private var lastReasoningEntryID: String?
    private var emittedToolCallCount = 0
    private var emittedResponseText = false

    private let committedFlag = Mutex<Bool>(false)

    package init(
        turnID: String = UUID().uuidString,
        canonicalOrigin: String,
        isStructuredOutput: Bool,
        channel: LanguageModelExecutorGenerationChannel
    ) {
        self.turnID = turnID
        self.canonicalOrigin = canonicalOrigin
        self.isStructuredOutput = isStructuredOutput
        self.channel = channel
        self.structuredResponseEntryID = "\(turnID)_response_structured"
        self.structuredSegmentID = "\(turnID)_structured_seg"
        self.freeTextResponseEntryID = "\(turnID)_response"
        self.toolCallsEntryID = "\(turnID)_tool_calls"
    }

    package var hasCommittedOutput: Bool {
        committedFlag.withLock { $0 }
    }

    package var finalStructuredText: String? {
        lastSubstantiveStructuredText ?? latestStructuredText
    }

    package var didEmitToolCalls: Bool {
        emittedToolCallCount > 0
    }

    package var observedTokenUsage: RemoteTokenUsage? {
        guard hasUsage else { return nil }
        let usage = RemoteTokenUsage(
            inputTokens: accumulatedUsage.totalInputTokens,
            outputTokens: accumulatedUsage.totalOutputTokens + accumulatedUsage.totalThoughtTokens,
            cachedInputTokens: accumulatedUsage.totalCachedTokens,
            reasoningTokens: accumulatedUsage.totalThoughtTokens
        )
        return usage.isZero ? nil : usage
    }

    private func send(_ event: LanguageModelExecutorGenerationChannel.Event) async {
        committedFlag.withLock { $0 = true }
        await channel.send(event)
    }

    // MARK: - SSE Stream Hop Processing

    package func processSSEStream(
        chunks: AsyncThrowingStream<Data, any Error>
    ) async throws -> HopOutcome {
        activeSteps.removeAll(keepingCapacity: true)
        var parser = SSEParser()
        var terminalOutcome: HopOutcome?

        for try await chunk in chunks {
            try Task.checkCancellation()
            let events = parser.feed(chunk)
            for sseEvent in events {
                if let outcome = try await handleSSEEvent(sseEvent) {
                    terminalOutcome = outcome
                }
            }
        }

        try Task.checkCancellation()

        if let tail = parser.finish() {
            if let outcome = try await handleSSEEvent(tail) {
                terminalOutcome = outcome
            }
        }

        guard let terminalOutcome else {
            throw RemoteModelError.streamInterrupted(
                message: "Gemini Interactions stream ended before receiving an interaction.completed event."
            )
        }
        return terminalOutcome
    }

    // MARK: - Unary JSON Fallback Processing

    package func processUnaryJSON(_ data: Data) async throws -> HopOutcome {
        let root: JSONObject
        do {
            root = try JSONObject.parse(data)
        } catch {
            throw RemoteModelError.streamInterrupted(
                message: "Failed to parse unary Gemini Interactions JSON response: \(error.localizedDescription)"
            )
        }

        let interaction = root["interaction"]?.objectValue ?? root
        if let steps = interaction["steps"]?.arrayValue {
            for (index, stepValue) in steps.enumerated() {
                guard let stepObj = stepValue.objectValue else { continue }
                await handleStepStart(index: index, step: stepObj)
                try await handleStepStop(index: index)
            }
        }
        return try await handleInteractionCompleted(interaction)
    }

    // MARK: - Usage Finalization

    package func emitAccumulatedUsage(finalStatus: String) async {
        guard hasUsage else { return }

        let input = LanguageModelExecutorGenerationChannel.Usage.Input(
            totalTokenCount: accumulatedUsage.totalInputTokens,
            cachedTokenCount: accumulatedUsage.totalCachedTokens
        )
        let output = LanguageModelExecutorGenerationChannel.Usage.Output(
            totalTokenCount: accumulatedUsage.totalOutputTokens + accumulatedUsage.totalThoughtTokens,
            reasoningTokenCount: accumulatedUsage.totalThoughtTokens
        )

        let isPureToolTurn = finalStatus == "requires_action"
            || (!emittedResponseText && emittedToolCallCount > 0)

        if isPureToolTurn {
            if let toolCallsID = lastToolCallsEntryID {
                await send(.toolCalls(entryID: toolCallsID, action: .updateUsage(input: input, output: output)))
            } else if let reasoningID = lastReasoningEntryID {
                await send(.reasoning(entryID: reasoningID, action: .updateUsage(input: input, output: output)))
            }
            return
        }

        if let responseID = lastResponseEntryID {
            await send(.response(entryID: responseID, action: .updateUsage(input: input, output: output)))
        } else if let toolCallsID = lastToolCallsEntryID {
            await send(.toolCalls(entryID: toolCallsID, action: .updateUsage(input: input, output: output)))
        } else if let reasoningID = lastReasoningEntryID {
            await send(.reasoning(entryID: reasoningID, action: .updateUsage(input: input, output: output)))
        }
    }

    // MARK: - Wire Event Dispatch

    private func handleSSEEvent(_ sseEvent: SSEEvent) async throws -> HopOutcome? {
        let wireEvent = try GeminiInteractionsWireEvent.parse(from: sseEvent)
        switch wireEvent {
        case .interactionCreated, .interactionStatusUpdate, .done, .unknown:
            return nil

        case .stepStart(let index, let step):
            await handleStepStart(index: index, step: step)
            return nil

        case .stepDelta(let index, let delta):
            await handleStepDelta(index: index, delta: delta)
            return nil

        case .stepStop(let index):
            try await handleStepStop(index: index)
            return nil

        case .interactionCompleted(let interaction):
            return try await handleInteractionCompleted(interaction)

        case .error(let payload, let rawData):
            let inferredStatus = GeminiInteractionsErrorHelpers.inferredHTTPStatus(from: payload)
            let classification = WireErrorDecoder.decode(
                statusCode: inferredStatus,
                headers: HTTPHeaders(),
                body: rawData
            )
            throw WireRetryableError(classification: classification)
        }
    }

    private func handleStepStart(index: Int, step: JSONObject) async {
        let globalIndex = nextGlobalStepIndex
        nextGlobalStepIndex += 1
        let stepType = step["type"]?.stringValue?.lowercased() ?? ""

        switch stepType {
        case "thought":
            let entryID = "\(turnID)_reasoning_\(globalIndex)"
            let seededSummary = Self.extractBlocksText(from: step["summary"])
            let seededSignature = step["signature"]?.stringValue
            var emittedSignature = false

            if !seededSummary.isEmpty {
                await send(.reasoning(entryID: entryID, action: .appendText(seededSummary, segmentID: nil, tokenCount: 1)))
                lastReasoningEntryID = entryID
            }
            if let seededSignature, !seededSignature.isEmpty {
                await send(.reasoning(entryID: entryID, action: .updateSignature(Data(seededSignature.utf8), tokenCount: 0)))
                lastReasoningEntryID = entryID
                emittedSignature = true
            }

            activeSteps[index] = .thought(
                entryID: entryID,
                globalIndex: globalIndex,
                rawStep: step,
                summaryText: seededSummary,
                signature: seededSignature,
                emittedSignature: emittedSignature
            )

        case "model_output":
            let entryID = isStructuredOutput ? structuredResponseEntryID : freeTextResponseEntryID
            let seededText = Self.extractBlocksText(from: step["content"])
                + (step["text"]?.stringValue ?? "")
            let suppressIncremental = isStructuredOutput && lastSubstantiveStructuredText != nil

            if !seededText.isEmpty {
                if isStructuredOutput {
                    if !suppressIncremental {
                        await send(.response(
                            entryID: entryID,
                            action: .replaceTextSegment(seededText, segmentID: structuredSegmentID, tokenCount: 1)
                        ))
                        lastResponseEntryID = entryID
                        emittedResponseText = true
                    }
                } else {
                    await send(.response(
                        entryID: entryID,
                        action: .appendText(seededText, segmentID: nil, tokenCount: 1)
                    ))
                    lastResponseEntryID = entryID
                    emittedResponseText = true
                }
            }

            activeSteps[index] = .modelOutput(
                entryID: entryID,
                globalIndex: globalIndex,
                rawStep: step,
                text: seededText,
                suppressIncrementalStreaming: suppressIncremental
            )

        case "function_call":
            let rawID = step["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let callID = (rawID?.isEmpty == false) ? rawID! : "call_\(UUID().uuidString.lowercased())"
            let name = step["name"]?.stringValue ?? ""
            let initialArgsObj = step["arguments"]?.objectValue
            let initialArgsStr = step["arguments"]?.stringValue

            activeSteps[index] = .functionCall(
                globalIndex: globalIndex,
                rawStep: step,
                callID: callID,
                name: name,
                initialArgumentsObject: initialArgsObj,
                initialArgumentsString: initialArgsStr,
                argumentsBuffer: initialArgsObj == nil ? (initialArgsStr ?? "") : ""
            )

        default:
            activeSteps[index] = .unknown
        }
    }

    private func handleStepDelta(index: Int, delta: JSONObject) async {
        let deltaType = delta["type"]?.stringValue?.lowercased() ?? ""

        // Lazily initialize step if server omitted `step.start`.
        if activeSteps[index] == nil {
            switch deltaType {
            case "thought_summary", "thought_signature":
                await handleStepStart(index: index, step: JSONObject([("type", .string("thought"))]))
            case "text":
                await handleStepStart(index: index, step: JSONObject([("type", .string("model_output"))]))
            case "arguments_delta":
                await handleStepStart(index: index, step: JSONObject([("type", .string("function_call"))]))
            default:
                return
            }
        }

        guard let current = activeSteps[index] else { return }

        switch (current, deltaType) {
        case (.thought(let entryID, let globalIndex, let rawStep, var summaryText, let signature, let emittedSignature), "thought_summary"):
            let chunk = delta["content"]?["text"]?.stringValue
                ?? delta["text"]?.stringValue
                ?? ""
            if !chunk.isEmpty {
                summaryText.append(chunk)
                await send(.reasoning(entryID: entryID, action: .appendText(chunk, segmentID: nil, tokenCount: 1)))
                lastReasoningEntryID = entryID
            }
            activeSteps[index] = .thought(
                entryID: entryID,
                globalIndex: globalIndex,
                rawStep: rawStep,
                summaryText: summaryText,
                signature: signature,
                emittedSignature: emittedSignature
            )

        case (.thought(let entryID, let globalIndex, let rawStep, let summaryText, _, _), "thought_signature"):
            let sig = delta["signature"]?.stringValue ?? ""
            var didEmit = false
            if !sig.isEmpty {
                await send(.reasoning(entryID: entryID, action: .updateSignature(Data(sig.utf8), tokenCount: 0)))
                lastReasoningEntryID = entryID
                didEmit = true
            }
            activeSteps[index] = .thought(
                entryID: entryID,
                globalIndex: globalIndex,
                rawStep: rawStep,
                summaryText: summaryText,
                signature: sig.isEmpty ? nil : sig,
                emittedSignature: didEmit
            )

        case (.modelOutput(let entryID, let globalIndex, let rawStep, var text, let suppressIncremental), "text"):
            let chunk = delta["text"]?.stringValue ?? ""
            if !chunk.isEmpty {
                text.append(chunk)
                if isStructuredOutput {
                    if !suppressIncremental {
                        await send(.response(
                            entryID: entryID,
                            action: .replaceTextSegment(text, segmentID: structuredSegmentID, tokenCount: 1)
                        ))
                        lastResponseEntryID = entryID
                        emittedResponseText = true
                    }
                } else {
                    await send(.response(
                        entryID: entryID,
                        action: .appendText(chunk, segmentID: nil, tokenCount: 1)
                    ))
                    lastResponseEntryID = entryID
                    emittedResponseText = true
                }
            }
            activeSteps[index] = .modelOutput(
                entryID: entryID,
                globalIndex: globalIndex,
                rawStep: rawStep,
                text: text,
                suppressIncrementalStreaming: suppressIncremental
            )

        case (.functionCall(let globalIndex, let rawStep, let callID, var name, let initialObj, let initialStr, var buffer), "arguments_delta"):
            if let deltaName = delta["name"]?.stringValue, !deltaName.isEmpty, name.isEmpty {
                name = deltaName
            }
            let chunk = delta["arguments"]?.stringValue
                ?? delta["delta"]?.stringValue
                ?? ""
            buffer.append(chunk)
            activeSteps[index] = .functionCall(
                globalIndex: globalIndex,
                rawStep: rawStep,
                callID: callID,
                name: name,
                initialArgumentsObject: initialObj,
                initialArgumentsString: initialStr,
                argumentsBuffer: buffer
            )

        default:
            // Forward-compatible: unknown delta types are silently ignored.
            break
        }
    }

    private func handleStepStop(index: Int) async throws {
        guard let step = activeSteps.removeValue(forKey: index) else {
            return
        }

        switch step {
        case .thought(let entryID, let globalIndex, let rawStep, let summaryText, let signature, let emittedSignature):
            // Preserve ALL thought steps — including pure-signature thoughts with empty summary!
            let hasSignature = signature.map { !$0.isEmpty } ?? false
            guard hasSignature || !summaryText.isEmpty else {
                return
            }

            if let signature, !signature.isEmpty, !emittedSignature {
                await send(.reasoning(entryID: entryID, action: .updateSignature(Data(signature.utf8), tokenCount: 0)))
            }

            var verbatim = rawStep
            verbatim["type"] = .string("thought")
            if let signature, !signature.isEmpty {
                verbatim["signature"] = .string(signature)
            }
            if !summaryText.isEmpty {
                verbatim["summary"] = .array([
                    .object(JSONObject([
                        ("type", .string("text")),
                        ("text", .string(summaryText)),
                    ])),
                ])
            }

            if let metadata = makeStepRecordContent(steps: [(at: globalIndex, step: verbatim)]) {
                await send(.reasoning(entryID: entryID, action: .updateMetadata([GeminiStepMetadata.key: metadata])))
            }
            lastReasoningEntryID = entryID

        case .modelOutput(let entryID, let globalIndex, let rawStep, let text, let suppressIncremental):
            if isStructuredOutput {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let isSubstantive = !trimmed.isEmpty && trimmed != "{}"

                if suppressIncremental {
                    // Only overwrite a previously captured substantive JSON step if this step is also substantive.
                    if isSubstantive {
                        await send(.response(
                            entryID: entryID,
                            action: .replaceTextSegment(text, segmentID: structuredSegmentID, tokenCount: 1)
                        ))
                        lastSubstantiveStructuredText = text
                        lastResponseEntryID = entryID
                        emittedResponseText = true
                    }
                } else if let prior = latestStructuredText,
                          !prior.isEmpty,
                          (try? JSONValue.parse(prior)) == nil,
                          (try? JSONValue.parse(prior + text)) != nil
                {
                    // Reassemble structured JSON split across continuation hops.
                    let combined = prior + text
                    await send(.response(
                        entryID: entryID,
                        action: .replaceTextSegment(combined, segmentID: structuredSegmentID, tokenCount: 1)
                    ))
                    lastSubstantiveStructuredText = combined
                    latestStructuredText = combined
                    lastResponseEntryID = entryID
                    emittedResponseText = true
                } else {
                    if isSubstantive, (try? JSONValue.parse(trimmed)) != nil {
                        lastSubstantiveStructuredText = text
                    }
                    latestStructuredText = text
                }
            }

            var verbatim = rawStep
            verbatim["type"] = .string("model_output")
            verbatim["content"] = .array([
                .object(JSONObject([
                    ("type", .string("text")),
                    ("text", .string(text)),
                ])),
            ])
            recordedResponseSteps.append((at: globalIndex, step: verbatim))

            if emittedResponseText || !text.isEmpty {
                if let metadata = makeStepRecordContent(steps: recordedResponseSteps) {
                    await send(.response(entryID: entryID, action: .updateMetadata([GeminiStepMetadata.key: metadata])))
                }
                lastResponseEntryID = entryID
            }

        case .functionCall(let globalIndex, let rawStep, let callID, let name, let initialObj, let initialStr, let buffer):
            let argsObject: JSONObject
            if !buffer.isEmpty {
                do {
                    argsObject = try JSONObject.parse(buffer)
                } catch {
                    throw GeneratedContent.ParsingError(
                        rawContent: buffer,
                        underlyingError: error,
                        debugDescription: "Malformed JSON object in Gemini function_call arguments for tool '\(name)'."
                    )
                }
            } else if let initialObj {
                argsObject = initialObj
            } else if let initialStr, !initialStr.isEmpty {
                do {
                    argsObject = try JSONObject.parse(initialStr)
                } catch {
                    throw GeneratedContent.ParsingError(
                        rawContent: initialStr,
                        underlyingError: error,
                        debugDescription: "Malformed JSON object in Gemini function_call arguments for tool '\(name)'."
                    )
                }
            } else {
                argsObject = JSONObject()
            }

            let argsString = argsObject.encodedString()
            var verbatim = rawStep
            verbatim["type"] = .string("function_call")
            verbatim["id"] = .string(callID)
            verbatim["name"] = .string(name)
            verbatim["arguments"] = .object(argsObject)

            await send(.toolCalls(
                entryID: toolCallsEntryID,
                action: .toolCall(id: callID, name: name, action: .appendArguments(argsString, tokenCount: 1))
            ))
            if let metadata = makeStepRecordContent(steps: [(at: globalIndex, step: verbatim)]) {
                await send(.toolCalls(
                    entryID: toolCallsEntryID,
                    action: .toolCall(id: callID, name: name, action: .updateMetadata([GeminiStepMetadata.key: metadata]))
                ))
            }
            lastToolCallsEntryID = toolCallsEntryID
            emittedToolCallCount += 1

        case .unknown:
            break
        }
    }

    private func handleInteractionCompleted(_ interaction: JSONObject) async throws -> HopOutcome {
        // Flush any open steps in index order if `step.stop` was omitted by the server.
        let openIndices = activeSteps.keys.sorted()
        for index in openIndices {
            try await handleStepStop(index: index)
        }

        if let usage = GeminiInteractionsUsage(from: interaction["usage"]?.objectValue) {
            accumulatedUsage.formAccumulate(usage)
            hasUsage = true
        }

        let status = (interaction["status"]?.stringValue ?? "completed")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        switch status {
        case "requires_continuation":
            let token = interaction["continuation_token"]?.stringValue
            return .requiresContinuation(token: token)

        case "cancelled", "canceled":
            throw CancellationError()

        case "failed":
            let errorPayload = extractFailurePayload(from: interaction)
            let inferredStatus = GeminiInteractionsErrorHelpers.inferredHTTPStatus(from: errorPayload)
            let classification = WireErrorDecoder.decode(
                statusCode: inferredStatus,
                headers: HTTPHeaders(),
                body: errorPayload.encodedData()
            )
            throw WireRetryableError(classification: classification)

        case "incomplete":
            if isStructuredOutput {
                throw GeneratedContent.ParsingError(
                    rawContent: finalStructuredText ?? "",
                    debugDescription: "Gemini interaction terminated with status 'incomplete' before completing structured output."
                )
            }
            return .completed(status: status)

        default:
            return .completed(status: status)
        }
    }

    // MARK: - Helpers

    private func extractFailurePayload(from interaction: JSONObject) -> JSONObject {
        if let errors = interaction["errors"]?.arrayValue,
           let first = errors.first?.objectValue
        {
            return JSONObject([("error", .object(first))])
        }
        if let err = interaction["error"]?.objectValue {
            return JSONObject([("error", .object(err))])
        }
        return JSONObject([
            ("error", .object(JSONObject([
                ("code", .string("api_error")),
                ("message", .string("Gemini interaction failed.")),
            ]))),
        ])
    }

    private func makeStepRecordContent(steps: [(at: Int, step: JSONObject)]) -> GeneratedContent? {
        let encodedSteps: [JSONValue] = steps.map { item in
            .object(JSONObject([
                ("at", .integer(Int64(item.at))),
                ("step", .object(item.step)),
            ]))
        }
        let payload = JSONObject([
            ("origin", .string(canonicalOrigin)),
            ("turn", .string(turnID)),
            ("steps", .array(encodedSteps)),
        ])
        return try? GeneratedContent(json: payload.encodedString())
    }

    private static func extractBlocksText(from value: JSONValue?) -> String {
        guard let value else { return "" }
        switch value {
        case .string(let s):
            return s
        case .array(let items):
            return items.compactMap { item -> String? in
                if let text = item["text"]?.stringValue {
                    return text
                }
                return item.stringValue
            }.joined()
        case .object(let obj):
            return obj["text"]?.stringValue ?? ""
        default:
            return ""
        }
    }
}
