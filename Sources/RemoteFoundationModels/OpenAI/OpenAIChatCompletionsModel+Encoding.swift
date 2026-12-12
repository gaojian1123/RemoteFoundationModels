package import Foundation
package import FoundationModels
package import RemoteFoundationModelsWire

extension OpenAIChatCompletionsModel {
    // MARK: - Request Builder

    package func buildRequest(
        endpointURL: URL,
        origin: String,
        authHeaders: ResolvedAuthenticationHeaders,
        caps: OpenAICompatibilityCapabilities,
        structuredTier: OpenAIStructuredOutputTier?,
        request: LanguageModelExecutorGenerationRequest
    ) throws -> OpenAIBuiltRequest {
        let options = configuration.options
        let hasTools = !request.enabledToolDefinitions.isEmpty
        let isDisallowedTools = request.generationOptions.toolCallingMode == .disallowed
        let sendTools = hasTools && !isDisallowedTools
        let useStreaming = !(sendTools && caps.toolStreaming == .nonStreamingTools)

        let (messages, hasImages) = try encodeMessages(
            from: request.transcript,
            origin: origin,
            structuredTier: structuredTier,
            schema: request.schema
        )

        var body = JSONObject()
        body["model"] = .string(configuration.modelID)
        body["messages"] = .array(messages)
        body["stream"] = .bool(useStreaming)

        var sentStreamOptions = false
        if useStreaming && caps.streamUsage == .includeUsage {
            body["stream_options"] = .object(["include_usage": .bool(true)])
            sentStreamOptions = true
        }

        // Token limit
        var sentMaxCompletionTokens = false
        if let maxTokens = request.generationOptions.maximumResponseTokens {
            if caps.usesLegacyMaxTokens {
                body["max_tokens"] = .integer(Int64(maxTokens))
            } else {
                body["max_completion_tokens"] = .integer(Int64(maxTokens))
                sentMaxCompletionTokens = true
            }
        }

        // Temperature & sampling
        var sentTemperature = false
        if !caps.omitsTemperature {
            if let temperature = request.generationOptions.temperature {
                body["temperature"] = .double(temperature)
                sentTemperature = true
            } else if case .greedy = request.generationOptions.samplingMode?.kind {
                body["temperature"] = .double(0)
                sentTemperature = true
            }
        }
        if let sampling = request.generationOptions.samplingMode {
            switch sampling.kind {
            case .greedy:
                break
            case .randomProbabilityThreshold(let topP, let seed):
                body["top_p"] = .double(topP)
                if let seed {
                    body["seed"] = .integer(Int64(min(seed, UInt64(Int64.max))))
                }
            case .randomTopK(_, let seed):
                if let seed {
                    body["seed"] = .integer(Int64(min(seed, UInt64(Int64.max))))
                }
            @unknown default:
                break
            }
        }

        // Reasoning effort
        if let level = request.contextOptions.reasoningLevel {
            let effort: String?
            switch level {
            case .light:
                effort = "low"
            case .moderate:
                effort = "medium"
            case .deep:
                effort = "high"
            case .custom(let raw):
                effort = raw
            @unknown default:
                effort = nil
            }
            if let effort, !effort.isEmpty {
                body["reasoning_effort"] = .string(effort)
            }
        }

        // Tools
        var sentStrictTools = false
        var sentParallelToolCalls = false
        var sentNonAutoToolChoice = false
        var sentToolStream = false

        if sendTools {
            let useStrict = caps.toolCalling == .nativeStrict
            var wireTools: [JSONValue] = []
            for tool in request.enabledToolDefinitions {
                let paramsObj = try GenerationSchemaBridge.normalizedJSONObject(tool.parameters)
                var fnObj = JSONObject()
                fnObj["name"] = .string(tool.name)
                fnObj["description"] = .string(tool.description)
                fnObj["parameters"] = .object(paramsObj)
                if useStrict {
                    fnObj["strict"] = .bool(true)
                    sentStrictTools = true
                }
                wireTools.append(.object([
                    "type": .string("function"),
                    "function": .object(fnObj),
                ]))
            }
            body["tools"] = .array(wireTools)

            switch request.generationOptions.toolCallingMode?.kind {
            case .required:
                if caps.avoidsNonAutoToolChoice {
                    body["tool_choice"] = .string("auto")
                } else {
                    body["tool_choice"] = .string("required")
                    sentNonAutoToolChoice = true
                }
            case .allowed, .none, .disallowed:
                body["tool_choice"] = .string("auto")
            @unknown default:
                body["tool_choice"] = .string("auto")
            }

            if let parallel = options.parallelToolCalls, caps.supportsParallelToolCalls {
                body["parallel_tool_calls"] = .bool(parallel)
                sentParallelToolCalls = true
            }

            if options.sendsToolStreamParameter && !caps.omitsToolStreamParameter && useStreaming {
                body["tool_stream"] = .bool(true)
                sentToolStream = true
            }
        }

        // Structured output
        if let schema = request.schema, let tier = structuredTier {
            switch tier {
            case .strictSchema:
                let normalized = try GenerationSchemaBridge.normalizedJSONObject(schema)
                body["response_format"] = .object([
                    "type": .string("json_schema"),
                    "json_schema": .object([
                        "name": .string(OpenAIWireFormatting.sanitizeSchemaName(schema.name)),
                        "strict": .bool(true),
                        "schema": .object(normalized),
                    ]),
                ])
            case .portableSchema:
                let portable = try GenerationSchemaBridge.portableJSONObject(schema)
                body["response_format"] = .object([
                    "type": .string("json_schema"),
                    "json_schema": .object([
                        "name": .string(OpenAIWireFormatting.sanitizeSchemaName(schema.name)),
                        "strict": .bool(true),
                        "schema": .object(portable),
                    ]),
                ])
            case .jsonObject:
                body["response_format"] = .object([
                    "type": .string("json_object"),
                ])
            }
        }

        var headers: [String: String] = [
            "Content-Type": "application/json",
            "Accept": useStreaming ? "text/event-stream" : "application/json",
        ]
        for (k, v) in options.extraHeaders {
            headers[k] = v
        }
        for (k, v) in authHeaders.headers {
            headers[k] = v
        }

        let httpRequest = HTTPRequest(
            method: "POST",
            url: endpointURL,
            headers: headers,
            body: body.encodedData(),
            timeout: options.requestTimeout,
            sseIdleTimeout: useStreaming ? options.sseIdleTimeout : nil,
            sensitiveHeaderNames: authHeaders.sensitiveHeaderNames
        )

        let features = OpenAISentRequestFeatures(
            isChatCompletions: true,
            streaming: useStreaming,
            tools: sendTools,
            strictTools: sentStrictTools,
            parallelToolCalls: sentParallelToolCalls,
            nonAutoToolChoice: sentNonAutoToolChoice,
            streamOptions: sentStreamOptions,
            includeEncryptedReasoning: false,
            toolStream: sentToolStream,
            temperature: sentTemperature,
            maxCompletionTokens: sentMaxCompletionTokens,
            replayItemIDs: false,
            structuredTier: structuredTier,
            allowsJSONObjectFallback: options.allowsJSONObjectFallback
        )

        return OpenAIBuiltRequest(
            httpRequest: httpRequest,
            features: features,
            hasImageAttachments: hasImages
        )
    }

