import Foundation
import FoundationModels

enum GeminiStepMetadata {
  static let key = "gemini.steps"
}

/// Translates a pre-normalized `BridgedGenerationRequest` and `PreparedTurnSchemas` into a
/// deterministic insertion-ordered Gemini Interactions API wire JSON body.
enum GeminiTranscriptEncoder {
  struct EncodedRequest: Sendable {
    var body: JSONObject
    var allowedFunctionNames: Set<String>?
  }

  private struct SequencedStep {
    var turnGroup: Int
    var at: Int
    var fallbackOrder: Int
    var step: JSONObject
  }

  static func encode(
    bridged: BridgedGenerationRequest,
    schemas: PreparedTurnSchemas,
    configuration: GeminiInteractionsModel.Executor.Configuration,
    expectedOrigin: String,
  ) throws -> EncodedRequest {
    let options = configuration.options
    let turnControls = try GeminiInteractionsModel.TurnControls.decode(from: bridged.requestMetadata)

    var authorizedHosted: [GeminiInteractionsModel.HostedToolKind: GeminiInteractionsModel.HostedTool] = [:]
    var orderedAuthorizedKinds: [GeminiInteractionsModel.HostedToolKind] = []
    for tool in configuration.hostedTools {
      guard authorizedHosted[tool.kind] == nil else {
        throw RemoteModelError.incompatibleEndpoint(
          message: "Duplicate hosted tool kind '\(tool.kind.rawValue)' in Gemini Interactions hostedTools."
        )
      }
      authorizedHosted[tool.kind] = tool
      orderedAuthorizedKinds.append(tool.kind)
    }

    if let turnControls {
      for disabled in turnControls.disabledHostedTools where authorizedHosted[disabled] == nil {
        throw RemoteModelError.incompatibleEndpoint(
          message: "TurnControls disabled unauthorized Gemini hosted tool '\(disabled.rawValue)'."
        )
      }
      if let requestedFormats = turnControls.responseFormats {
        guard !requestedFormats.isEmpty else {
          throw RemoteModelError.incompatibleEndpoint(
            message: "TurnControls.responseFormats must not be empty when specified."
          )
        }
        let authorizedModalities = Set(options.responseFormats.map(\.modalityTag))
        for format in requestedFormats where !format.isText {
          guard authorizedModalities.contains(format.modalityTag) else {
            throw RemoteModelError.incompatibleEndpoint(
              message: "TurnControls.responseFormats requested unauthorized modality '\(format.modalityTag)'."
            )
          }
        }
      }
    }

    let explicitMode = bridged.options.explicitToolCallingMode
    let activeHostedTools: [GeminiInteractionsModel.HostedTool]
    if explicitMode == .disallowed {
      activeHostedTools = []
    } else {
      let disabled = turnControls?.disabledHostedTools ?? []
      activeHostedTools = orderedAuthorizedKinds.compactMap { kind in
        disabled.contains(kind) ? nil : authorizedHosted[kind]
      }
    }

    if options.functionCallArguments == .streamingPreview, !activeHostedTools.isEmpty {
      throw RemoteModelError.incompatibleEndpoint(
        message: "Gemini function argument streaming preview cannot be combined with hosted tools."
      )
    }

    let resolvedToolChoice = try resolveToolChoice(
      explicitMode: explicitMode,
      turnChoice: turnControls?.toolChoice,
      enabledFunctions: Set(schemas.tools.map(\.name)),
      activeHostedKinds: Set(activeHostedTools.map(\.kind)),
      disabledHostedKinds: turnControls?.disabledHostedTools ?? [],
    )

    var steps: [JSONObject] = []

    for turn in bridged.turns {
      switch turn {
      case .instructions:
        continue

      case .prompt(let content):
        let blocks = contentBlocks(
          from: content,
          imageResolution: options.imageResolution,
          emptyTextFallback: false,
        )
        if !blocks.isEmpty {
          steps.append(
            JSONObject([
              ("type", .string("user_input")),
              ("content", .array(blocks)),
            ]))
        }

      case .assistant(let assistantTurn):
        steps.append(
          contentsOf: try encodeAssistantTurn(
            assistantTurn, expectedOrigin: expectedOrigin, mediaReplay: options.mediaReplay,
          ))

      case .toolOutput(let id, let toolName, let content):
        let resultBlocks = contentBlocks(
          from: content,
          imageResolution: options.imageResolution,
          emptyTextFallback: true,
        )
        steps.append(
          JSONObject([
            ("type", .string("function_result")),
            ("call_id", .string(id)),
            ("name", .string(toolName)),
            ("result", .array(resultBlocks)),
          ]))
      }
    }

    var body = JSONObject()
    body["model"] = .string(configuration.id)

    body["store"] = .bool(false)
    body["stream"] = .bool(true)

    switch options.cacheWrites {
    case .providerDefault:
      break
    case .off:
      body["cache_control"] = .string("off")
    }

    if let systemInstruction = bridged.instructions {
      body["system_instruction"] = .string(systemInstruction)
    }

    body["input"] = .array(steps.map { .object($0) })

    if explicitMode != .disallowed {
      var encodedTools: [JSONValue] = []
      encodedTools.reserveCapacity(schemas.tools.count + activeHostedTools.count)
      for tool in schemas.tools {
        // Never emit `strict` or `parallel_tool_calls` for Gemini Interactions.
        encodedTools.append(
          .object(
            JSONObject([
              ("type", .string("function")),
              ("name", .string(tool.name)),
              ("description", .string(tool.description)),
              ("parameters", .object(tool.parameters.wireSchema)),
            ])))
      }
      for hosted in activeHostedTools {
        encodedTools.append(.object(hosted.encodeWire()))
      }
      if !encodedTools.isEmpty {
        body["tools"] = .array(encodedTools)
      }
    }

    let effectiveFormats = turnControls?.responseFormats ?? options.responseFormats
    let generationConfig = buildGenerationConfig(
      requestOptions: bridged.options,
      options: options,
      supportsReasoning: configuration.support.capabilities.contains(.reasoning),
      hasFunctions: schemas.hasTools,
      hasActiveHostedTools: !activeHostedTools.isEmpty,
      resolvedToolChoice: resolvedToolChoice,
      effectiveFormats: effectiveFormats,
    )
    if !generationConfig.isEmpty {
      body["generation_config"] = .object(generationConfig)
    }

    if let responseFormatValue = try encodeResponseFormat(
      effectiveFormats: effectiveFormats, outputSchema: schemas.output,
    ) {
      body["response_format"] = responseFormatValue
    }

    return EncodedRequest(
      body: body,
      allowedFunctionNames: allowedFunctionNames(for: resolvedToolChoice),
    )
  }

