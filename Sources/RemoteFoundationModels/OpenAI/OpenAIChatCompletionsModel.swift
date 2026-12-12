public import Foundation
public import FoundationModels
public import RemoteFoundationModelsWire
public import UniformTypeIdentifiers

/// Remote `LanguageModel` targeting the OpenAI Chat Completions wire protocol (`POST .../chat/completions`).
public struct OpenAIChatCompletionsModel: LanguageModel, Sendable {
    public struct Executor: LanguageModelExecutor, Sendable {
        /// Pure-value `Hashable & Sendable` executor configuration (strictly keyless and closure-free).
        public struct Configuration: Hashable, Sendable {
            public var baseURL: URL
            public var modelID: String
            public var options: OpenAIChatCompletionsOptions

            public init(
                baseURL: URL,
                modelID: String,
                options: OpenAIChatCompletionsOptions = .default
            ) {
                self.baseURL = baseURL
                self.modelID = modelID
                self.options = options
            }
        }

        public typealias Model = OpenAIChatCompletionsModel

        public let configuration: Configuration

        public init(configuration: Configuration) throws {
            try OpenAIEndpointURL.validate(baseURL: configuration.baseURL, modelID: configuration.modelID)
            self.configuration = configuration
        }

        public nonisolated(nonsending) func respond(
            to request: LanguageModelExecutorGenerationRequest,
            model: OpenAIChatCompletionsModel,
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
        options: OpenAIChatCompletionsOptions = .default,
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
    package var protocolEndpoint: OpenAIEndpointURL.ProtocolEndpoint { .chatCompletions }
    package var roundPrefixTag: String { "c" }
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
        var acc = OpenAIChatSSEAccumulator(extractsTaggedReasoning: configuration.options.extractsTaggedReasoning)
        let reasoningEntryID = "\(roundPrefix)_reasoning"
        let responseEntryID = "\(roundPrefix)_response"
        let suppressDirectStream = (structuredTier == .jsonObject)
        let adaptiveBuffersToolRound = (
            configuration.options.compatibilityPolicy == .adaptive
                && !request.enabledToolDefinitions.isEmpty
                && request.generationOptions.toolCallingMode != .disallowed
        )
        var deferredReasoningChunks: [String] = []
        var emittedReasoningText = false
        var emittedResponseText = false

        do {
            for try await chunk in streamResponse.chunks {
                try Task.checkCancellation()
                for event in parser.feed(chunk) {
                    let emissions = acc.process(event: event)
                    try await dispatchEmissions(
                        emissions,
                        reasoningEntryID: reasoningEntryID,
                        responseEntryID: responseEntryID,
                        suppressDirectTextStream: suppressDirectStream,
                        deferReasoningUntilVisibleText: adaptiveBuffersToolRound,
                        deferredReasoningChunks: &deferredReasoningChunks,
                        emittedReasoningText: &emittedReasoningText,
                        emittedResponseText: &emittedResponseText,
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

        // Mandatory post-loop cancellation check before emitting trailing/final events.
        try Task.checkCancellation()

        if let trailing = parser.finish() {
            let emissions = acc.process(event: trailing)
            try await dispatchEmissions(
                emissions,
                reasoningEntryID: reasoningEntryID,
                responseEntryID: responseEntryID,
                suppressDirectTextStream: suppressDirectStream,
                deferReasoningUntilVisibleText: adaptiveBuffersToolRound,
                deferredReasoningChunks: &deferredReasoningChunks,
                emittedReasoningText: &emittedReasoningText,
                emittedResponseText: &emittedResponseText,
                committedOutput: committedOutput,
                channel: channel
            )
        }

        let tailEmissions = acc.finish()
        try await dispatchEmissions(
            tailEmissions,
            reasoningEntryID: reasoningEntryID,
            responseEntryID: responseEntryID,
            suppressDirectTextStream: suppressDirectStream,
            deferReasoningUntilVisibleText: adaptiveBuffersToolRound,
            deferredReasoningChunks: &deferredReasoningChunks,
            emittedReasoningText: &emittedReasoningText,
            emittedResponseText: &emittedResponseText,
            committedOutput: committedOutput,
            channel: channel
        )

        return try await finalizeAccumulator(
            acc,
            isStreaming: true,
            roundPrefix: roundPrefix,
            reasoningEntryID: reasoningEntryID,
            responseEntryID: responseEntryID,
            origin: origin,
            request: request,
            structuredTier: structuredTier,
            deferredReasoningChunks: deferredReasoningChunks,
            emittedReasoningText: emittedReasoningText,
            emittedResponseText: emittedResponseText,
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
                message: "Expected JSON object in Chat Completions response: \(error.localizedDescription)"
            ))
        }

        var acc = OpenAIChatSSEAccumulator(extractsTaggedReasoning: configuration.options.extractsTaggedReasoning)
        let emissions = acc.ingestNonStreamingJSON(root)
        let reasoningEntryID = "\(roundPrefix)_reasoning"
        let responseEntryID = "\(roundPrefix)_response"
        let suppressDirectStream = (structuredTier == .jsonObject)
        var deferredReasoningChunks: [String] = []
        var emittedReasoningText = false
        var emittedResponseText = false

        try await dispatchEmissions(
            emissions,
            reasoningEntryID: reasoningEntryID,
            responseEntryID: responseEntryID,
            suppressDirectTextStream: suppressDirectStream,
            deferReasoningUntilVisibleText: false,
            deferredReasoningChunks: &deferredReasoningChunks,
            emittedReasoningText: &emittedReasoningText,
            emittedResponseText: &emittedResponseText,
            committedOutput: committedOutput,
            channel: channel
        )

        return try await finalizeAccumulator(
            acc,
            isStreaming: false,
            roundPrefix: roundPrefix,
            reasoningEntryID: reasoningEntryID,
            responseEntryID: responseEntryID,
            origin: origin,
            request: request,
            structuredTier: structuredTier,
            deferredReasoningChunks: deferredReasoningChunks,
            emittedReasoningText: emittedReasoningText,
            emittedResponseText: emittedResponseText,
            committedOutput: committedOutput,
            channel: channel
        )
    }

    private nonisolated(nonsending) func dispatchEmissions(
        _ emissions: [OpenAIChatSSEAccumulator.Emission],
        reasoningEntryID: String,
        responseEntryID: String,
        suppressDirectTextStream: Bool,
        deferReasoningUntilVisibleText: Bool,
        deferredReasoningChunks: inout [String],
        emittedReasoningText: inout Bool,
        emittedResponseText: inout Bool,
        committedOutput: OpenAICommittedOutputFlag,
        channel: LanguageModelExecutorGenerationChannel
    ) async throws {
        for emission in emissions {
            try Task.checkCancellation()
            switch emission {
            case .reasoningDelta(let delta):
                if deferReasoningUntilVisibleText && !emittedResponseText {
                    deferredReasoningChunks.append(delta)
                } else {
                    emittedReasoningText = true
                    committedOutput.markCommitted()
                    await channel.send(
                        .reasoning(
                            entryID: reasoningEntryID,
                            action: .appendText(delta, tokenCount: 1)
                        )
                    )
                }
            case .textDelta(let delta):
                if !suppressDirectTextStream {
                    if !deferredReasoningChunks.isEmpty {
                        let buffered = deferredReasoningChunks.joined()
                        deferredReasoningChunks.removeAll(keepingCapacity: false)
                        emittedReasoningText = true
                        committedOutput.markCommitted()
                        await channel.send(
                            .reasoning(
                                entryID: reasoningEntryID,
                                action: .appendText(buffered, tokenCount: 1)
                            )
                        )
                    }
                    emittedResponseText = true
                    committedOutput.markCommitted()
                    await channel.send(
                        .response(
                            entryID: responseEntryID,
                            action: .appendText(delta, tokenCount: 1)
                        )
                    )
                }
            }
        }
    }

    private nonisolated(nonsending) func finalizeAccumulator(
        _ acc: OpenAIChatSSEAccumulator,
        isStreaming: Bool,
        roundPrefix: String,
        reasoningEntryID: String,
        responseEntryID: String,
        origin: String,
        request: LanguageModelExecutorGenerationRequest,
        structuredTier: OpenAIStructuredOutputTier?,
        deferredReasoningChunks: [String],
        emittedReasoningText: Bool,
        emittedResponseText: Bool,
        committedOutput: OpenAICommittedOutputFlag,
        channel: LanguageModelExecutorGenerationChannel
    ) async throws -> OpenAIAttemptOutcome {
        try Task.checkCancellation()

        if let streamError = acc.streamError {
            if !committedOutput.isCommitted && streamError.isRetryable {
                throw WireRetryableError(classification: streamError)
            }
            return .terminalError(streamError.toFoundationModelsError())
        }

        // Premature EOF check for streaming responses: require `[DONE]` OR non-nil `finish_reason`.
        if isStreaming && !acc.seenDoneSentinel && acc.finishReason == nil {
            return .terminalError(RemoteModelError.streamInterrupted(
                message: "Chat Completions stream ended unexpectedly without [DONE] or finish_reason."
            ))
        }

        let usage = acc.usage ?? .zero
        if let rawUsage = acc.usage {
            let observedUsage = RemoteTokenUsage(
                inputTokens: rawUsage.inputTokens,
                outputTokens: rawUsage.outputTokens,
                cachedInputTokens: rawUsage.cachedInputTokens,
                reasoningTokens: rawUsage.reasoningTokens
            )
            if !observedUsage.isZero {
                tokenUsageObserver?(observedUsage)
            }
        }
        let usageInput = LanguageModelExecutorGenerationChannel.Usage.Input(
            totalTokenCount: usage.inputTokens,
            cachedTokenCount: usage.cachedInputTokens
        )
        let usageOutput = LanguageModelExecutorGenerationChannel.Usage.Output(
            totalTokenCount: usage.outputTokens,
            reasoningTokenCount: usage.reasoningTokens
        )

        // Validate ALL tool calls BEFORE committing any deferred reasoning or tool events
        // so `.adaptive` L2 non-streaming tool retry triggers cleanly with zero prior channel events!
        let toolCalls = acc.toolCallAssembler.finalize()
        if !toolCalls.isEmpty {
            for call in toolCalls {
                guard !call.name.isEmpty,
                      OpenAIWireFormatting.isValidJSONObjectString(call.arguments),
                      (try? GeneratedContent(json: call.arguments)) != nil
                else {
                    if isStreaming {
                        return .corruptedStreamingToolCall(OpenAICorruptedStreamingToolCallError(
                            reason: "Streamed Chat Completions tool call '\(call.name)' has invalid JSON object arguments."
                        ))
                    } else {
                        return .terminalError(RemoteModelError.incompatibleEndpoint(
                            statusCode: 200,
                            message: "Chat Completions tool call '\(call.name)' has invalid JSON object arguments."
                        ))
                    }
                }
            }
        }

        // Flush any deferred reasoning text now that tool validation succeeded.
        var didEmitReasoningText = emittedReasoningText
        if !deferredReasoningChunks.isEmpty {
            let buffered = deferredReasoningChunks.joined()
            if !buffered.isEmpty {
                didEmitReasoningText = true
                committedOutput.markCommitted()
                await channel.send(
                    .reasoning(
                        entryID: reasoningEntryID,
                        action: .appendText(buffered, tokenCount: 1)
                    )
                )
            }
        }

        // Persist reasoning replay metadata whenever any reasoning or signature arrived.
        let reasoningMeta = buildReasoningMetadata(from: acc, origin: origin)
        let hasReasoningMetadata = !reasoningMeta.isEmpty
        if didEmitReasoningText || hasReasoningMetadata {
            if let sig = acc.messageGoogleThoughtSignature, !sig.isEmpty {
                committedOutput.markCommitted()
                await channel.send(
                    .reasoning(
                        entryID: reasoningEntryID,
                        action: .updateSignature(Data(sig.utf8), tokenCount: 0)
                    )
                )
            }
            if hasReasoningMetadata {
                committedOutput.markCommitted()
                await channel.send(
                    .reasoning(
                        entryID: reasoningEntryID,
                        action: .updateMetadata(reasoningMeta)
                    )
                )
            }
        }

        // Tool calls take precedence whenever assembled (even if finish_reason == "stop").
        if !toolCalls.isEmpty {
            let toolCallsEntryID = "\(roundPrefix)_tool_calls"
            for call in toolCalls {
                committedOutput.markCommitted()
                await channel.send(
                    .toolCalls(
                        entryID: toolCallsEntryID,
                        action: .toolCall(
                            id: call.id,
                            name: call.name,
                            action: .appendArguments(call.arguments, tokenCount: 1)
                        )
                    )
                )
                var callMeta: [String: any ConvertibleToGeneratedContent] = [
                    OpenAIReplayMetadata.origin: origin,
                    OpenAIReplayMetadata.wireKind: "chat_tool_call",
                    OpenAIReplayMetadata.rawArguments: call.arguments,
                ]
                if let sig = call.googleThoughtSignature, !sig.isEmpty {
                    callMeta[OpenAIReplayMetadata.googleThoughtSignature] = sig
                }
                await channel.send(
                    .toolCalls(
                        entryID: toolCallsEntryID,
                        action: .toolCall(
                            id: call.id,
                            name: call.name,
                            action: .updateMetadata(callMeta)
                        )
                    )
                )
            }

            // Emit usage on `.toolCalls` (never `.response`) so no empty response entry is created.
            await channel.send(
                .toolCalls(
                    entryID: toolCallsEntryID,
                    action: .updateUsage(input: usageInput, output: usageOutput)
                )
            )
            return .completed
        }

        // Refusal & content filter handling
        let trimmedAnswer = acc.answerText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !acc.refusalText.isEmpty && trimmedAnswer.isEmpty {
            return .terminalError(LanguageModelError.refusal(
                .init(
                    explanation: acc.refusalText,
                    debugDescription: "Model refused to respond: \(acc.refusalText)"
                )
            ))
        }
        if acc.finishReason == "content_filter" && trimmedAnswer.isEmpty {
            return .terminalError(LanguageModelError.guardrailViolation(
                .init(debugDescription: "Chat Completions response blocked by content_filter.")
            ))
        }

        // Structured output validation (`GuideViolations.check` + Tier 3 fence stripping)
        if let schema = request.schema {
            let finalJSON: String
            if structuredTier == .jsonObject {
                finalJSON = OpenAIWireFormatting.stripMarkdownCodeFence(acc.answerText)
            } else {
                finalJSON = trimmedAnswer
            }

            guard !finalJSON.isEmpty else {
                return .terminalError(GeneratedContent.ParsingError(
                    rawContent: acc.answerText,
                    debugDescription: "Structured output response was empty."
                ))
            }

            do {
                try GenerationSchemaBridge.validate(jsonString: finalJSON, against: schema)
            } catch {
                return .terminalError(error)
            }

            if !emittedResponseText {
                committedOutput.markCommitted()
                await channel.send(
                    .response(
                        entryID: responseEntryID,
                        action: .appendText(finalJSON, tokenCount: max(1, usage.outputTokens))
                    )
                )
            } else if finalJSON != acc.answerText {
                await channel.send(
                    .response(
                        entryID: responseEntryID,
                        action: .replaceTextSegment(finalJSON, tokenCount: max(1, usage.outputTokens))
                    )
                )
            }
        } else if !emittedResponseText && !acc.answerText.isEmpty {
            committedOutput.markCommitted()
            await channel.send(
                .response(
                    entryID: responseEntryID,
                    action: .appendText(acc.answerText, tokenCount: max(1, usage.outputTokens))
                )
            )
        }

        if emittedResponseText || !acc.answerText.isEmpty || request.schema != nil {
            await channel.send(
                .response(
                    entryID: responseEntryID,
                    action: .updateUsage(input: usageInput, output: usageOutput)
                )
            )
        } else if didEmitReasoningText || hasReasoningMetadata {
            await channel.send(
                .reasoning(
                    entryID: reasoningEntryID,
                    action: .updateUsage(input: usageInput, output: usageOutput)
                )
            )
        }
        return .completed
    }

    private func buildReasoningMetadata(
        from acc: OpenAIChatSSEAccumulator,
        origin: String
    ) -> [String: any ConvertibleToGeneratedContent] {
        var meta: [String: any ConvertibleToGeneratedContent] = [:]
        if !acc.reasoningContentText.isEmpty {
            meta[OpenAIReplayMetadata.reasoningContent] = acc.reasoningContentText
            meta[OpenAIReplayMetadata.reasoningDialect] = OpenAIChatReasoningDialect.reasoningContent.rawValue
        }
        if !acc.genericReasoningText.isEmpty {
            meta[OpenAIReplayMetadata.reasoningText] = acc.genericReasoningText
            if meta[OpenAIReplayMetadata.reasoningDialect] == nil {
                meta[OpenAIReplayMetadata.reasoningDialect] = OpenAIChatReasoningDialect.reasoning.rawValue
            }
        }
        if !acc.reasoningDetailsMerger.isEmpty {
            let arrayJSON = JSONValue.array(acc.reasoningDetailsMerger.mergedArray()).encodedString()
            meta[OpenAIReplayMetadata.reasoningDetailsJSON] = arrayJSON
            if meta[OpenAIReplayMetadata.reasoningDialect] == nil {
                meta[OpenAIReplayMetadata.reasoningDialect] = OpenAIChatReasoningDialect.reasoning.rawValue
            }
        }
        if !acc.taggedVerbatimBlock.isEmpty {
            meta[OpenAIReplayMetadata.taggedReasoningVerbatim] = acc.taggedVerbatimBlock
        }
        if let sig = acc.messageGoogleThoughtSignature, !sig.isEmpty {
            meta[OpenAIReplayMetadata.googleThoughtSignature] = sig
            if meta[OpenAIReplayMetadata.reasoningDialect] == nil {
                meta[OpenAIReplayMetadata.reasoningDialect] = OpenAIChatReasoningDialect.googleThoughtSignature.rawValue
            }
        }
        if !meta.isEmpty {
            meta[OpenAIReplayMetadata.origin] = origin
            meta[OpenAIReplayMetadata.wireKind] = "chat_reasoning"
        }
        return meta
    }
}

extension OpenAIChatCompletionsModel: OpenAIExecutableModel {}