    // MARK: - Transcript Encoding

    private struct PendingAssistantTurn {
        var textParts: [String] = []
        var toolCalls: [Transcript.ToolCall] = []
        var reasoningEntries: [Transcript.Reasoning] = []

        var isEmpty: Bool {
            textParts.isEmpty && toolCalls.isEmpty && reasoningEntries.isEmpty
        }
    }

    private func encodeMessages(
        from transcript: Transcript,
        origin: String,
        structuredTier: OpenAIStructuredOutputTier?,
        schema: GenerationSchema?
    ) throws -> (messages: [JSONValue], hasImages: Bool) {
        let options = configuration.options
        let pairing = ToolPairing(transcript: transcript)
        let lastPromptIdx = OpenAITranscriptHelpers.lastPromptIndex(in: transcript)

        var messages: [JSONValue] = []
        var hasImages = false
        var pendingAssistant = PendingAssistantTurn()

        func flushPendingAssistant() {
            guard !pendingAssistant.isEmpty else { return }
            if let msg = encodeAssistantTurn(pendingAssistant, origin: origin) {
                messages.append(.object(msg))
            }
            pendingAssistant = PendingAssistantTurn()
        }

        for (index, entry) in transcript.enumerated() {
            switch entry {
            case .instructions(let instructions):
                flushPendingAssistant()
                try TranscriptImageBridge.validateNoAttachments(in: instructions.segments, sourceEntry: entry)
                let text = OpenAITranscriptHelpers.plainText(from: instructions.segments)
                if !text.isEmpty {
                    messages.append(.object([
                        "role": .string("system"),
                        "content": .string(text),
                    ]))
                }

            case .prompt(let prompt):
                flushPendingAssistant()
                let (contentValue, promptHasImages) = try encodeContentParts(
                    segments: prompt.segments,
                    sourceEntry: entry
                )
                if promptHasImages {
                    hasImages = true
                }
                messages.append(.object([
                    "role": .string("user"),
                    "content": contentValue,
                ]))

            case .reasoning(let reasoning):
                if OpenAITranscriptHelpers.shouldIncludeReasoning(
                    at: index,
                    lastPromptIndex: lastPromptIdx,
                    replaysPriorTurnReasoning: options.replaysPriorTurnReasoning
                ) {
                    pendingAssistant.reasoningEntries.append(reasoning)
                }

            case .response(let response):
                let text = OpenAITranscriptHelpers.plainText(from: response.segments)
                if !text.isEmpty {
                    pendingAssistant.textParts.append(text)
                }

            case .toolCalls(let calls):
                let paired = calls.filter { pairing.isPaired(callID: $0.id) }
                pendingAssistant.toolCalls.append(contentsOf: paired)

            case .toolOutput(let output):
                flushPendingAssistant()
                guard pairing.isPaired(callID: output.id) else { continue }
                let (contentValue, outputHasImages) = try encodeContentParts(
                    segments: output.segments,
                    sourceEntry: entry
                )
                if outputHasImages {
                    hasImages = true
                }
                messages.append(.object([
                    "role": .string("tool"),
                    "tool_call_id": .string(output.id),
                    "content": contentValue,
                ]))

            #if canImport(FoundationModels, _version: 2.1.14)
            case .data:
                // Skip generated data entries on replay.
                break
            #endif

            @unknown default:
                break
            }
        }

        flushPendingAssistant()

        // Ensure OpenAI's `json_object` requirement ("messages must contain the word 'json'") is satisfied in Tier 3.
        if structuredTier == .jsonObject, let schema {
            let portable = try GenerationSchemaBridge.portableJSONObject(schema)
            let schemaInstruction = "Respond with a single valid JSON object matching this schema:\n\(portable.encodedString())"
            messages.insert(.object([
                "role": .string("system"),
                "content": .string(schemaInstruction),
            ]), at: 0)
        }

        return (messages, hasImages)
    }