  private static func allowedFunctionNames(
    for choice: GeminiInteractionsModel.TurnControls.ToolChoice?
  ) -> Set<String>? {
    guard let choice else { return nil }
    switch choice {
    case .auto, .any, .validated:
      return nil
    case .disallowed:
      return []
    case .allowedTools(let mode, let tools):
      return mode == .disallowed ? [] : Set(tools)
    }
  }

  private static func resolveToolChoice(
    explicitMode: GenerationOptions.ToolCallingMode.Kind?,
    turnChoice: GeminiInteractionsModel.TurnControls.ToolChoice?,
    enabledFunctions: Set<String>,
    activeHostedKinds: Set<GeminiInteractionsModel.HostedToolKind>,
    disabledHostedKinds: Set<GeminiInteractionsModel.HostedToolKind>,
  ) throws -> GeminiInteractionsModel.TurnControls.ToolChoice? {
    if let turnChoice {
      switch (explicitMode, turnChoice) {
      case (nil, _):
        break
      case (.disallowed, .disallowed):
        break
      case (.disallowed, _):
        throw RemoteModelError.incompatibleEndpoint(
          message: "TurnControls.toolChoice conflicts with GenerationOptions.toolCallingMode (.disallowed)."
        )
      case (.required, .any), (.required, .allowedTools(mode: .any, _)):
        break
      case (.required, _):
        throw RemoteModelError.incompatibleEndpoint(
          message: "TurnControls.toolChoice conflicts with GenerationOptions.toolCallingMode (.required)."
        )
      case (.allowed, .auto), (.allowed, .validated),
        (.allowed, .allowedTools(mode: .auto, _)), (.allowed, .allowedTools(mode: .validated, _)):
        break
      case (.allowed, _):
        throw RemoteModelError.incompatibleEndpoint(
          message: "TurnControls.toolChoice conflicts with GenerationOptions.toolCallingMode (.allowed)."
        )
      @unknown default:
        break
      }

      if case .allowedTools(_, let names) = turnChoice {
        guard !names.isEmpty else {
          throw RemoteModelError.incompatibleEndpoint(
            message: "TurnControls.toolChoice (.allowedTools) requires at least one tool name."
          )
        }
        let validNames = enabledFunctions.union(activeHostedKinds.map(\.rawValue))
        for name in names where !validNames.contains(name) {
          throw RemoteModelError.incompatibleEndpoint(
            message: "TurnControls.toolChoice (.allowedTools) references an unenabled or unauthorized tool."
          )
        }
      } else if case .any = turnChoice, enabledFunctions.isEmpty && activeHostedKinds.isEmpty {
        throw RemoteModelError.incompatibleEndpoint(
          message: "TurnControls.toolChoice (.any) requires at least one active tool."
        )
      }
      return turnChoice
    }

    switch explicitMode {
    case .disallowed:
      return nil
    case .required:
      if !disabledHostedKinds.isEmpty && enabledFunctions.isEmpty && activeHostedKinds.isEmpty {
        throw RemoteModelError.incompatibleEndpoint(
          message:
            "TurnControls.disabledHostedTools leaves no active tools for GenerationOptions.toolCallingMode (.required)."
        )
      }
      return enabledFunctions.isEmpty && activeHostedKinds.isEmpty ? nil : .any
    case .allowed, nil:
      // Combining local functions with hosted tools omits `tool_choice` so Gemini applies `"validated"`.
      if !enabledFunctions.isEmpty && !activeHostedKinds.isEmpty {
        return nil
      }
      return enabledFunctions.isEmpty ? nil : .auto
    @unknown default:
      return nil
    }
  }

