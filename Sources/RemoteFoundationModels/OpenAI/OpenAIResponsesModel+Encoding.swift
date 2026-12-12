package import Foundation
package import FoundationModels
package import RemoteFoundationModelsWire

extension OpenAIResponsesModel {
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

        let encoded = try encodeInputAndInstructions(
            from: request.transcript,
            origin: origin,
            caps: caps,
            structuredTier: structuredTier,
            schema: request.schema
        )

        var body = JSONObject()
        body["model"] = .string(configuration.modelID)

        // Stateless default (`ServerStoragePolicy.notStored`): explicit `store: false`,
        // NEVER emits `previous_response_id` or `conversation`.
        switch options.storagePolicy {
        case .notStored:
            body["store"] = .bool(false)
        case .stored:
            body["store"] = .bool(true)
        case .providerDefault:
            break
        }

        var sentIncludeEncryptedReasoning = false
        if options.storagePolicy == .notStored
            && options.includesEncryptedReasoning
            && !caps.omitsEncryptedReasoningInclude
        {
            body["include"] = .array([.string("reasoning.encrypted_content")])
            sentIncludeEncryptedReasoning = true
        }

        if let instructions = encoded.instructions, !instructions.isEmpty {
            body["instructions"] = .string(instructions)
        }
        body["input"] = .array(encoded.input)
        body["stream"] = .bool(useStreaming)