    private func encodeContentParts(
        segments: [Transcript.Segment],
        sourceEntry: Transcript.Entry
    ) throws -> (JSONValue, Bool) {
        let encoding = configuration.options.imageEncoding
        var hasAttachments = false
        for segment in segments {
            if case .attachment = segment {
                hasAttachments = true
                break
            }
        }

        if !hasAttachments {
            return (.string(OpenAITranscriptHelpers.plainText(from: segments)), false)
        }

        var parts: [JSONValue] = []
        var encodedAnyImage = false

        for segment in segments {
            switch segment {
            case .text(let textSeg):
                if !textSeg.content.isEmpty {
                    parts.append(.object([
                        "type": .string("text"),
                        "text": .string(textSeg.content),
                    ]))
                }
            case .structure(let structSeg):
                let json = structSeg.content.jsonString
                if !json.isEmpty {
                    parts.append(.object([
                        "type": .string("text"),
                        "text": .string(json),
                    ]))
                }
            case .attachment(let attachmentSeg):
                let bridged = try TranscriptImageBridge.encode(
                    attachmentSegment: attachmentSeg,
                    encoding: encoding,
                    sourceEntry: sourceEntry
                )
                encodedAnyImage = true
                if let label = bridged.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                    parts.append(.object([
                        "type": .string("text"),
                        "text": .string(label),
                    ]))
                }
                parts.append(.object([
                    "type": .string("image_url"),
                    "image_url": .object([
                        "url": .string(bridged.image.dataURI),
                    ]),
                ]))
            @unknown default:
                break
            }
        }