  private static func encodeResponseFormat(
    effectiveFormats: [GeminiInteractionsModel.ResponseFormat],
    outputSchema: PreparedGenerationSchema?,
  ) throws -> JSONValue? {
    if let outputSchema {
      let schemaObj = JSONObject([
        ("type", .string("text")),
        ("mime_type", .string("application/json")),
        ("schema", .object(outputSchema.wireSchema)),
      ])
      guard !effectiveFormats.isEmpty else {
        return .object(schemaObj)
      }
      guard effectiveFormats.contains(where: \.isText) else {
        throw RemoteModelError.incompatibleEndpoint(
          message: "Structured output requires a text response format modality."
        )
      }
      let encoded = effectiveFormats.map { format -> JSONValue in
        format.isText ? .object(schemaObj) : .object(format.encodeWire())
      }
      return encoded.count == 1 ? encoded[0] : .array(encoded)
    }

    guard !effectiveFormats.isEmpty else { return nil }
    let encoded = effectiveFormats.map { JSONValue.object($0.encodeWire()) }
    return encoded.count == 1 ? encoded[0] : .array(encoded)
  }

  // MARK: - Assistant Turn Reconstruction & Ordering

  private static func encodeAssistantTurn(
    _ assistantTurn: BridgedGenerationRequest.AssistantTurn,
    expectedOrigin: String,
    mediaReplay: GeminiInteractionsModel.MediaReplay,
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

    let dataBytesByID = Dictionary(
      assistantTurn.dataEntries.map { ($0.id, $0.content) },
      uniquingKeysWith: { _, latest in latest },
    )

    for item in assistantTurn.items {
      if case .data(let captured, _) = item {
        guard let meta = captured.metadataObject else { continue }
        if let mediaReplayMeta = meta[GeminiMediaStepMetadata.key]?.objectValue,
          mediaReplayMeta["origin"]?.stringValue == expectedOrigin
        {
          guard mediaReplay == .allTurns else { continue }
          let blockType = mediaReplayMeta["block_type"]?.stringValue ?? "image"
          let mimeType = mediaReplayMeta["mime_type"]?.stringValue ?? "image/png"
          var block = mediaReplayMeta["extra"]?.objectValue ?? JSONObject()
          block["type"] = .string(blockType)
          block["mime_type"] = .string(mimeType)
          block["data"] = .string(captured.content.base64EncodedString())
          let step = JSONObject([
            ("type", .string("model_output")),
            ("content", .array([.object(block)])),
          ])
          try assistantTurn.validateReplay(step, from: item, imageType: "image", fileType: "document")
          let group = groupIndex(for: mediaReplayMeta["turn"]?.stringValue)
          sequenced.append(
            SequencedStep(
              turnGroup: group,
              at: mediaReplayMeta["at"]?.intValue ?? 0,
              fallbackOrder: fallbackCounter,
              step: step,
            ))
          fallbackCounter += 1
          continue
        }
        if let stepRecord = try decodeStepRecord(
          from: meta[GeminiStepMetadata.key]?.objectValue,
          item: item,
          in: assistantTurn,
          expectedOrigin: expectedOrigin,
          mediaReplay: mediaReplay,
          dataBytesByID: dataBytesByID,
        ) {
          let group = groupIndex(for: stepRecord.turn)
          for stepItem in stepRecord.steps {
            sequenced.append(
              SequencedStep(
                turnGroup: group,
                at: stepItem.at,
                fallbackOrder: fallbackCounter,
                step: stepItem.step,
              ))
            fallbackCounter += 1
          }
        }
        continue
      }

      let record = try extractStepRecord(
        from: item, in: assistantTurn, expectedOrigin: expectedOrigin,
        mediaReplay: mediaReplay, dataBytesByID: dataBytesByID,
      )
      switch item {
      case .reasoning:
        guard let record else { continue }
        let group = groupIndex(for: record.turn)
        for stepItem in record.steps {
          sequenced.append(
            SequencedStep(
              turnGroup: group,
              at: stepItem.at,
              fallbackOrder: fallbackCounter,
              step: stepItem.step,
            ))
          fallbackCounter += 1
        }

      case .response(_, let entryText, _):
        if let record, !record.steps.isEmpty {
          let group = groupIndex(for: record.turn)
          var recordedText = ""
          var maxAt = 0
          for stepItem in record.steps {
            sequenced.append(
              SequencedStep(
                turnGroup: group,
                at: stepItem.at,
                fallbackOrder: fallbackCounter,
                step: stepItem.step,
              ))
            fallbackCounter += 1
            maxAt = max(maxAt, stepItem.at)
            if stepItem.step["type"]?.stringValue == "model_output" {
              recordedText.append(extractStepText(from: stepItem.step))
            }
          }
          // Recover unfinished prose if stream ended before recording final model_output step.
          if !entryText.isEmpty && entryText.count > recordedText.count && entryText.hasPrefix(recordedText) {
            let tail = String(entryText.dropFirst(recordedText.count))
            if !tail.isEmpty {
              sequenced.append(
                SequencedStep(
                  turnGroup: group,
                  at: maxAt + 1,
                  fallbackOrder: fallbackCounter,
                  step: makeModelOutputStep(text: tail),
                ))
              fallbackCounter += 1
            }
          }
        } else if !entryText.isEmpty {
          let group = groupIndex(for: nil)
          sequenced.append(
            SequencedStep(
              turnGroup: group,
              at: 0,
              fallbackOrder: fallbackCounter,
              step: makeModelOutputStep(text: entryText),
            ))
          fallbackCounter += 1
        }

      case .toolCall(let call, _, _):
        if let record, !record.steps.isEmpty {
          let group = groupIndex(for: record.turn)
          for stepItem in record.steps {
            sequenced.append(
              SequencedStep(
                turnGroup: group,
                at: stepItem.at,
                fallbackOrder: fallbackCounter,
                step: stepItem.step,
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
          sequenced.append(
            SequencedStep(
              turnGroup: group,
              at: 0,
              fallbackOrder: fallbackCounter,
              step: step,
            ))
          fallbackCounter += 1
        }

      case .data:
        break
      }
    }

    // Restore exact wire step order within each turn group, coalescing split text+media blocks
    // that belong to the same original `model_output` step index without duplicating media bytes.
    let ordered = sequenced.sorted { lhs, rhs in
      if lhs.turnGroup != rhs.turnGroup {
        return lhs.turnGroup < rhs.turnGroup
      }
      if lhs.at != rhs.at {
        return lhs.at < rhs.at
      }
      return lhs.fallbackOrder < rhs.fallbackOrder
    }

    var merged: [SequencedStep] = []
    merged.reserveCapacity(ordered.count)
    for entry in ordered {
      if let lastIndex = merged.indices.last,
        merged[lastIndex].turnGroup == entry.turnGroup,
        merged[lastIndex].at == entry.at,
        merged[lastIndex].step["type"]?.stringValue == "model_output",
        entry.step["type"]?.stringValue == "model_output",
        let existingBlocks = merged[lastIndex].step["content"]?.arrayValue,
        let addedBlocks = entry.step["content"]?.arrayValue
      {
        merged[lastIndex].step["content"] = .array(existingBlocks + addedBlocks)
      } else {
        merged.append(entry)
      }
    }
    return merged.map(\.step)
  }

  private struct DecodedStepRecord {
    var turn: String?
    var steps: [(at: Int, step: JSONObject)]
  }

  private static func extractStepRecord(
    from item: BridgedGenerationRequest.AssistantTurn.Item,
    in turn: BridgedGenerationRequest.AssistantTurn,
    expectedOrigin: String,
    mediaReplay: GeminiInteractionsModel.MediaReplay,
    dataBytesByID: [String: Data],
  ) throws -> DecodedStepRecord? {
    let metadata: [String: GeneratedContent]
    switch item {
    case .reasoning(let reasoning, _, _): metadata = reasoning.metadata
    case .response(let response, _, _): metadata = response.metadata
    case .toolCall(let call, _, _): metadata = call.metadata
    case .data: return nil
    }
    guard let content = metadata[GeminiStepMetadata.key],
      let root = try? JSONObject.parse(content.jsonString)
    else {
      return nil
    }
    return try decodeStepRecord(
      from: root, item: item, in: turn, expectedOrigin: expectedOrigin,
      mediaReplay: mediaReplay, dataBytesByID: dataBytesByID,
    )
  }

  private static func decodeStepRecord(
    from root: JSONObject?,
    item: BridgedGenerationRequest.AssistantTurn.Item,
    in turn: BridgedGenerationRequest.AssistantTurn,
    expectedOrigin: String,
    mediaReplay: GeminiInteractionsModel.MediaReplay = .allTurns,
    dataBytesByID: [String: Data] = [:],
  ) throws -> DecodedStepRecord? {
    guard let root,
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
        var step = obj["step"]?.objectValue
      else {
        continue
      }
      if let contentBlocks = step["content"]?.arrayValue {
        step["content"] = .array(
          rehydrateMediaBlocks(contentBlocks, mediaReplay: mediaReplay, dataBytesByID: dataBytesByID)
        )
      }
      if let resultBlocks = step["result"]?.arrayValue {
        step["result"] = .array(
          rehydrateMediaBlocks(resultBlocks, mediaReplay: mediaReplay, dataBytesByID: dataBytesByID)
        )
      }
      try turn.validateReplay(step, from: item, imageType: "image", fileType: "document")
      let at = obj["at"]?.intValue ?? 0
      items.append((at: at, step: step))
    }
    return DecodedStepRecord(turn: root["turn"]?.stringValue, steps: items)
  }

  private static func rehydrateMediaBlocks(
    _ blocks: [JSONValue],
    mediaReplay: GeminiInteractionsModel.MediaReplay,
    dataBytesByID: [String: Data],
  ) -> [JSONValue] {
    var rehydrated: [JSONValue] = []
    rehydrated.reserveCapacity(blocks.count)
    for block in blocks {
      guard var blockObj = block.objectValue else {
        rehydrated.append(block)
        continue
      }
      if let refID = blockObj[GeminiMediaStepMetadata.inlineImageEntryRefKey]?.stringValue {
        guard mediaReplay == .allTurns, let bytes = dataBytesByID[refID] else { continue }
        blockObj[GeminiMediaStepMetadata.inlineImageEntryRefKey] = nil
        blockObj["data"] = .string(bytes.base64EncodedString())
        rehydrated.append(.object(blockObj))
      } else if let blockType = blockObj["type"]?.stringValue,
        blockType == "image" || blockType == "audio",
        mediaReplay == .disabled
      {
        continue
      } else {
        rehydrated.append(block)
      }
    }
    return rehydrated
  }

  // MARK: - Content Block & Generation Config Builders

  private static func contentBlocks(
    from content: BridgedGenerationRequest.Content,
    imageResolution: GeminiInteractionsModel.ImageResolution,
    emptyTextFallback: Bool,
  ) -> [JSONValue] {
    content.mapParts(
      emptyTextFallback: emptyTextFallback,
      text: { text in
        .object(
          JSONObject([
            ("type", .string("text")),
            ("text", .string(text)),
          ]))
      },
      image: { encodedImage in
        var imageBlock = JSONObject([
          ("type", .string("image")),
          ("data", .string(encodedImage.base64String)),
          ("mime_type", .string(encodedImage.mimeType)),
        ])
        if let resolution = imageResolution.wireValue {
          imageBlock["resolution"] = .string(resolution)
        }
        return .object(imageBlock)
      },
      document: { document in
        .object(
          JSONObject([
            ("type", .string("document")),
            ("mime_type", .string(document.format.mimeType)),
            ("data", .string(document.data.base64EncodedString())),
          ]))
      },
      audio: { audio in
        let mimeType: String
        if audio.format == .linearPCM, let sampleRate = audio.sampleRate {
          mimeType = "audio/pcm;rate=\(sampleRate)"
        } else {
          mimeType = audio.format.mimeType
        }
        return .object(
          JSONObject([
            ("type", .string("audio")),
            ("data", .string(audio.base64String)),
            ("mime_type", .string(mimeType)),
          ]))
      },
    )
  }

  private static func buildGenerationConfig(
    requestOptions: BridgedGenerationRequest.Options,
    options: GeminiInteractionsModel.Options,
    supportsReasoning: Bool,
    hasFunctions: Bool,
    hasActiveHostedTools: Bool,
    resolvedToolChoice: GeminiInteractionsModel.TurnControls.ToolChoice?,
    effectiveFormats: [GeminiInteractionsModel.ResponseFormat],
  ) -> JSONObject {
    var config = JSONObject()

    if let thinkingLevel = requestOptions.reasoningEffort {
      config["thinking_level"] = .string(thinkingLevel)
    }

    let isAudioOnly = !effectiveFormats.isEmpty && effectiveFormats.allSatisfy { $0.modalityTag == "audio" }
    if supportsReasoning && !isAudioOnly {
      config["thinking_summaries"] = .string(options.thinkingSummaries.rawValue)
    }

    if let maxTokens = requestOptions.maximumResponseTokens {
      config["max_output_tokens"] = .integer(Int64(maxTokens))
    }

    if let speechConfig = options.speechConfig,
      effectiveFormats.isEmpty || effectiveFormats.contains(where: { $0.modalityTag == "audio" })
    {
      config["speech_config"] = speechConfig.encodeWire()
    }

    if let resolvedToolChoice, hasFunctions || hasActiveHostedTools {
      switch resolvedToolChoice {
      case .auto:
        config["tool_choice"] = .string("auto")
      case .any:
        config["tool_choice"] = .string("any")
      case .disallowed:
        config["tool_choice"] = .string("none")
      case .validated:
        config["tool_choice"] = .string("validated")
      case .allowedTools(let mode, let tools):
        config["tool_choice"] = .object(
          JSONObject([
            (
              "allowed_tools",
              .object(
                JSONObject([
                  ("mode", .string(mode.rawValue)),
                  ("tools", .array(tools.map(JSONValue.string))),
                ])),
            )
          ]))
      }
    }

    if hasFunctions && !hasActiveHostedTools && options.functionCallArguments == .streamingPreview {
      config["stream_function_call_arguments"] = .bool(true)
    }

    return config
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
      (
        "content",
        .array([
          .object(
            JSONObject([
              ("type", .string("text")),
              ("text", .string(text)),
            ]))
        ]),
      ),
    ])
  }
}
