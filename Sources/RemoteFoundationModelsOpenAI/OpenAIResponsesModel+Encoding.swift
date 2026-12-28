import Foundation
import FoundationModels
import RemoteFoundationModelsCore

extension OpenAIResponsesModel {
  // MARK: - Request Builder

  static func buildRequest(
    context: OpenAIRequestBuildContext,
    configuration: Executor.Configuration,
  ) throws -> OpenAIBuiltRequest {
    let options = configuration.options
    let bridged = context.bridged
    let turnControls = try TurnControls.decode(from: bridged.requestMetadata)

    if let maxToolCalls = options.maxToolCalls, maxToolCalls < 1 {
      throw RemoteModelError.invalidConfiguration(
        message: "OpenAIResponsesModel.Options.maxToolCalls must be at least 1."
      )
    }

    var authorizedHosted: [HostedToolKind: HostedTool] = [:]
    var orderedAuthorizedKinds: [HostedToolKind] = []
    for tool in configuration.hostedTools {
      guard authorizedHosted[tool.kind] == nil else {
        throw RemoteModelError.invalidConfiguration(
          message: "Duplicate hosted tool kind '\(tool.kind.rawValue)' in OpenAI Responses hostedTools."
        )
      }
      try tool.validate()
      authorizedHosted[tool.kind] = tool
      orderedAuthorizedKinds.append(tool.kind)
    }

    if let turnControls {
      for disabled in turnControls.disabledHostedTools where authorizedHosted[disabled] == nil {
        throw RemoteModelError.invalidRequest(
          message: "TurnControls disabled unauthorized hosted tool '\(disabled.rawValue)'."
        )
      }
    }

    let explicitMode = bridged.options.explicitToolCallingMode
    let effectiveChoice = try resolveToolChoice(
      explicitMode: explicitMode,
      turnChoice: turnControls?.toolChoice,
      enabledFunctions: Set(context.preparedSchemas.tools.map(\.name)),
      authorizedHosted: authorizedHosted,
      disabledHosted: turnControls?.disabledHostedTools ?? [],
    )

    let activeHostedTools: [HostedTool]
    if explicitMode == .disallowed {
      activeHostedTools = []
    } else {
      let disabled = turnControls?.disabledHostedTools ?? []
      activeHostedTools = orderedAuthorizedKinds.compactMap { kind in
        disabled.contains(kind) ? nil : authorizedHosted[kind]
      }
    }

    if turnControls?.imageGenerationMask != nil {
      guard activeHostedTools.contains(where: { $0.kind == .imageGeneration }),
        effectiveChoice != .disallowed
      else {
        throw RemoteModelError.invalidRequest(
          message: "imageGenerationMask requires an authorized, active imageGeneration hosted tool."
        )
      }
    }

    var body = JSONObject()
    body["model"] = .string(configuration.id)
    body["store"] = .bool(false)

    var includeSelectors: [String] = []
    if effectiveChoice != .disallowed {
      for tool in activeHostedTools {
        for selector in tool.autoIncludeSelectors where !includeSelectors.contains(selector) {
          includeSelectors.append(selector)
        }
      }
    }
    if !includeSelectors.isEmpty {
      body["include"] = .array(includeSelectors.map(JSONValue.string))
    }

    // Structured output wire format (reusing pre-encoded `PreparedGenerationSchema`).
    var jsonObjectInstruction: String?
    if let preparedOutput = context.preparedSchemas.output {
      switch preparedOutput.wireFormat {
      case .jsonSchema(let name, let schema, let strict):
        body["text"] = .object([
          "format": .object([
            "type": .string("json_schema"),
            "name": .string(name),
            "strict": .bool(strict),
            "schema": .object(schema),
          ])
        ])
      case .jsonObject(let promptInstruction):
        body["text"] = .object([
          "format": .object([
            "type": .string("json_object")
          ])
        ])
        jsonObjectInstruction = promptInstruction
      }
    }

    let inputItems = try encodeInput(
      from: bridged,
      origin: context.origin,
      wireExtension: configuration.wireExtension,
    )
    if let instructions = bridged.joinedInstructions(appending: jsonObjectInstruction), !instructions.isEmpty {
      body["instructions"] = .string(instructions)
    }
    body["input"] = .array(inputItems)
    body["stream"] = .bool(true)

    if let maxTokens = bridged.options.maximumResponseTokens {
      body["max_output_tokens"] = .integer(Int64(maxTokens))
    }
    if let maxToolCalls = options.maxToolCalls {
      body["max_tool_calls"] = .integer(Int64(maxToolCalls))
    }

    if let temperature = bridged.options.sampling.temperature {
      body["temperature"] = .double(temperature)
    }
    if let topP = bridged.options.sampling.topP {
      body["top_p"] = .double(topP)
    }

    // Reasoning effort (whitespace-trimmed by `BridgedGenerationRequest`)
    if let effort = bridged.options.reasoningEffort {
      body["reasoning"] = .object(["effort": .string(effort)])
    }

    if explicitMode != .disallowed {
      var wireTools: [JSONValue] = []
      wireTools.reserveCapacity(context.preparedSchemas.tools.count + activeHostedTools.count)
      for tool in context.preparedSchemas.tools {
        var toolObj = JSONObject()
        toolObj["type"] = .string("function")
        toolObj["name"] = .string(tool.name)
        toolObj["description"] = .string(tool.description)
        toolObj["parameters"] = .object(tool.parameters.wireSchema)
        // Omission lets Responses normalize compatible tools into strict mode.
        toolObj["strict"] = .bool(context.schemaPolicy.toolEncoding.requiresStrictObjects)
        wireTools.append(.object(toolObj))
      }
      for hosted in activeHostedTools {
        wireTools.append(.object(hosted.encodeWire(imageGenerationMask: turnControls?.imageGenerationMask)))
      }

      if !wireTools.isEmpty {
        body["tools"] = .array(wireTools)
        body["tool_choice"] = encodeToolChoice(effectiveChoice, authorizedHosted: authorizedHosted)
        if let parallel = options.tools.parallelToolCalls {
          body["parallel_tool_calls"] = .bool(parallel)
        }
      }
    }

    let commitsOnServerAcceptance = activeHostedTools.contains { tool in
      tool.hasSideEffectCapableContainer && isHostedToolPermitted(tool.kind, by: effectiveChoice)
    }

    return OpenAIBuiltRequest(
      body: body,
      allowedFunctionNames: allowedFunctionNames(for: effectiveChoice),
      commitsOnServerAcceptance: commitsOnServerAcceptance,
    )
  }