        return (.array(parts), encodedAnyImage)
    }

    private func encodeAssistantTurn(
        _ turn: PendingAssistantTurn,
        origin: String
    ) -> JSONObject? {
        let dialect = configuration.options.reasoningDialect
        let joinedText = turn.textParts.joined(separator: "\n")

        // Filter reasoning entries strictly by `canonicalOrigin`.
        let matchingOriginReasoning = turn.reasoningEntries.filter { entry in
            OpenAIReplayMetadata.matchesOrigin(entry.metadata, expectedOrigin: origin)
        }

        var msg = JSONObject()
        msg["role"] = .string("assistant")

        // Aggregate same-origin reasoning fields.
        var reasoningContentParts: [String] = []
        var reasoningTextParts: [String] = []
        var reasoningDetailsValues: [JSONValue] = []
        var taggedVerbatimParts: [String] = []
        var messageThoughtSignature: String?
        var detectedDialect: OpenAIChatReasoningDialect?

        for entry in matchingOriginReasoning {
            if let rc = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.reasoningContent, in: entry.metadata) {
                reasoningContentParts.append(rc)
                detectedDialect = detectedDialect ?? .reasoningContent
            }
            if let rt = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.reasoningText, in: entry.metadata) {
                reasoningTextParts.append(rt)
                detectedDialect = detectedDialect ?? .reasoning
            }
            if let detailsJSON = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.reasoningDetailsJSON, in: entry.metadata),
               let parsed = try? JSONValue.parse(detailsJSON),
               case .array(let items) = parsed
            {
                reasoningDetailsValues.append(contentsOf: OpenRouterReasoningDetailsMerger.filteredForReplay(items))
                detectedDialect = detectedDialect ?? .reasoning
            }
            if let verbatim = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.taggedReasoningVerbatim, in: entry.metadata) {
                taggedVerbatimParts.append(verbatim)
            }
            if let sig = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.googleThoughtSignature, in: entry.metadata) {
                messageThoughtSignature = sig
                detectedDialect = detectedDialect ?? .googleThoughtSignature
            } else if let sigData = entry.signature,
                      let sigStr = String(data: sigData, encoding: .utf8),
                      !sigStr.isEmpty
            {
                messageThoughtSignature = sigStr
                detectedDialect = detectedDialect ?? .googleThoughtSignature
            }
        }

        let effectiveDialect: OpenAIChatReasoningDialect
        switch dialect {
        case .auto:
            effectiveDialect = detectedDialect ?? .notSent
        default:
            effectiveDialect = dialect
        }

        // Content (prepend verbatim `<think>` block when captured & replaying under `.auto`).
        let finalContent: String
        if dialect == .auto, !taggedVerbatimParts.isEmpty, effectiveDialect == .notSent {
            let prefix = taggedVerbatimParts.joined(separator: "\n")
            finalContent = joinedText.isEmpty ? prefix : "\(prefix)\n\(joinedText)"
        } else {
            finalContent = joinedText
        }

        if finalContent.isEmpty && !turn.toolCalls.isEmpty {
            msg["content"] = .null
        } else if !finalContent.isEmpty {
            msg["content"] = .string(finalContent)
        } else if matchingOriginReasoning.isEmpty {
            // Pure reasoning-only entry from another origin or empty turn — nothing to send.
            return nil
        } else {
            msg["content"] = .string("")
        }

        // Apply dialect-specific reasoning fields on assistant message.
        switch effectiveDialect {
        case .notSent, .auto:
            break
        case .reasoningContent:
            let combined = !reasoningContentParts.isEmpty
                ? reasoningContentParts.joined(separator: "\n")
                : reasoningTextParts.joined(separator: "\n")
            if !combined.isEmpty {
                msg["reasoning_content"] = .string(combined)
            }
        case .reasoning:
            let combined = !reasoningTextParts.isEmpty
                ? reasoningTextParts.joined(separator: "\n")
                : reasoningContentParts.joined(separator: "\n")
            if !combined.isEmpty {
                msg["reasoning"] = .string(combined)
            }
            if !reasoningDetailsValues.isEmpty {
                msg["reasoning_details"] = .array(reasoningDetailsValues)
            }
        case .googleThoughtSignature:
            if turn.toolCalls.isEmpty, let sig = messageThoughtSignature, !sig.isEmpty {
                msg["extra_content"] = .object([
                    "google": .object([
                        "thought_signature": .string(sig),
                    ]),
                ])
            }
        }

        // Encode tool calls (with Gemini OpenAI-compat `extra_content.google.thought_signature` handling).
        if !turn.toolCalls.isEmpty {
            var encodedCalls: [JSONValue] = []
            for (idx, call) in turn.toolCalls.enumerated() {
                let rawArgs: String
                if OpenAIReplayMetadata.matchesOrigin(call.metadata, expectedOrigin: origin),
                   let saved = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.rawArguments, in: call.metadata)
                {
                    rawArgs = saved
                } else {
                    rawArgs = call.arguments.jsonString
                }

                var callObj = JSONObject()
                callObj["id"] = .string(call.id)
                callObj["type"] = .string("function")
                callObj["function"] = .object([
                    "name": .string(call.toolName),
                    "arguments": .string(rawArgs),
                ])

                let callOriginMatches = OpenAIReplayMetadata.matchesOrigin(call.metadata, expectedOrigin: origin)
                let callSig = callOriginMatches
                    ? OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.googleThoughtSignature, in: call.metadata)
                    : nil

                if dialect == .googleThoughtSignature || (dialect == .auto && callSig != nil) {
                    if let sig = callSig ?? (idx == 0 ? messageThoughtSignature : nil), !sig.isEmpty {
                        callObj["extra_content"] = .object([
                            "google": .object([
                                "thought_signature": .string(sig),
                            ]),
                        ])
                    } else if dialect == .googleThoughtSignature && idx == 0 {
                        // Substitute validator bypass sentinel when replaying foreign-origin tool calls.
                        callObj["extra_content"] = .object([
                            "google": .object([
                                "thought_signature": .string("skip_thought_signature_validator"),
                            ]),
                        ])
                    }
                }

                encodedCalls.append(.object(callObj))
            }
            msg["tool_calls"] = .array(encodedCalls)
        }

        return msg
    }
}
