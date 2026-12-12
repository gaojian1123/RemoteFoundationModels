public import Foundation
public import FoundationModels
public import RemoteFoundationModelsWire
public import UniformTypeIdentifiers

/// Remote `LanguageModel` targeting the OpenAI Responses wire protocol (`POST .../responses`).
public struct OpenAIResponsesModel: LanguageModel, Sendable {
    public struct Executor: LanguageModelExecutor, Sendable {
        /// Pure-value `Hashable & Sendable` executor configuration (strictly keyless and closure-free).
        public struct Configuration: Hashable, Sendable {
            public var baseURL: URL
            public var modelID: String
            public var options: OpenAIResponsesOptions

            public init(
                baseURL: URL,
                modelID: String,
                options: OpenAIResponsesOptions = .default
            ) {
                self.baseURL = baseURL
                self.modelID = modelID
                self.options = options
            }
        }

        public typealias Model = OpenAIResponsesModel

        public let configuration: Configuration

        public init(configuration: Configuration) throws {
            try OpenAIEndpointURL.validate(baseURL: configuration.baseURL, modelID: configuration.modelID)
            self.configuration = configuration
        }

        public nonisolated(nonsending) func respond(
            to request: LanguageModelExecutorGenerationRequest,
            model: OpenAIResponsesModel,
            streamingInto channel: LanguageModelExecutorGenerationChannel
        ) async throws {
            try Task.checkCancellation()
            try await model.executeRespond(to: request, streamingInto: channel)
        }
    }

    public let configuration: Executor.Configuration
    public let capabilities: LanguageModelCapabilities
    public let authentication: RemoteAuthentication
    public let transport: any HTTPTransport
    public let outboundRequestObserver: OutboundRequestObserver?
    public let compatibilityEventObserver: CompatibilityEventObserver?
    public let tokenUsageObserver: TokenUsageObserver?

    package let adaptiveState: OpenAIAdaptiveStateBox

    public var executorConfiguration: Executor.Configuration { configuration }

    public init(
        baseURL: URL,
        modelID: String,
        authentication: RemoteAuthentication,
        options: OpenAIResponsesOptions = .default,
        capabilities: LanguageModelCapabilities = LanguageModelCapabilities([
            .vision, .guidedGeneration, .reasoning, .toolCalling,
        ]),
        transport: any HTTPTransport = URLSessionHTTPTransport.shared,
        outboundRequestObserver: OutboundRequestObserver? = nil,
        compatibilityEventObserver: CompatibilityEventObserver? = nil,
        tokenUsageObserver: TokenUsageObserver? = nil
    ) {
        self.configuration = Executor.Configuration(
            baseURL: baseURL,
            modelID: modelID,
            options: options
        )
        self.capabilities = capabilities
        self.authentication = authentication
        self.transport = transport
        self.outboundRequestObserver = outboundRequestObserver
        self.compatibilityEventObserver = compatibilityEventObserver
        self.tokenUsageObserver = tokenUsageObserver
        self.adaptiveState = OpenAIAdaptiveStateBox(initial: options.initialCapabilities)
    }

    #if canImport(FoundationModels, _version: 2.1.14)
    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    public nonisolated(nonsending) func supportsDataAttachmentType(_ type: UTType) async throws -> Bool {
        capabilities.contains(.vision) && type.conforms(to: .image)
    }
    #endif

    // MARK: - OpenAIExecutableModel Conformance

    package var baseURL: URL { configuration.baseURL }
    package var modelID: String { configuration.modelID }
    package var protocolEndpoint: OpenAIEndpointURL.ProtocolEndpoint { .responses }
    package var roundPrefixTag: String { "r" }
    package var retryPolicy: RetryPolicy { configuration.options.retryPolicy }
    package var compatibilityPolicy: CompatibilityPolicy { configuration.options.compatibilityPolicy }
    package var allowsJSONObjectFallback: Bool { configuration.options.allowsJSONObjectFallback }
    package var allowsPortableSchemaFallback: Bool { configuration.options.allowsPortableSchemaFallback }

    // MARK: - SSE & Non-Streaming Consumption