  private static func isHostedToolPermitted(_ kind: HostedToolKind, by choice: TurnControls.ToolChoice) -> Bool {
    switch choice {
    case .auto, .required:
      true
    case .disallowed, .function:
      false
    case .hostedTool(let chosen):
      chosen == kind
    case .allowedTools(_, let references):
      references.contains(.hostedTool(kind))
    }
  }

  private static func allowedFunctionNames(for choice: TurnControls.ToolChoice) -> Set<String>? {
    switch choice {
    case .auto, .required:
      nil
    case .disallowed, .hostedTool:
      []
    case .function(let name):
      [name]
    case .allowedTools(_, let references):
      Set(
        references.compactMap { ref -> String? in
          if case .function(let name) = ref { return name }
          return nil
        })
    }
  }

  private static func resolveToolChoice(
    explicitMode: GenerationOptions.ToolCallingMode.Kind?,
    turnChoice: TurnControls.ToolChoice?,
    enabledFunctions: Set<String>,
    authorizedHosted: [HostedToolKind: HostedTool],
    disabledHosted: Set<HostedToolKind>,
  ) throws -> TurnControls.ToolChoice {
    if let turnChoice {
      // Enforce strict consistency with any explicit GenerationOptions.toolCallingMode.
      let choiceMode: GenerationOptions.ToolCallingMode.Kind =
        switch turnChoice {
        case .disallowed: .disallowed
        case .required, .function, .hostedTool, .allowedTools(mode: .required, _): .required
        case .auto, .allowedTools(mode: .auto, _): .allowed
        }
      try TurnControlsCoding.validateToolChoiceCompatibility(explicitMode: explicitMode, choiceMode: choiceMode)

      let activeHostedCount = authorizedHosted.keys.count(where: { !disabledHosted.contains($0) })
      let totalActiveTools = enabledFunctions.count + activeHostedCount

      switch turnChoice {
      case .auto, .disallowed:
        break
      case .required:
        guard totalActiveTools > 0 else {
          throw RemoteModelError.invalidRequest(
            message: "TurnControls.toolChoice (.required) requires at least one enabled local or hosted tool."
          )
        }
      case .function(let name):
        guard enabledFunctions.contains(name) else {
          throw RemoteModelError.invalidRequest(
            message: "TurnControls.toolChoice references an unenabled local function tool."
          )
        }
      case .hostedTool(let kind):
        guard authorizedHosted[kind] != nil, !disabledHosted.contains(kind) else {
          throw RemoteModelError.invalidRequest(
            message: "TurnControls.toolChoice references an unauthorized or disabled hosted tool."
          )
        }
      case .allowedTools(_, let references):
        guard !references.isEmpty else {
          throw RemoteModelError.invalidRequest(
            message: "TurnControls.toolChoice (.allowedTools) requires at least one tool reference."
          )
        }
        for ref in references {
          switch ref {
          case .function(let name):
            guard enabledFunctions.contains(name) else {
              throw RemoteModelError.invalidRequest(
                message: "TurnControls.toolChoice (.allowedTools) references an unenabled local function tool."
              )
            }
          case .hostedTool(let kind):
            guard authorizedHosted[kind] != nil, !disabledHosted.contains(kind) else {
              throw RemoteModelError.invalidRequest(
                message: "TurnControls.toolChoice (.allowedTools) references an unauthorized or disabled hosted tool."
              )
            }
          }
        }
      }
      return turnChoice
    }

    switch explicitMode {
    case .disallowed:
      return .disallowed
    case .required:
      let activeHostedCount = authorizedHosted.keys.count(where: { !disabledHosted.contains($0) })
      if !disabledHosted.isEmpty && enabledFunctions.isEmpty && activeHostedCount == 0 {
        throw RemoteModelError.invalidRequest(
          message:
            "TurnControls.disabledHostedTools leaves no active tools for GenerationOptions.toolCallingMode (.required)."
        )
      }
      return .required
    case .allowed, nil:
      return .auto
    @unknown default:
      return .auto
    }
  }

