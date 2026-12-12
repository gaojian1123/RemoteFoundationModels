import Foundation
package import FoundationModels
package import RemoteFoundationModelsWire

package enum GeminiStepMetadata {
    package static let key = "gemini.steps"
}

/// Translates `LanguageModelExecutorGenerationRequest` and its `Transcript` into a deterministic
/// insertion-ordered Gemini Interactions API wire JSON body.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
package enum GeminiTranscriptEncoder {
    package struct EncodedRequest: Sendable {
        package var body: JSONObject
        package var hasImageAttachments: Bool
    }

    private struct SequencedStep {
        var turnGroup: Int
        var at: Int
        var fallbackOrder: Int
        var step: JSONObject
    }

    package static func encode(
        request: LanguageModelExecutorGenerationRequest,
        modelID: String,
        options: GeminiInteractionsOptions,
        expectedOrigin: String,
        usePortableSchema: Bool = false,
        continuationToken: String? = nil
    ) throws -> EncodedRequest {
        let pairing = ToolPairing(transcript: request.transcript)

        var instructionChunks: [String] = []
        var rawSteps: [JSONObject] = []
        var hasImageAttachments = false

        var pendingAssistantEntries: [Transcript.Entry] = []

        func flushAssistantRun() throws {
            guard !pendingAssistantEntries.isEmpty else { return }
            let steps = try encodeAssistantRun(
                pendingAssistantEntries,
                pairing: pairing,
                expectedOrigin: expectedOrigin
            )
            rawSteps.append(contentsOf: steps)
            pendingAssistantEntries.removeAll(keepingCapacity: true)
        }

        for entry in request.transcript {
            switch entry {
            case .instructions(let instructions):
                try TranscriptImageBridge.validateNoAttachments(
                    in: instructions.segments,
                    sourceEntry: entry
                )
                let text = plainText(from: instructions.segments)
                if !text.isEmpty {
                    instructionChunks.append(text)
                }

            case .prompt(let prompt):
                try flushAssistantRun()
                let encoded = try encodeContentBlocks(
                    from: prompt.segments,
                    options: options,
                    sourceEntry: entry
                )
                if encoded.hasImages {
                    hasImageAttachments = true
                }
                if !encoded.blocks.isEmpty {
                    rawSteps.append(JSONObject([
                        ("type", .string("user_input")),
                        ("content", .array(encoded.blocks)),
                    ]))
                }

            case .reasoning, .response, .toolCalls:
                pendingAssistantEntries.append(entry)

            case .toolOutput(let output):
                try flushAssistantRun()
                guard pairing.isPaired(callID: output.id) else {
                    continue
                }
                let encoded = try encodeContentBlocks(
                    from: output.segments,
                    options: options,
                    sourceEntry: entry
                )
                if encoded.hasImages {
                    hasImageAttachments = true
                }
                let resultBlocks: [JSONValue] = encoded.blocks.isEmpty
                    ? [.object(["type": .string("text"), "text": .string("")])]
                    : encoded.blocks
                rawSteps.append(JSONObject([
                    ("type", .string("function_result")),
                    ("call_id", .string(output.id)),
                    ("name", .string(output.toolName)),
                    ("result", .array(resultBlocks)),
                ]))

            #if canImport(FoundationModels, _version: 2.1.14)
            case .data:
                // Never replay generated DataEntry output blobs back as model input.
                continue
            #endif

            @unknown default:
                continue
            }
        }
        try flushAssistantRun()

        let finalSteps: [JSONObject]
        if options.replaysPriorTurnReasoning {
            finalSteps = rawSteps
        } else {
            finalSteps = prunePriorTurnThoughts(from: rawSteps)
        }

        var body = JSONObject()
        body["model"] = .string(modelID)

        switch options.storagePolicy {
        case .notStored:
            body["store"] = .bool(false)
        case .stored:
            body["store"] = .bool(true)
        case .providerDefault:
            break
        }

        body["stream"] = .bool(true)

        switch options.cacheControl {
        case .providerDefault:
            break
        case .off:
            body["cache_control"] = .string("off")
        }

        if let continuationToken, !continuationToken.isEmpty {
            body["continuation_token"] = .string(continuationToken)
        }

        if !instructionChunks.isEmpty {
            body["system_instruction"] = .string(instructionChunks.joined(separator: "\n\n"))
        }

        body["input"] = .array(finalSteps.map { .object($0) })

        let toolMode = request.generationOptions.toolCallingMode
        let toolsEnabled = toolMode != .disallowed && !request.enabledToolDefinitions.isEmpty

        if toolsEnabled {
            let encodedTools = try request.enabledToolDefinitions.map { tool -> JSONValue in
                let paramsSchema: JSONObject
                if usePortableSchema {
                    paramsSchema = try GenerationSchemaBridge.portableJSONObject(tool.parameters)
                } else {
                    paramsSchema = try GenerationSchemaBridge.normalizedJSONObject(tool.parameters)
                }
                // Never emit `strict` or `parallel_tool_calls` for Gemini Interactions.
                return .object(JSONObject([
                    ("type", .string("function")),
                    ("name", .string(tool.name)),
                    ("description", .string(tool.description)),
                    ("parameters", .object(paramsSchema)),
                ]))
            }
            body["tools"] = .array(encodedTools)
        }

        let generationConfig = buildGenerationConfig(
            request: request,
            options: options,
            toolsEnabled: toolsEnabled
        )
        if !generationConfig.isEmpty {
            body["generation_config"] = .object(generationConfig)
        }

        if let schema = request.schema {
            let schemaObject: JSONObject
            if usePortableSchema {
                schemaObject = try GenerationSchemaBridge.portableJSONObject(schema)
            } else {
                schemaObject = try GenerationSchemaBridge.normalizedJSONObject(schema)
            }
            body["response_format"] = .object(JSONObject([
                ("type", .string("text")),
                ("mime_type", .string("application/json")),
                ("schema", .object(schemaObject)),
            ]))
        }

        return EncodedRequest(body: body, hasImageAttachments: hasImageAttachments)
    }

    // MARK: - Assistant Run Reconstruction & Ordering

    private static func encodeAssistantRun(
        _ entries: [Transcript.Entry],
        pairing: ToolPairing,
        expectedOrigin: String
    ) throws -> [JSONObject] {
        var sequenced: [SequencedStep] = []
        var turnGroupByKey: [String: Int] = [:]
        var nextTurnGroup = 0
        var fallbackCounter = 0

        func groupIndex(for turnKey: String?) -> Int {
            guard let turnKey, !turnKey.isEmpty else {
                let g = nextTurnGroup
                nextTurnGroup += 1
                return g
            }
            if let existing = turnGroupByKey[turnKey] {
                return existing
            }
            let g = nextTurnGroup
            nextTurnGroup += 1
            turnGroupByKey[turnKey] = g
            return g
        }

        for entry in entries {
            switch entry {
            case .reasoning(let reasoning):
                guard let record = extractStepRecord(
                    from: reasoning.metadata[GeminiStepMetadata.key],
                    expectedOrigin: expectedOrigin
                ) else {
                    // Canonical origin isolation: never replay foreign or untagged reasoning.
                    continue
                }
                let group = groupIndex(for: record.turn)
                for item in record.steps {
                    sequenced.append(SequencedStep(
                        turnGroup: group,
                        at: item.at,
                        fallbackOrder: fallbackCounter,
                        step: item.step
                    ))
                    fallbackCounter += 1
                }

            case .response(let response):
                let entryText = plainText(from: response.segments)
                if let record = extractStepRecord(
                    from: response.metadata[GeminiStepMetadata.key],
                    expectedOrigin: expectedOrigin
                ), !record.steps.isEmpty {
                    let group = groupIndex(for: record.turn)
                    var recordedText = ""
                    var maxAt = 0
                    for item in record.steps {
                        sequenced.append(SequencedStep(
                            turnGroup: group,
                            at: item.at,
                            fallbackOrder: fallbackCounter,
                            step: item.step
                        ))
                        fallbackCounter += 1
                        maxAt = max(maxAt, item.at)
                        if item.step["type"]?.stringValue == "model_output" {
                            recordedText.append(extractStepText(from: item.step))
                        }
                    }
                    // Recover unfinished prose if stream ended before recording final model_output step.
                    if !entryText.isEmpty && entryText.count > recordedText.count && entryText.hasPrefix(recordedText) {
                        let tail = String(entryText.dropFirst(recordedText.count))
                        if !tail.isEmpty {
                            sequenced.append(SequencedStep(
                                turnGroup: group,
                                at: maxAt + 1,
                                fallbackOrder: fallbackCounter,
                                step: makeModelOutputStep(text: tail)
                            ))
                            fallbackCounter += 1
                        }
                    }
                } else if !entryText.isEmpty {
                    let group = groupIndex(for: nil)
                    sequenced.append(SequencedStep(
                        turnGroup: group,
                        at: 0,
                        fallbackOrder: fallbackCounter,
                        step: makeModelOutputStep(text: entryText)
                    ))
                    fallbackCounter += 1
                }

            case .toolCalls(let toolCalls):
                for call in toolCalls {
                    guard pairing.isPaired(callID: call.id) else {
                        continue
                    }
                    if let record = extractStepRecord(
                        from: call.metadata[GeminiStepMetadata.key],
                        expectedOrigin: expectedOrigin
                    ), !record.steps.isEmpty {
                        let group = groupIndex(for: record.turn)
                        for item in record.steps {
                            sequenced.append(SequencedStep(
                                turnGroup: group,
                                at: item.at,
                                fallbackOrder: fallbackCounter,
                                step: item.step
                            ))
                            fallbackCounter += 1
                        }
                    } else {
                        let argsObject = (try? JSONObject.parse(call.arguments.jsonString)) ?? JSONObject()
                        let step = JSONObject([
                            ("type", .string("function_call")),
                            ("id", .string(call.id)),
                            ("name", .string(call.toolName)),
                            ("arguments", .object(argsObject)),
                        ])
                        let group = groupIndex(for: nil)
                        sequenced.append(SequencedStep(
                            turnGroup: group,
                            at: 0,
                            fallbackOrder: fallbackCounter,
                            step: step
                        ))
                        fallbackCounter += 1
                    }
                }

            default:
                break
            }
        }

        // Restore exact wire step order within each turn group.
        let ordered = sequenced.sorted { lhs, rhs in
            if lhs.turnGroup != rhs.turnGroup {
                return lhs.turnGroup < rhs.turnGroup
            }
            if lhs.at != rhs.at {
                return lhs.at < rhs.at
            }
            return lhs.fallbackOrder < rhs.fallbackOrder
        }
        return ordered.map(\.step)
    }

    private struct DecodedStepRecord {
        var turn: String?
        var steps: [(at: Int, step: JSONObject)]
    }

    private static func extractStepRecord(
        from content: GeneratedContent?,
        expectedOrigin: String
    ) -> DecodedStepRecord? {
        guard let content,
              let root = try? JSONObject.parse(content.jsonString),
              let origin = root["origin"]?.stringValue,
              origin == expectedOrigin,
              let rawList = root["steps"]?.arrayValue
        else {
            return nil
        }

        var items: [(at: Int, step: JSONObject)] = []
        items.reserveCapacity(rawList.count)
        for entry in rawList {
            guard let obj = entry.objectValue,
                  let step = obj["step"]?.objectValue
            else {
                continue
            }
            let at = obj["at"]?.intValue ?? 0
            items.append((at: at, step: step))
        }
        return DecodedStepRecord(turn: root["turn"]?.stringValue, steps: items)
    }

    /// Drops every `thought` step appearing before the last `user_input` step,
    /// while preserving all `thought` steps after the last `user_input` (active tool loop).
    private static func prunePriorTurnThoughts(from steps: [JSONObject]) -> [JSONObject] {
        guard let lastUserInputIndex = steps.lastIndex(where: { $0["type"]?.stringValue == "user_input" }) else {
            return steps
        }
        return steps.enumerated().filter { index, step in
            if index < lastUserInputIndex && step["type"]?.stringValue == "thought" {
                return false
            }
            return true
        }.map(\.element)
    }

    // MARK: - Content Block & Generation Config Builders

    private static func encodeContentBlocks(
        from segments: [Transcript.Segment],
        options: GeminiInteractionsOptions,
        sourceEntry: Transcript.Entry
    ) throws -> (blocks: [JSONValue], hasImages: Bool) {
        var blocks: [JSONValue] = []
        var hasImages = false

        for segment in segments {
            switch segment {
            case .text(let textSegment):
                if !textSegment.content.isEmpty {
                    blocks.append(.object(JSONObject([
                        ("type", .string("text")),
                        ("text", .string(textSegment.content)),
                    ])))
                }

            case .structure(let structuredSegment):
                let jsonText = structuredSegment.content.jsonString
                if !jsonText.isEmpty {
                    blocks.append(.object(JSONObject([
                        ("type", .string("text")),
                        ("text", .string(jsonText)),
                    ])))
                }

            case .attachment(let attachmentSegment):
                let bridged = try TranscriptImageBridge.encode(
                    attachmentSegment: attachmentSegment,
                    encoding: options.imageEncoding,
                    sourceEntry: sourceEntry
                )
                hasImages = true
                if let label = bridged.label, !label.isEmpty {
                    blocks.append(.object(JSONObject([
                        ("type", .string("text")),
                        ("text", .string(label)),
                    ])))
                }
                var imageBlock = JSONObject([
                    ("type", .string("image")),
                    ("data", .string(bridged.image.base64String)),
                    ("mime_type", .string(bridged.image.mimeType)),
                ])
                if let resolution = options.imageResolution.wireValue {
                    imageBlock["resolution"] = .string(resolution)
                }
                blocks.append(.object(imageBlock))

            @unknown default:
                throw LanguageModelError.unsupportedTranscriptContent(
                    .init(
                        unsupportedContent: [sourceEntry],
                        debugDescription: "Unsupported transcript segment kind."
                    )
                )
            }
        }

        return (blocks, hasImages)
    }

    private static func buildGenerationConfig(
        request: LanguageModelExecutorGenerationRequest,
        options: GeminiInteractionsOptions,
        toolsEnabled: Bool
    ) -> JSONObject {
        var config = JSONObject()

        if let thinkingLevel = resolveThinkingLevel(
            requestLevel: request.contextOptions.reasoningLevel,
            defaultLevel: options.thinkingLevel
        ) {
            config["thinking_level"] = .string(thinkingLevel)
        }

        config["thinking_summaries"] = .string(options.thinkingSummaries.rawValue)

        if let maxTokens = request.generationOptions.maximumResponseTokens {
            config["max_output_tokens"] = .integer(Int64(maxTokens))
        }

        if toolsEnabled {
            switch request.generationOptions.toolCallingMode {
            case .required:
                config["tool_choice"] = .string("any")
            case .allowed, nil:
                config["tool_choice"] = .string("auto")
            case .disallowed:
                break
            default:
                config["tool_choice"] = .string("auto")
            }
        }

        if options.streamFunctionCallArguments {
            config["stream_function_call_arguments"] = .bool(true)
        }

        if options.sendsDeprecatedSamplingParameters {
            if let temperature = request.generationOptions.temperature {
                config["temperature"] = .double(temperature)
            }
            if let sampling = request.generationOptions.samplingMode {
                switch sampling.kind {
                case .greedy:
                    if config["temperature"] == nil {
                        config["temperature"] = .double(0.0)
                    }
                case .randomTopK(let topK, _):
                    config["top_k"] = .integer(Int64(topK))
                case .randomProbabilityThreshold(let topP, _):
                    config["top_p"] = .double(topP)
                @unknown default:
                    break
                }
            }
        }

        return config
    }

    private static func resolveThinkingLevel(
        requestLevel: ContextOptions.ReasoningLevel?,
        defaultLevel: GeminiThinkingLevel?
    ) -> String? {
        if let requestLevel {
            switch requestLevel {
            case .light:
                return "low"
            case .moderate:
                return "medium"
            case .deep:
                return "high"
            case .custom(let raw):
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            @unknown default:
                return nil
            }
        }
        if let defaultLevel {
            let value = defaultLevel.wireValue
            return value.isEmpty ? nil : value
        }
        return nil
    }

    private static func plainText(from segments: [Transcript.Segment]) -> String {
        var parts: [String] = []
        for segment in segments {
            switch segment {
            case .text(let t):
                if !t.content.isEmpty {
                    parts.append(t.content)
                }
            case .structure(let s):
                let json = s.content.jsonString
                if !json.isEmpty {
                    parts.append(json)
                }
            case .attachment:
                break
            @unknown default:
                break
            }
        }
        return parts.joined(separator: "\n")
    }

    private static func extractStepText(from step: JSONObject) -> String {
        if let contentBlocks = step["content"]?.arrayValue {
            return contentBlocks.compactMap { $0["text"]?.stringValue }.joined()
        }
        return step["text"]?.stringValue ?? ""
    }

    private static func makeModelOutputStep(text: String) -> JSONObject {
        JSONObject([
            ("type", .string("model_output")),
            ("content", .array([
                .object(JSONObject([
                    ("type", .string("text")),
                    ("text", .string(text)),
                ])),
            ])),
        ])
    }
}