        if let maxTokens = request.generationOptions.maximumResponseTokens {
            body["max_output_tokens"] = .integer(Int64(maxTokens))
        }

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
        if case .randomProbabilityThreshold(let topP, _) = request.generationOptions.samplingMode?.kind {
            body["top_p"] = .double(topP)
        }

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
                body["reasoning"] = .object(["effort": .string(effort)])
            }
        }

        var sentStrictTools = false
        var sentParallelToolCalls = false
        var sentNonAutoToolChoice = false

        if sendTools {
            let useStrict = caps.toolCalling == .nativeStrict
            var wireTools: [JSONValue] = []
            for tool in request.enabledToolDefinitions {
                let paramsObj = try GenerationSchemaBridge.normalizedJSONObject(tool.parameters)
                var toolObj = JSONObject()
                toolObj["type"] = .string("function")
                toolObj["name"] = .string(tool.name)
                toolObj["description"] = .string(tool.description)
                toolObj["parameters"] = .object(paramsObj)
                // CRITICAL: OpenAI Responses defaults omitted `strict` to `true`, so explicitly pass `false`
                // when operating in non-strict mode!
                toolObj["strict"] = .bool(useStrict)
                if useStrict {
                    sentStrictTools = true
                }
                wireTools.append(.object(toolObj))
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
        }

        if let schema = request.schema, let tier = structuredTier {
            switch tier {
            case .strictSchema:
                let normalized = try GenerationSchemaBridge.normalizedJSONObject(schema)
                body["text"] = .object([
                    "format": .object([
                        "type": .string("json_schema"),
                        "name": .string(OpenAIWireFormatting.sanitizeSchemaName(schema.name)),
                        "strict": .bool(true),
                        "schema": .object(normalized),
                    ]),
                ])
            case .portableSchema:
                let portable = try GenerationSchemaBridge.portableJSONObject(schema)
                body["text"] = .object([
                    "format": .object([
                        "type": .string("json_schema"),
                        "name": .string(OpenAIWireFormatting.sanitizeSchemaName(schema.name)),
                        "strict": .bool(true),
                        "schema": .object(portable),
                    ]),
                ])
            case .jsonObject:
                body["text"] = .object([
                    "format": .object([
                        "type": .string("json_object"),
                    ]),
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
            isChatCompletions: false,
            streaming: useStreaming,
            tools: sendTools,
            strictTools: sentStrictTools,
            parallelToolCalls: sentParallelToolCalls,
            nonAutoToolChoice: sentNonAutoToolChoice,
            streamOptions: false,
            includeEncryptedReasoning: sentIncludeEncryptedReasoning,
            toolStream: false,
            temperature: sentTemperature,
            maxCompletionTokens: false,
            replayItemIDs: encoded.sentReplayItemIDs,
            structuredTier: structuredTier,
            allowsJSONObjectFallback: options.allowsJSONObjectFallback
        )

        return OpenAIBuiltRequest(
            httpRequest: httpRequest,
            features: features,
            hasImageAttachments: encoded.hasImages
        )
    }

    // MARK: - Transcript Encoding & Ordered Replay

    private struct EncodedInput {
        var instructions: String?
        var input: [JSONValue]
        var hasImages: Bool
        var sentReplayItemIDs: Bool
    }

    private struct OrderedOutputRecord {
        var sequenceIndex: Int
        var wireOrder: Int
        var item: JSONObject
        var isReasoning: Bool
    }

    private func encodeInputAndInstructions(
        from transcript: Transcript,
        origin: String,
        caps: OpenAICompatibilityCapabilities,
        structuredTier: OpenAIStructuredOutputTier?,
        schema: GenerationSchema?
    ) throws -> EncodedInput {
        let options = configuration.options
        let pairing = ToolPairing(transcript: transcript)
        let lastPromptIdx = OpenAITranscriptHelpers.lastPromptIndex(in: transcript)

        var instructionParts: [String] = []
        var inputItems: [JSONValue] = []
        var hasImages = false
        var sentReplayItemIDs = false
        var pendingAssistantRecords: [OrderedOutputRecord] = []

        func flushAssistantGroup() {
            guard !pendingAssistantRecords.isEmpty else { return }
            let sorted = pendingAssistantRecords.sorted { lhs, rhs in
                if lhs.wireOrder != rhs.wireOrder {
                    return lhs.wireOrder < rhs.wireOrder
                }
                return lhs.sequenceIndex < rhs.sequenceIndex
            }
            // Strip any trailing dangling `reasoning` items with no following output message or function call.
            var trimmed = sorted
            while let last = trimmed.last, last.isReasoning {
                trimmed.removeLast()
            }
            for record in trimmed {
                var item = record.item
                if caps.stripsReplayItemIDs {
                    item.removeValue(forKey: "id")
                } else if item["id"] != nil {
                    sentReplayItemIDs = true
                }
                inputItems.append(.object(item))
            }
            pendingAssistantRecords.removeAll(keepingCapacity: true)
        }

        for (index, entry) in transcript.enumerated() {
            switch entry {
            case .instructions(let instructions):
                flushAssistantGroup()
                try TranscriptImageBridge.validateNoAttachments(in: instructions.segments, sourceEntry: entry)
                let text = OpenAITranscriptHelpers.plainText(from: instructions.segments)
                if !text.isEmpty {
                    instructionParts.append(text)
                }

            case .prompt(let prompt):
                flushAssistantGroup()
                let (contentParts, promptHasImages) = try encodeUserContentParts(
                    segments: prompt.segments,
                    sourceEntry: entry
                )
                if promptHasImages {
                    hasImages = true
                }
                inputItems.append(.object([
                    "type": .string("message"),
                    "role": .string("user"),
                    "content": .array(contentParts),
                ]))

            case .reasoning(let reasoning):
                guard OpenAITranscriptHelpers.shouldIncludeReasoning(
                    at: index,
                    lastPromptIndex: lastPromptIdx,
                    replaysPriorTurnReasoning: options.replaysPriorTurnReasoning
                ) else {
                    continue
                }
                // Strict `canonicalOrigin` isolation: never replay foreign reasoning items.
                guard OpenAIReplayMetadata.matchesOrigin(reasoning.metadata, expectedOrigin: origin) else {
                    continue
                }

                let encrypted = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.encryptedContent, in: reasoning.metadata)
                    ?? reasoning.signature.flatMap { String(data: $0, encoding: .utf8) }

                // Under `store: false` (.notStored), drop any reasoning item lacking non-empty `encrypted_content`.
                if options.storagePolicy == .notStored {
                    guard let encrypted, !encrypted.isEmpty else {
                        continue
                    }
                }

                var itemObj: JSONObject
                if let verbatim = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.itemJSON, in: reasoning.metadata),
                   let parsed = try? JSONObject.parse(verbatim)
                {
                    itemObj = parsed
                } else {
                    itemObj = JSONObject()
                    itemObj["type"] = .string("reasoning")
                    let text = OpenAITranscriptHelpers.plainText(from: reasoning.segments)
                    if !text.isEmpty {
                        itemObj["summary"] = .array([
                            .object(["type": .string("summary_text"), "text": .string(text)]),
                        ])
                    } else {
                        itemObj["summary"] = .array([])
                    }
                    if let encrypted, !encrypted.isEmpty {
                        itemObj["encrypted_content"] = .string(encrypted)
                    }
                }

                let wireOrder = OpenAIReplayMetadata.int(for: OpenAIReplayMetadata.outputOrder, in: reasoning.metadata) ?? index
                pendingAssistantRecords.append(OrderedOutputRecord(
                    sequenceIndex: pendingAssistantRecords.count,
                    wireOrder: wireOrder,
                    item: itemObj,
                    isReasoning: true
                ))

            case .response(let response):
                let sameOrigin = OpenAIReplayMetadata.matchesOrigin(response.metadata, expectedOrigin: origin)
                let baseOrder = OpenAIReplayMetadata.int(for: OpenAIReplayMetadata.outputOrder, in: response.metadata) ?? index

                // Replay held commentary items (e.g. suppressed during structured generation) before final message.
                if sameOrigin,
                   let heldJSON = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.heldCommentaryJSON, in: response.metadata),
                   let parsed = try? JSONValue.parse(heldJSON),
                   case .array(let commentaryItems) = parsed
                {
                    for commentaryVal in commentaryItems {
                        if case .object(let commentaryObj) = commentaryVal {
                            pendingAssistantRecords.append(OrderedOutputRecord(
                                sequenceIndex: pendingAssistantRecords.count,
                                wireOrder: max(0, baseOrder - 1),
                                item: commentaryObj,
                                isReasoning: false
                            ))
                        }
                    }
                }

                let itemObj: JSONObject
                if sameOrigin,
                   let verbatim = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.itemJSON, in: response.metadata),
                   let parsed = try? JSONObject.parse(verbatim)
                {
                    itemObj = parsed
                } else {
                    let text = OpenAITranscriptHelpers.plainText(from: response.segments)
                    guard !text.isEmpty else { continue }
                    itemObj = [
                        "type": .string("message"),
                        "role": .string("assistant"),
                        "content": .array([
                            .object([
                                "type": .string("output_text"),
                                "text": .string(text),
                            ]),
                        ]),
                    ]
                }

                pendingAssistantRecords.append(OrderedOutputRecord(
                    sequenceIndex: pendingAssistantRecords.count,
                    wireOrder: baseOrder,
                    item: itemObj,
                    isReasoning: false
                ))

            case .toolCalls(let calls):
                for call in calls where pairing.isPaired(callID: call.id) {
                    let sameOrigin = OpenAIReplayMetadata.matchesOrigin(call.metadata, expectedOrigin: origin)
                    let itemObj: JSONObject
                    if sameOrigin,
                       let verbatim = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.itemJSON, in: call.metadata),
                       let parsed = try? JSONObject.parse(verbatim)
                    {
                        itemObj = parsed
                    } else {
                        let rawArgs = (sameOrigin
                            ? OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.rawArguments, in: call.metadata)
                            : nil) ?? call.arguments.jsonString
                        itemObj = [
                            "type": .string("function_call"),
                            "call_id": .string(call.id),
                            "name": .string(call.toolName),
                            "arguments": .string(rawArgs),
                        ]
                    }
                    let wireOrder = OpenAIReplayMetadata.int(for: OpenAIReplayMetadata.outputOrder, in: call.metadata) ?? index
                    pendingAssistantRecords.append(OrderedOutputRecord(
                        sequenceIndex: pendingAssistantRecords.count,
                        wireOrder: wireOrder,
                        item: itemObj,
                        isReasoning: false
                    ))
                }

            case .toolOutput(let output):
                flushAssistantGroup()
                guard pairing.isPaired(callID: output.id) else { continue }
                let (outputValue, outputHasImages) = try encodeToolOutput(
                    segments: output.segments,
                    sourceEntry: entry
                )
                if outputHasImages {
                    hasImages = true
                }
                inputItems.append(.object([
                    "type": .string("function_call_output"),
                    "call_id": .string(output.id),
                    "output": outputValue,
                ]))

            #if canImport(FoundationModels, _version: 2.1.14)
            case .data:
                break
            #endif

            @unknown default:
                break
            }
        }

        flushAssistantGroup()

        if structuredTier == .jsonObject, let schema {
            let portable = try GenerationSchemaBridge.portableJSONObject(schema)
            instructionParts.append("Respond with a single valid JSON object matching this schema:\n\(portable.encodedString())")
        }

        let joinedInstructions = instructionParts.isEmpty ? nil : instructionParts.joined(separator: "\n\n")
        return EncodedInput(
            instructions: joinedInstructions,
            input: inputItems,
            hasImages: hasImages,
            sentReplayItemIDs: sentReplayItemIDs
        )
    }

    private func encodeUserContentParts(
        segments: [Transcript.Segment],
        sourceEntry: Transcript.Entry
    ) throws -> ([JSONValue], Bool) {
        let encoding = configuration.options.imageEncoding
        var parts: [JSONValue] = []
        var hasImages = false

        for segment in segments {
            switch segment {
            case .text(let textSeg):
                if !textSeg.content.isEmpty {
                    parts.append(.object([
                        "type": .string("input_text"),
                        "text": .string(textSeg.content),
                    ]))
                }
            case .structure(let structSeg):
                let json = structSeg.content.jsonString
                if !json.isEmpty {
                    parts.append(.object([
                        "type": .string("input_text"),
                        "text": .string(json),
                    ]))
                }
            case .attachment(let attachmentSeg):
                let bridged = try TranscriptImageBridge.encode(
                    attachmentSegment: attachmentSeg,
                    encoding: encoding,
                    sourceEntry: sourceEntry
                )
                hasImages = true
                if let label = bridged.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                    parts.append(.object([
                        "type": .string("input_text"),
                        "text": .string(label),
                    ]))
                }
                parts.append(.object([
                    "type": .string("input_image"),
                    "image_url": .string(bridged.image.dataURI),
                ]))
            @unknown default:
                break
            }
        }

        if parts.isEmpty {
            parts.append(.object(["type": .string("input_text"), "text": .string("")]))
        }
        return (parts, hasImages)
    }

    private func encodeToolOutput(
        segments: [Transcript.Segment],
        sourceEntry: Transcript.Entry
    ) throws -> (JSONValue, Bool) {
        let hasAttachment = segments.contains { seg in
            if case .attachment = seg { return true }
            return false
        }
        if !hasAttachment {
            return (.string(OpenAITranscriptHelpers.plainText(from: segments)), false)
        }
        let (parts, hasImages) = try encodeUserContentParts(segments: segments, sourceEntry: sourceEntry)
        return (.array(parts), hasImages)
    }
}