  private static func encodeToolChoice(
    _ choice: TurnControls.ToolChoice,
    authorizedHosted: [HostedToolKind: HostedTool],
  ) -> JSONValue {
    switch choice {
    case .auto:
      return .string("auto")
    case .required:
      return .string("required")
    case .disallowed:
      return .string("none")
    case .function(let name):
      return .object(["type": .string("function"), "name": .string(name)])
    case .hostedTool(let kind):
      let wireType = authorizedHosted[kind]?.forcedWireType ?? kind.rawValue
      return .object(["type": .string(wireType)])
    case .allowedTools(let mode, let references):
      let encodedRefs: [JSONValue] = references.map { ref in
        switch ref {
        case .function(let name):
          .object(["type": .string("function"), "name": .string(name)])
        case .hostedTool(let kind):
          .object(["type": .string(authorizedHosted[kind]?.forcedWireType ?? kind.rawValue)])
        }
      }
      return .object([
        "type": .string("allowed_tools"),
        "mode": .string(mode.rawValue),
        "tools": .array(encodedRefs),
      ])
    }
  }

  // MARK: - Transcript Encoding & Ordered Replay

  private struct OrderedOutputRecord {
    var sequenceIndex: Int
    var wireOrder: Int
    var item: JSONObject
    var source: BridgedGenerationRequest.AssistantTurn.Item
  }

  private static func encodeInput(
    from bridged: BridgedGenerationRequest,
    origin: String,
    wireExtension: AnyOpenAICompatibleExtension?,
  ) throws -> [JSONValue] {
    var inputItems: [JSONValue] = []

    for turn in bridged.turns {
      switch turn {
      case .instructions:
        // System instructions are aggregated in top-level `body["instructions"]`.
        break

      case .prompt(let content):
        inputItems.append(
          .object([
            "type": .string("message"),
            "role": .string("user"),
            "content": .array(encodeInputContentParts(content)),
          ]))

      case .assistant(let assistantTurn):
        let encodedItems = try encodeAssistantTurn(
          assistantTurn,
          origin: origin,
          wireExtension: wireExtension,
        )
        inputItems.append(contentsOf: encodedItems)

      case .toolOutput(let id, _, let content):
        let outputValue: JSONValue = content.fold(
          plainText: { .string($0) },
          multimodal: { .array($0) },
          textPart: { .object(["type": .string("input_text"), "text": .string($0)]) },
          imagePart: { .object(["type": .string("input_image"), "image_url": .string($0.dataURI)]) },
          documentPart: encodeDocument,
          audioPart: encodeAudio,
        )
        inputItems.append(
          .object([
            "type": .string("function_call_output"),
            "call_id": .string(id),
            "output": outputValue,
          ]))
      }
    }

    return inputItems
  }