    package nonisolated(nonsending) func consumeSSEStream(
        streamResponse: HTTPStreamResponse,
        roundPrefix: String,
        origin: String,
        request: LanguageModelExecutorGenerationRequest,
        structuredTier: OpenAIStructuredOutputTier?,
        committedOutput: OpenAICommittedOutputFlag,
        channel: LanguageModelExecutorGenerationChannel
    ) async throws -> OpenAIAttemptOutcome {
        defer { streamResponse.cancel() }

        var parser = SSEParser()
        var acc = OpenAIResponsesSSEAccumulator(
            suppressesCommentaryForStructuredOutput: request.schema != nil
        )
        let suppressDirectTextStream = (structuredTier == .jsonObject)
        let adaptiveBuffersToolRound = (configuration.options.compatibilityPolicy == .adaptive && !request.enabledToolDefinitions.isEmpty)
        var emittedResponseEntryID: String?
        var streamedReasoningIndices: Set<Int> = []

        do {
            for try await chunk in streamResponse.chunks {
                try Task.checkCancellation()
                for event in parser.feed(chunk) {
                    let emissions = acc.process(event: event)
                    try await dispatchEmissions(
                        emissions,
                        roundPrefix: roundPrefix,
                        suppressDirectTextStream: suppressDirectTextStream,
                        deferReasoningUntilFinalize: adaptiveBuffersToolRound,
                        streamedReasoningIndices: &streamedReasoningIndices,
                        emittedResponseEntryID: &emittedResponseEntryID,
                        committedOutput: committedOutput,
                        channel: channel
                    )
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let classification = WireErrorDecoder.classify(transportError: error)
            if case .cancelled = classification { throw CancellationError() }
            if !committedOutput.isCommitted {
                throw WireRetryableError(classification: classification)
            }
            return .terminalError(classification.toFoundationModelsError())
        }

        // Mandatory post-loop cancellation check.
        try Task.checkCancellation()

        if let trailing = parser.finish() {
            let emissions = acc.process(event: trailing)
            try await dispatchEmissions(
                emissions,
                roundPrefix: roundPrefix,
                suppressDirectTextStream: suppressDirectTextStream,
                deferReasoningUntilFinalize: adaptiveBuffersToolRound,
                streamedReasoningIndices: &streamedReasoningIndices,
                emittedResponseEntryID: &emittedResponseEntryID,
                committedOutput: committedOutput,
                channel: channel
            )
        }

        return try await finalizeAccumulator(
            acc,
            isStreaming: true,
            roundPrefix: roundPrefix,
            origin: origin,
            request: request,
            structuredTier: structuredTier,
            streamedReasoningIndices: streamedReasoningIndices,
            emittedResponseEntryID: emittedResponseEntryID,
            committedOutput: committedOutput,
            channel: channel
        )
    }

    package nonisolated(nonsending) func processNonStreamingJSON(
        body: Data,
        roundPrefix: String,
        origin: String,
        request: LanguageModelExecutorGenerationRequest,
        structuredTier: OpenAIStructuredOutputTier?,
        committedOutput: OpenAICommittedOutputFlag,
        channel: LanguageModelExecutorGenerationChannel
    ) async throws -> OpenAIAttemptOutcome {
        let root: JSONObject
        do {
            root = try JSONObject.parse(body)
        } catch {
            return .terminalError(RemoteModelError.incompatibleEndpoint(
                statusCode: 200,
                message: "Expected JSON object in Responses API response: \(error.localizedDescription)"
            ))
        }

        var acc = OpenAIResponsesSSEAccumulator(
            suppressesCommentaryForStructuredOutput: request.schema != nil
        )
        let emissions = acc.ingestNonStreamingJSON(root)
        let suppressDirectTextStream = (structuredTier == .jsonObject)
        var streamedReasoningIndices: Set<Int> = []
        var emittedResponseEntryID: String?

        try await dispatchEmissions(
            emissions,
            roundPrefix: roundPrefix,
            suppressDirectTextStream: suppressDirectTextStream,
            deferReasoningUntilFinalize: false,
            streamedReasoningIndices: &streamedReasoningIndices,
            emittedResponseEntryID: &emittedResponseEntryID,
            committedOutput: committedOutput,
            channel: channel
        )

        return try await finalizeAccumulator(
            acc,
            isStreaming: false,
            roundPrefix: roundPrefix,
            origin: origin,
            request: request,
            structuredTier: structuredTier,
            streamedReasoningIndices: streamedReasoningIndices,
            emittedResponseEntryID: emittedResponseEntryID,
            committedOutput: committedOutput,
            channel: channel
        )
    }

    private nonisolated(nonsending) func dispatchEmissions(
        _ emissions: [OpenAIResponsesSSEAccumulator.Emission],
        roundPrefix: String,
        suppressDirectTextStream: Bool,
        deferReasoningUntilFinalize: Bool,
        streamedReasoningIndices: inout Set<Int>,
        emittedResponseEntryID: inout String?,
        committedOutput: OpenAICommittedOutputFlag,
        channel: LanguageModelExecutorGenerationChannel
    ) async throws {
        for emission in emissions {
            try Task.checkCancellation()
            switch emission {
            case .reasoningDelta(let outputIndex, let delta):
                if deferReasoningUntilFinalize {
                    continue
                }
                let reasoningEntryID = "\(roundPrefix)_reasoning_\(outputIndex)"
                streamedReasoningIndices.insert(outputIndex)
                committedOutput.markCommitted()
                await channel.send(
                    .reasoning(
                        entryID: reasoningEntryID,
                        action: .appendText(delta, tokenCount: 1)
                    )
                )
            case .textDelta(let entryID, let delta):
                if !suppressDirectTextStream {
                    let scopedID = "\(roundPrefix)_\(entryID)"
                    emittedResponseEntryID = scopedID
                    committedOutput.markCommitted()
                    await channel.send(
                        .response(
                            entryID: scopedID,
                            action: .appendText(delta, tokenCount: 1)
                        )
                    )
                }
            }
        }
    }

    private nonisolated(nonsending) func finalizeAccumulator(
        _ acc: OpenAIResponsesSSEAccumulator,
        isStreaming: Bool,
        roundPrefix: String,
        origin: String,
        request: LanguageModelExecutorGenerationRequest,
        structuredTier: OpenAIStructuredOutputTier?,
        streamedReasoningIndices: Set<Int>,
        emittedResponseEntryID: String?,
        committedOutput: OpenAICommittedOutputFlag,
        channel: LanguageModelExecutorGenerationChannel
    ) async throws -> OpenAIAttemptOutcome {
        try Task.checkCancellation()

        if let failedError = acc.failedError {
            if !committedOutput.isCommitted && failedError.isRetryable {
                throw WireRetryableError(classification: failedError)
            }
            return .terminalError(failedError.toFoundationModelsError())
        }

        // Premature EOF check: Responses SSE MUST terminate with `response.completed` or `response.incomplete`.
        if isStreaming && !acc.seenCompleted && acc.incompleteReason == nil {
            let detail = acc.seenDoneSentinel
                ? "Responses stream ended after [DONE] without response.completed or response.incomplete."
                : "Responses stream ended unexpectedly before response.completed."
            return .terminalError(RemoteModelError.streamInterrupted(message: detail))
        }

        let observedUsage = RemoteTokenUsage(
            inputTokens: acc.usage.inputTokens,
            outputTokens: acc.usage.outputTokens,
            cachedInputTokens: acc.usage.cachedInputTokens,
            reasoningTokens: acc.usage.reasoningTokens
        )
        if !observedUsage.isZero {
            tokenUsageObserver?(observedUsage)
        }
        let usageInput = LanguageModelExecutorGenerationChannel.Usage.Input(
            totalTokenCount: acc.usage.inputTokens,
            cachedTokenCount: acc.usage.cachedInputTokens
        )
        let usageOutput = LanguageModelExecutorGenerationChannel.Usage.Output(
            totalTokenCount: acc.usage.outputTokens,
            reasoningTokenCount: acc.usage.reasoningTokens
        )

        let functionCalls = acc.extractFunctionCalls()

        // Validate ALL tool calls BEFORE committing reasoning or tool events so L2 retry works cleanly!
        if !functionCalls.isEmpty {
            for call in functionCalls {
                guard !call.callID.isEmpty,
                      !call.name.isEmpty,
                      !call.hasConflictingDoneArguments,
                      OpenAIWireFormatting.isValidJSONObjectString(call.arguments),
                      (try? GeneratedContent(json: call.arguments)) != nil
                else {
                    let conflictNote = call.hasConflictingDoneArguments ? " (conflicting done arguments)" : ""
                    let reason = "Responses tool call '\(call.name)' (call_id='\(call.callID)') has invalid JSON arguments\(conflictNote)."
                    if isStreaming {
                        return .corruptedStreamingToolCall(OpenAICorruptedStreamingToolCallError(reason: reason))
                    } else {
                        return .terminalError(RemoteModelError.incompatibleEndpoint(statusCode: 200, message: reason))
                    }
                }
            }
        }

        // Emit reasoning items (including pure-encrypted reasoning items with empty summary text!).
        let reasoningItems = acc.extractReasoningItems()
        var lastReasoningEntryID: String?
        for item in reasoningItems {
            let reasoningEntryID = "\(roundPrefix)_reasoning_\(item.outputIndex)"
            lastReasoningEntryID = reasoningEntryID
            if !streamedReasoningIndices.contains(item.outputIndex) && !item.visibleText.isEmpty {
                committedOutput.markCommitted()
                await channel.send(
                    .reasoning(
                        entryID: reasoningEntryID,
                        action: .appendText(item.visibleText, tokenCount: 1)
                    )
                )
            }
            if let enc = item.encryptedContent, !enc.isEmpty {
                committedOutput.markCommitted()
                await channel.send(
                    .reasoning(
                        entryID: reasoningEntryID,
                        action: .updateSignature(Data(enc.utf8), tokenCount: 0)
                    )
                )
            }
            var meta: [String: any ConvertibleToGeneratedContent] = [
                OpenAIReplayMetadata.origin: origin,
                OpenAIReplayMetadata.wireKind: "responses_reasoning",
                OpenAIReplayMetadata.outputOrder: item.outputIndex,
            ]
            if let enc = item.encryptedContent, !enc.isEmpty {
                meta[OpenAIReplayMetadata.encryptedContent] = enc
            }
            if let verbatim = item.verbatimJSON, !verbatim.isEmpty {
                meta[OpenAIReplayMetadata.itemJSON] = verbatim
            }
            committedOutput.markCommitted()
            await channel.send(
                .reasoning(
                    entryID: reasoningEntryID,
                    action: .updateMetadata(meta)
                )
            )
        }

        // Tool-call round
        if !functionCalls.isEmpty {
            let toolCallsEntryID = "\(roundPrefix)_tool_calls"
            for call in functionCalls {
                committedOutput.markCommitted()
                await channel.send(
                    .toolCalls(
                        entryID: toolCallsEntryID,
                        action: .toolCall(
                            id: call.callID,
                            name: call.name,
                            action: .appendArguments(call.arguments, tokenCount: 1)
                        )
                    )
                )
                var meta: [String: any ConvertibleToGeneratedContent] = [
                    OpenAIReplayMetadata.origin: origin,
                    OpenAIReplayMetadata.wireKind: "responses_function_call",
                    OpenAIReplayMetadata.rawArguments: call.arguments,
                    OpenAIReplayMetadata.outputOrder: call.outputIndex,
                ]
                if let verbatim = call.verbatimJSON, !verbatim.isEmpty {
                    meta[OpenAIReplayMetadata.itemJSON] = verbatim
                }
                await channel.send(
                    .toolCalls(
                        entryID: toolCallsEntryID,
                        action: .toolCall(
                            id: call.callID,
                            name: call.name,
                            action: .updateMetadata(meta)
                        )
                    )
                )
            }
            await channel.send(
                .toolCalls(
                    entryID: toolCallsEntryID,
                    action: .updateUsage(input: usageInput, output: usageOutput)
                )
            )
            return .completed
        }

        // Refusal & incomplete checks
        let refusals = acc.extractRefusals()
        let rawText = acc.extractPreferredMessageText()
        let trimmedText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)

        if !refusals.isEmpty && trimmedText.isEmpty {
            let joined = refusals.joined(separator: " ")
            return .terminalError(LanguageModelError.refusal(
                .init(explanation: joined, debugDescription: "Responses model refused: \(joined)")
            ))
        }

        if let reason = acc.incompleteReason {
            if reason == "content_filter" && trimmedText.isEmpty {
                return .terminalError(LanguageModelError.guardrailViolation(
                    .init(debugDescription: "Responses output blocked by content_filter.")
                ))
            }
            if request.schema != nil {
                return .terminalError(GeneratedContent.ParsingError(
                    rawContent: rawText,
                    debugDescription: "Structured Responses output was incomplete (reason: \(reason))."
                ))
            }
            if trimmedText.isEmpty && emittedResponseEntryID == nil {
                return .terminalError(RemoteModelError.streamInterrupted(
                    message: "Responses output incomplete without text (reason: \(reason))."
                ))
            }
        }

        var responseEntryID = emittedResponseEntryID

        // Structured output validation (`GuideViolations.check` + Tier 3 fence stripping)
        if let schema = request.schema {
            let finalJSON: String
            if structuredTier == .jsonObject {
                finalJSON = OpenAIWireFormatting.stripMarkdownCodeFence(rawText)
            } else {
                finalJSON = trimmedText
            }
            guard !finalJSON.isEmpty else {
                return .terminalError(GeneratedContent.ParsingError(
                    rawContent: rawText,
                    debugDescription: "Structured Responses output was empty."
                ))
            }
            do {
                try GenerationSchemaBridge.validate(jsonString: finalJSON, against: schema)
            } catch {
                return .terminalError(error)
            }

            if responseEntryID == nil {
                let fallbackID = "\(roundPrefix)_resp_msg_0"
                responseEntryID = fallbackID
                committedOutput.markCommitted()
                await channel.send(
                    .response(
                        entryID: fallbackID,
                        action: .appendText(finalJSON, tokenCount: max(1, acc.usage.outputTokens))
                    )
                )
            } else if finalJSON != rawText {
                await channel.send(
                    .response(
                        entryID: responseEntryID,
                        action: .replaceTextSegment(finalJSON, tokenCount: max(1, acc.usage.outputTokens))
                    )
                )
            }
        } else if responseEntryID == nil && !rawText.isEmpty {
            let fallbackID = "\(roundPrefix)_resp_msg_0"
            responseEntryID = fallbackID
            committedOutput.markCommitted()
            await channel.send(
                .response(
                    entryID: fallbackID,
                    action: .appendText(rawText, tokenCount: max(1, acc.usage.outputTokens))
                )
            )
        }

        // Persist message replay metadata (including held commentary items captured during structured generation).
        if let finalResponseID = responseEntryID {
            var meta: [String: any ConvertibleToGeneratedContent] = [
                OpenAIReplayMetadata.origin: origin,
                OpenAIReplayMetadata.wireKind: "responses_message",
            ]
            if let lastVisible = acc.extractVisibleMessages().last {
                meta[OpenAIReplayMetadata.outputOrder] = lastVisible.outputIndex
                if let phase = lastVisible.phase, !phase.isEmpty {
                    meta[OpenAIReplayMetadata.phase] = phase
                }
                if let verbatim = lastVisible.verbatimJSON, !verbatim.isEmpty {
                    meta[OpenAIReplayMetadata.itemJSON] = verbatim
                }
            }
            let heldCommentary = acc.extractHeldCommentaryItems()
            if !heldCommentary.isEmpty {
                let commentaryJSONArray: [JSONValue] = heldCommentary.compactMap { item in
                    if let verbatim = item.verbatimJSON, let parsed = try? JSONObject.parse(verbatim) {
                        return .object(parsed)
                    }
                    guard !item.text.isEmpty else { return nil }
                    var fallback = JSONObject()
                    fallback["type"] = .string("message")
                    fallback["role"] = .string("assistant")
                    if let phase = item.phase {
                        fallback["phase"] = .string(phase)
                    }
                    fallback["content"] = .array([
                        .object(["type": .string("output_text"), "text": .string(item.text)]),
                    ])
                    return .object(fallback)
                }
                if !commentaryJSONArray.isEmpty {
                    meta[OpenAIReplayMetadata.heldCommentaryJSON] = JSONValue.array(commentaryJSONArray).encodedString()
                }
            }
            await channel.send(.response(entryID: finalResponseID, action: .updateMetadata(meta)))
            await channel.send(.response(entryID: finalResponseID, action: .updateUsage(input: usageInput, output: usageOutput)))
        } else if let lastReasoningEntryID {
            await channel.send(.reasoning(entryID: lastReasoningEntryID, action: .updateUsage(input: usageInput, output: usageOutput)))
        }

        return .completed
    }
}

extension OpenAIResponsesModel: OpenAIExecutableModel {}