  private static func encodeInputContentParts(_ content: BridgedGenerationRequest.Content) -> [JSONValue] {
    content.mapParts(
      emptyTextFallback: true,
      text: { .object(["type": .string("input_text"), "text": .string($0)]) },
      image: { .object(["type": .string("input_image"), "image_url": .string($0.dataURI)]) },
      document: encodeDocument,
      audio: encodeAudio,
    )
  }

  private static func encodeDocument(_ document: InlineDocument) -> JSONValue {
    .object([
      "type": .string("input_file"),
      "filename": .string(document.filename),
      "file_data": .string(document.dataURI),
    ])
  }

  private static func encodeAudio(_ audio: InlineAudio) -> JSONValue {
    var obj = JSONObject([
      ("type", .string("input_audio")),
      ("audio_url", .string(audio.dataURI)),
    ])
    if audio.format == .linearPCM, let sampleRate = audio.sampleRate {
      obj["format"] = .object([
        "type": .string("audio/pcm"),
        "sample_rate": .integer(Int64(sampleRate)),
      ])
    }
    return .object(obj)
  }

  private static func encodeAssistantTurn(
    _ assistantTurn: BridgedGenerationRequest.AssistantTurn,
    origin: String,
    wireExtension: AnyOpenAICompatibleExtension?,
  ) throws -> [JSONValue] {
    var records: [OrderedOutputRecord] = []
    var sameOriginReasonings: [OpenAIReplayReasoningEntry] = []
    var replayToolCalls: [OpenAIReplayToolCall] = []

    func appendHeldMessages(
      from metadata: [String: GeneratedContent], fallbackOrder: Int,
      source: BridgedGenerationRequest.AssistantTurn.Item,
    ) {
      guard let json = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.heldMessagesJSON, in: metadata),
        let items = try? JSONValue.parse(json).arrayValue
      else { return }
      for record in items {
        guard let item = record["item"]?.objectValue ?? record.objectValue else { continue }
        records.append(
          OrderedOutputRecord(
            sequenceIndex: records.count,
            wireOrder: record["at"]?.intValue ?? fallbackOrder,
            item: item,
            source: source,
          ))
      }
    }

    for item in assistantTurn.items {
      switch item {
      case .reasoning(let reasoning, let plainText, let transcriptIndex):
        // Strict `canonicalOrigin` isolation: never replay foreign reasoning items.
        guard OpenAIReplayMetadata.matchesOrigin(reasoning.metadata, expectedOrigin: origin) else {
          continue
        }

        let wireOrder =
          OpenAIReplayMetadata.int(for: OpenAIReplayMetadata.outputOrder, in: reasoning.metadata) ?? transcriptIndex
        let encrypted =
          OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.encryptedContent, in: reasoning.metadata)
          ?? reasoning.signature.flatMap { String(data: $0, encoding: .utf8) }
        let hasEncodedInCore = !(encrypted?.isEmpty ?? true)

        if let encrypted, !encrypted.isEmpty {
          var itemObj = JSONObject()
          if let verbatim = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.itemJSON, in: reasoning.metadata),
            let parsed = try? JSONObject.parse(verbatim)
          {
            itemObj = parsed
          }
          itemObj["type"] = .string("reasoning")
          if itemObj["summary"]?.arrayValue == nil {
            if !plainText.isEmpty {
              itemObj["summary"] = .array([
                .object(["type": .string("summary_text"), "text": .string(plainText)])
              ])
            } else {
              itemObj["summary"] = .array([])
            }
          }
          itemObj["encrypted_content"] = .string(encrypted)

          records.append(
            OrderedOutputRecord(
              sequenceIndex: records.count,
              wireOrder: wireOrder,
              item: itemObj,
              source: item,
            ))
        }

        if wireExtension != nil {
          sameOriginReasonings.append(
            OpenAIReplayReasoningEntry(
              transcriptIndex: transcriptIndex,
              wireOrder: wireOrder,
              hasEncodedInCore: hasEncodedInCore,
              plainText: plainText,
              signature: reasoning.signature,
              metadata: OpenAIReplayMetadata.stringValues(in: reasoning.metadata),
              source: item,
            ))
        }

      case .response(let response, let plainText, let transcriptIndex):
        let sameOrigin = OpenAIReplayMetadata.matchesOrigin(response.metadata, expectedOrigin: origin)
        let baseOrder =
          OpenAIReplayMetadata.int(for: OpenAIReplayMetadata.outputOrder, in: response.metadata) ?? transcriptIndex

        if sameOrigin { appendHeldMessages(from: response.metadata, fallbackOrder: baseOrder, source: item) }

        let itemObj: JSONObject
        if sameOrigin,
          let verbatim = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.itemJSON, in: response.metadata),
          let parsed = try? JSONObject.parse(verbatim)
        {
          itemObj = parsed
        } else {
          guard !plainText.isEmpty else { continue }
          itemObj = [
            "type": .string("message"),
            "role": .string("assistant"),
            "content": .array([
              .object([
                "type": .string("output_text"),
                "text": .string(plainText),
              ])
            ]),
          ]
        }

        records.append(
          OrderedOutputRecord(
            sequenceIndex: records.count,
            wireOrder: baseOrder,
            item: itemObj,
            source: item,
          ))

      case .toolCall(let call, let transcriptIndex, let roundMetadata):
        let sameOrigin = OpenAIReplayMetadata.matchesOrigin(call.metadata, expectedOrigin: origin)
        var itemObj = JSONObject()
        if sameOrigin,
          let verbatim = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.itemJSON, in: call.metadata),
          let parsed = try? JSONObject.parse(verbatim)
        {
          itemObj = parsed
        }
        // A final snapshot can omit fields that were supplied by earlier deltas.
        let rawArgs =
          sameOrigin
          ? OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.rawArguments, in: call.metadata) : nil
        itemObj["type"] = .string("function_call")
        itemObj["call_id"] = .string(call.id)
        itemObj["name"] = .string(call.toolName)
        itemObj["arguments"] = .string(rawArgs ?? call.arguments.jsonString)
        let wireOrder =
          OpenAIReplayMetadata.int(for: OpenAIReplayMetadata.outputOrder, in: call.metadata) ?? transcriptIndex
        if let roundMetadata, OpenAIReplayMetadata.matchesOrigin(roundMetadata, expectedOrigin: origin) {
          appendHeldMessages(from: roundMetadata, fallbackOrder: wireOrder, source: item)
        }
        records.append(
          OrderedOutputRecord(
            sequenceIndex: records.count,
            wireOrder: wireOrder,
            item: itemObj,
            source: item,
          ))
        if wireExtension != nil {
          replayToolCalls.append(
            OpenAIReplayToolCall(
              index: replayToolCalls.count,
              callID: call.id,
              toolName: call.toolName,
              isSameOrigin: sameOrigin,
              metadata: sameOrigin ? OpenAIReplayMetadata.stringValues(in: call.metadata) : [:],
            ))
        }

      case .data:
        // Responses (`store: false`) doesn't replay assistant media items; apps reuse media via Attachment.
        continue
      }
    }

    if let wireExtension {
      var payload = OpenAIReplayPayload(
        responsesItems: records.map {
          OpenAIResponsesReplayRecord(wireOrder: $0.wireOrder, item: $0.item, source: $0.source)
        }
      )
      let context = OpenAIReplayContext(
        wireProtocol: .responses,
        origin: origin,
        allowsReasoningReplay: assistantTurn.allowsReasoningReplay,
        sameOriginReasonings: sameOriginReasonings,
        toolCalls: replayToolCalls,
        hasReplayedAudioID: false,
      )
      wireExtension.base.encodeReplay(&payload, context: context)
      records = payload.responsesItems.enumerated().map { idx, record in
        OrderedOutputRecord(
          sequenceIndex: idx,
          wireOrder: record.wireOrder,
          item: record.item,
          source: record.source,
        )
      }
    }

    guard !records.isEmpty else { return [] }

    var trimmed = records.sorted { lhs, rhs in
      if lhs.wireOrder != rhs.wireOrder {
        return lhs.wireOrder < rhs.wireOrder
      }
      return lhs.sequenceIndex < rhs.sequenceIndex
    }
    // Strip any trailing dangling `reasoning` items with no following output message or function call.
    while let last = trimmed.last, case .reasoning = last.source {
      trimmed.removeLast()
    }

    return try trimmed.map { record -> JSONValue in
      try assistantTurn.validateReplay(
        record.item, from: record.source,
        imageType: "input_image", fileType: "input_file",
      )
      return .object(record.item)
    }
  }
}
