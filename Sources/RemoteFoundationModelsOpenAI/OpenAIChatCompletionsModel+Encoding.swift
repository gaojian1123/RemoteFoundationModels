import Foundation
import FoundationModels
import RemoteFoundationModelsCore

extension OpenAIChatCompletionsModel {
  // MARK: - Request Builder

  static func buildRequest(
    context: OpenAIRequestBuildContext,
    configuration: Executor.Configuration,
  ) throws -> OpenAIBuiltRequest {
    let options = configuration.options
    let bridged = context.bridged
    let turnControls = try TurnControls.decode(from: bridged.requestMetadata)

    let explicitMode = bridged.options.explicitToolCallingMode
    let effectiveChoice = try resolveToolChoice(
      explicitMode: explicitMode,
      turnChoice: turnControls?.toolChoice,
      enabledFunctions: Set(context.preparedSchemas.tools.map(\.name)),
    )

    var body = JSONObject()
    body["model"] = .string(configuration.id)

    let activeAudio = turnControls?.disablesAudio == true ? nil : options.audio
    if let audio = activeAudio {
      body["modalities"] = .array([.string("text"), .string("audio")])
      body["audio"] = .object([
        "voice": .string(audio.voice),
        "format": .string(audio.format.rawValue),
      ])
    }

    if let webSearch = options.webSearch, turnControls?.disablesWebSearch != true {
      body["web_search_options"] = .object(webSearch.encodeWire())
    }

    // Structured output wire format (reusing pre-encoded `PreparedGenerationSchema`).
    var jsonObjectInstruction: String?
    if let preparedOutput = context.preparedSchemas.output {
      switch preparedOutput.wireFormat {
      case .jsonSchema(let name, let schema, let strict):
        body["response_format"] = .object([
          "type": .string("json_schema"),
          "json_schema": .object([
            "name": .string(name),
            "strict": .bool(strict),
            "schema": .object(schema),
          ]),
        ])
      case .jsonObject(let promptInstruction):
        body["response_format"] = .object([
          "type": .string("json_object")
        ])
        jsonObjectInstruction = promptInstruction
      }
    }

    let messages = encodeMessages(
      from: bridged,
      origin: context.origin,
      reasoningDialect: options.reasoningReplay.dialect,
      audioReplay: options.audioReplay,
      jsonObjectInstruction: jsonObjectInstruction,
      wireExtension: configuration.wireExtension,
    )
    body["messages"] = .array(messages)

    // Chat Completions streaming audio supports only `pcm16`; container formats require unary delivery.
    let streamsResponse = activeAudio == nil || activeAudio?.format == .pcm16
    body["stream"] = .bool(streamsResponse)

    let usesExtension = configuration.wireExtension != nil
    if streamsResponse, usesExtension || options.compatibility.includesStreamUsage {
      body["stream_options"] = .object(["include_usage": .bool(true)])
    }

    // Token limit
    if let maxTokens = bridged.options.maximumResponseTokens {
      if !usesExtension && options.compatibility.usesLegacyMaxTokens {
        body["max_tokens"] = .integer(Int64(maxTokens))
      } else {
        body["max_completion_tokens"] = .integer(Int64(maxTokens))
      }
    }

    // Temperature & sampling
    if let temperature = bridged.options.sampling.temperature {
      body["temperature"] = .double(temperature)
    }
    if let topP = bridged.options.sampling.topP {
      body["top_p"] = .double(topP)
    }
    if let seed = bridged.options.sampling.seed {
      body["seed"] = .integer(seed)
    }

    // Reasoning effort (whitespace-trimmed by `BridgedGenerationRequest`)
    if let effort = bridged.options.reasoningEffort {
      body["reasoning_effort"] = .string(effort)
    }

    // Tools (reusing pre-encoded `PreparedTurnSchemas.tools`)
    if explicitMode != .disallowed, !context.preparedSchemas.tools.isEmpty {
      var wireTools: [JSONValue] = []
      wireTools.reserveCapacity(context.preparedSchemas.tools.count)
      for tool in context.preparedSchemas.tools {
        var fnObj = JSONObject()
        fnObj["name"] = .string(tool.name)
        fnObj["description"] = .string(tool.description)
        fnObj["parameters"] = .object(tool.parameters.wireSchema)
        if context.schemaPolicy.toolEncoding.requiresStrictObjects {
          fnObj["strict"] = .bool(true)
        }
        wireTools.append(
          .object([
            "type": .string("function"),
            "function": .object(fnObj),
          ]))
      }
      body["tools"] = .array(wireTools)
      body["tool_choice"] = encodeToolChoice(effectiveChoice)

      if let parallel = options.tools.parallelToolCalls {
        body["parallel_tool_calls"] = .bool(parallel)
      }
    }

    return OpenAIBuiltRequest(
      body: body,
      allowedFunctionNames: allowedFunctionNames(for: effectiveChoice),
    )
  }

  private static func allowedFunctionNames(for choice: TurnControls.ToolChoice) -> Set<String>? {
    switch choice {
    case .auto, .required:
      nil
    case .disallowed:
      []
    case .function(let name):
      [name]
    case .allowedTools(_, let functions):
      Set(functions)
    }
  }

  private static func resolveToolChoice(
    explicitMode: GenerationOptions.ToolCallingMode.Kind?,
    turnChoice: TurnControls.ToolChoice?,
    enabledFunctions: Set<String>,
  ) throws -> TurnControls.ToolChoice {
    if let turnChoice {
      let choiceMode: GenerationOptions.ToolCallingMode.Kind =
        switch turnChoice {
        case .disallowed: .disallowed
        case .required, .function, .allowedTools(mode: .required, _): .required
        case .auto, .allowedTools(mode: .auto, _): .allowed
        }
      try TurnControlsCoding.validateToolChoiceCompatibility(explicitMode: explicitMode, choiceMode: choiceMode)

      switch turnChoice {
      case .auto, .disallowed:
        break
      case .required:
        guard !enabledFunctions.isEmpty else {
          throw RemoteModelError.invalidRequest(
            message: "TurnControls.toolChoice (.required) requires at least one enabled function tool."
          )
        }
      case .function(let name):
        guard enabledFunctions.contains(name) else {
          throw RemoteModelError.invalidRequest(
            message: "TurnControls.toolChoice references an unenabled function tool."
          )
        }
      case .allowedTools(_, let functions):
        guard !functions.isEmpty else {
          throw RemoteModelError.invalidRequest(
            message: "TurnControls.toolChoice (.allowedTools) requires at least one function name."
          )
        }
        for name in functions where !enabledFunctions.contains(name) {
          throw RemoteModelError.invalidRequest(
            message: "TurnControls.toolChoice (.allowedTools) references an unenabled function tool."
          )
        }
      }
      return turnChoice
    }

    switch explicitMode {
    case .disallowed:
      return .disallowed
    case .required:
      return .required
    case .allowed, nil:
      return .auto
    @unknown default:
      return .auto
    }
  }

  private static func encodeToolChoice(_ choice: TurnControls.ToolChoice) -> JSONValue {
    switch choice {
    case .auto:
      return .string("auto")
    case .required:
      return .string("required")
    case .disallowed:
      return .string("none")
    case .function(let name):
      return .object([
        "type": .string("function"),
        "function": .object(["name": .string(name)]),
      ])
    case .allowedTools(let mode, let functions):
      return .object([
        "type": .string("allowed_tools"),
        "allowed_tools": .object([
          "mode": .string(mode.rawValue),
          "tools": .array(
            functions.map { name in
              .object(["type": .string("function"), "function": .object(["name": .string(name)])])
            }),
        ]),
      ])
    }
  }

  // MARK: - Transcript Encoding

  private static func encodeMessages(
    from bridged: BridgedGenerationRequest,
    origin: String,
    reasoningDialect: ReasoningDialect?,
    audioReplay: AudioReplay,
    jsonObjectInstruction: String?,
    wireExtension: AnyOpenAICompatibleExtension?,
  ) -> [JSONValue] {
    var messages: [JSONValue] = []
    messages.reserveCapacity(bridged.turns.count + (jsonObjectInstruction == nil ? 0 : 1))

    for turn in bridged.turns {
      switch turn {
      case .instructions(let text):
        messages.append(
          .object([
            "role": .string("system"),
            "content": .string(text),
          ]))

      case .prompt(let content):
        messages.append(
          .object([
            "role": .string("user"),
            "content": encodeContent(content),
          ]))

      case .assistant(let assistantTurn):
        if let msg = encodeAssistantTurn(
          assistantTurn,
          origin: origin,
          dialect: reasoningDialect,
          audioReplay: audioReplay,
          wireExtension: wireExtension,
        ) {
          messages.append(.object(msg))
        }

      case .toolOutput(let id, _, let content):
        messages.append(
          .object([
            "role": .string("tool"),
            "tool_call_id": .string(id),
            "content": encodeContent(content),
          ]))
      }
    }

    // Ensure OpenAI's `json_object` requirement ("messages must contain the word 'json'") is satisfied.
    if let jsonObjectInstruction {
      messages.insert(
        .object([
          "role": .string("system"),
          "content": .string(jsonObjectInstruction),
        ]),
        at: 0,
      )
    }

    return messages
  }

  private static func encodeContent(_ content: BridgedGenerationRequest.Content) -> JSONValue {
    content.fold(
      plainText: { .string($0) },
      multimodal: { .array($0) },
      textPart: { text in
        .object([
          "type": .string("text"),
          "text": .string(text),
        ])
      },
      imagePart: { image in
        .object([
          "type": .string("image_url"),
          "image_url": .object([
            "url": .string(image.dataURI)
          ]),
        ])
      },
      documentPart: { document in
        .object([
          "type": .string("file"),
          "file": .object([
            "filename": .string(document.filename),
            "file_data": .string(document.dataURI),
          ]),
        ])
      },
      audioPart: { audio in
        .object([
          "type": .string("input_audio"),
          "input_audio": .object([
            "data": .string(audio.base64String),
            "format": .string(audio.format.chatCompletionsFormat ?? audio.format.rawValue),
          ]),
        ])
      },
    )
  }

  private static func encodeAssistantTurn(
    _ turn: BridgedGenerationRequest.AssistantTurn,
    origin: String,
    dialect: ReasoningDialect?,
    audioReplay: AudioReplay,
    wireExtension: AnyOpenAICompatibleExtension?,
  ) -> JSONObject? {
    var joinedText = turn.joinedResponseText
    let toolCalls = turn.toolCalls

    // Resolve optional same-origin unexpired server audio ID or transcript fallback from historical audio entries.
    var replayedAudioID: String?
    var fallbackAudioTranscripts: [String] = []
    let nowEpoch = Date().timeIntervalSince1970
    for dataEntry in turn.dataEntries {
      guard let meta = dataEntry.metadataObject else { continue }
      if let transcript = meta["transcript"]?.stringValue, !transcript.isEmpty {
        fallbackAudioTranscripts.append(transcript)
      }
      if audioReplay == .serverIDWhenUnexpired,
        meta[OpenAIReplayMetadata.origin]?.stringValue == origin,
        meta[OpenAIReplayMetadata.wireKind]?.stringValue == "chat_audio",
        let id = meta["audioID"]?.stringValue, !id.isEmpty
      {
        let expiresAt = meta["expiresAt"]?.doubleValue
        if expiresAt == nil || nowEpoch < (expiresAt ?? 0) {
          replayedAudioID = id
        }
      }
    }
    if joinedText.isEmpty, !fallbackAudioTranscripts.isEmpty {
      joinedText = fallbackAudioTranscripts.joined(separator: "\n")
    }

    // Filter reasoning entries strictly by `canonicalOrigin`.
    let matchingOriginReasoning = turn.reasonings.filter { entry in
      OpenAIReplayMetadata.matchesOrigin(entry.metadata, expectedOrigin: origin)
    }

    if let wireExtension {
      return encodeAssistantTurnWithExtension(
        turn: turn,
        joinedText: joinedText,
        replayedAudioID: replayedAudioID,
        matchingOriginReasoning: matchingOriginReasoning,
        origin: origin,
        wireExtension: wireExtension,
      )
    }

    var msg = JSONObject()
    msg["role"] = .string("assistant")

    // Aggregate same-origin reasoning fields.
    var reasoningContentParts: [String] = []
    var reasoningTextParts: [String] = []
    var reasoningDetailsValues: [JSONValue] = []
    var taggedVerbatimParts: [String] = []
    var messageThoughtSignature: String?
    var detectedDialect: ReasoningDialect?

    for entry in matchingOriginReasoning {
      if let rc = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.reasoningContent, in: entry.metadata) {
        reasoningContentParts.append(rc)
        detectedDialect = detectedDialect ?? .reasoningContent
      }
      if let rt = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.reasoningText, in: entry.metadata) {
        reasoningTextParts.append(rt)
        detectedDialect = detectedDialect ?? .reasoning
      }
      if let detailsJSON = OpenAIReplayMetadata.string(
        for: OpenAIReplayMetadata.reasoningDetailsJSON,
        in: entry.metadata,
      ),
        let parsed = try? JSONValue.parse(detailsJSON),
        case .array(let items) = parsed
      {
        reasoningDetailsValues.append(contentsOf: OpenRouterReasoningDetailsMerger.filteredForReplay(items))
        detectedDialect = detectedDialect ?? .reasoning
      }
      if let verbatim = OpenAIReplayMetadata.string(
        for: OpenAIReplayMetadata.taggedReasoningVerbatim,
        in: entry.metadata,
      ) {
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

    let effectiveDialect = dialect == .auto ? detectedDialect : dialect

    // A tagged block can precede structured reasoning in the same streamed message.
    let finalContent: String
    if dialect == .auto, !taggedVerbatimParts.isEmpty {
      let prefix = taggedVerbatimParts.joined(separator: "\n")
      finalContent = joinedText.isEmpty ? prefix : "\(prefix)\n\(joinedText)"
    } else {
      finalContent = joinedText
    }

    if let replayedAudioID, toolCalls.isEmpty {
      msg["audio"] = .object(["id": .string(replayedAudioID)])
    } else if finalContent.isEmpty && !toolCalls.isEmpty {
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
    case nil, .auto, .googleThoughtSignature:
      break
    case .reasoningContent:
      let combined =
        !reasoningContentParts.isEmpty
        ? reasoningContentParts.joined(separator: "\n")
        : reasoningTextParts.joined(separator: "\n")
      if !combined.isEmpty {
        msg["reasoning_content"] = .string(combined)
      }
    case .reasoning:
      let combined =
        !reasoningTextParts.isEmpty
        ? reasoningTextParts.joined(separator: "\n")
        : reasoningContentParts.joined(separator: "\n")
      if !combined.isEmpty {
        msg["reasoning"] = .string(combined)
      }
      if !reasoningDetailsValues.isEmpty {
        msg["reasoning_details"] = .array(reasoningDetailsValues)
      }
    }

    // A signature can accompany a textual reasoning dialect on the same message.
    let replaysSignatures = turn.allowsReasoningReplay && (dialect == .googleThoughtSignature || dialect == .auto)
    if replaysSignatures, toolCalls.isEmpty, let sig = messageThoughtSignature, !sig.isEmpty {
      msg["extra_content"] = ["google": ["thought_signature": .string(sig)]]
    }

    // Encode tool calls (with Gemini OpenAI-compat `extra_content.google.thought_signature` handling).
    if !toolCalls.isEmpty {
      var encodedCalls: [JSONValue] = []
      for (idx, call) in toolCalls.enumerated() {
        let callOriginMatches = OpenAIReplayMetadata.matchesOrigin(call.metadata, expectedOrigin: origin)
        let rawArgs: String
        if callOriginMatches,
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

        let callSig =
          callOriginMatches
          ? OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.googleThoughtSignature, in: call.metadata)
          : nil

        if replaysSignatures {
          if let sig = callSig ?? (idx == 0 ? messageThoughtSignature : nil), !sig.isEmpty {
            callObj["extra_content"] = ["google": ["thought_signature": .string(sig)]]
          } else if dialect == .googleThoughtSignature && idx == 0 {
            callObj["extra_content"] = ["google": ["thought_signature": "skip_thought_signature_validator"]]
          }
        }

        encodedCalls.append(.object(callObj))
      }
      msg["tool_calls"] = .array(encodedCalls)
    }

    return msg
  }

  private static func encodeAssistantTurnWithExtension(
    turn: BridgedGenerationRequest.AssistantTurn,
    joinedText: String,
    replayedAudioID: String?,
    matchingOriginReasoning: [Transcript.Reasoning],
    origin: String,
    wireExtension: AnyOpenAICompatibleExtension,
  ) -> JSONObject? {
    let toolCalls = turn.toolCalls
    var baseMsg = JSONObject()
    baseMsg["role"] = .string("assistant")

    var replayToolCalls: [OpenAIReplayToolCall] = []
    if !toolCalls.isEmpty {
      var encodedCalls: [JSONValue] = []
      encodedCalls.reserveCapacity(toolCalls.count)
      replayToolCalls.reserveCapacity(toolCalls.count)
      for (idx, call) in toolCalls.enumerated() {
        let sameOrigin = OpenAIReplayMetadata.matchesOrigin(call.metadata, expectedOrigin: origin)
        let rawArgs: String
        if sameOrigin,
          let saved = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.rawArguments, in: call.metadata)
        {
          rawArgs = saved
        } else {
          rawArgs = call.arguments.jsonString
        }
        encodedCalls.append(
          .object([
            "id": .string(call.id),
            "type": .string("function"),
            "function": .object([
              "name": .string(call.toolName),
              "arguments": .string(rawArgs),
            ]),
          ]))
        replayToolCalls.append(
          OpenAIReplayToolCall(
            index: idx,
            callID: call.id,
            toolName: call.toolName,
            isSameOrigin: sameOrigin,
            metadata: sameOrigin ? OpenAIReplayMetadata.stringValues(in: call.metadata) : [:],
          ))
      }
      baseMsg["tool_calls"] = .array(encodedCalls)
    }

    let sameOriginReasonings = matchingOriginReasoning.map { entry in
      let plainText = entry.segments.compactMap { segment -> String? in
        if case .text(let part) = segment { return part.content }
        return nil
      }.joined()
      return OpenAIReplayReasoningEntry(
        plainText: plainText,
        signature: entry.signature,
        metadata: OpenAIReplayMetadata.stringValues(in: entry.metadata),
      )
    }

    var payload = OpenAIReplayPayload(chatAssistantMessage: baseMsg)
    let context = OpenAIReplayContext(
      wireProtocol: .chatCompletions,
      origin: origin,
      allowsReasoningReplay: turn.allowsReasoningReplay,
      sameOriginReasonings: sameOriginReasonings,
      toolCalls: replayToolCalls,
      hasReplayedAudioID: replayedAudioID != nil,
    )
    wireExtension.base.encodeReplay(&payload, context: context)

    var msg = payload.chatAssistantMessage ?? baseMsg
    let finalContent: String
    if let prefix = payload.chatContentPrefix, !prefix.isEmpty {
      finalContent = joinedText.isEmpty ? prefix : "\(prefix)\n\(joinedText)"
    } else {
      finalContent = joinedText
    }

    if let replayedAudioID, toolCalls.isEmpty {
      msg["audio"] = .object(["id": .string(replayedAudioID)])
    } else if finalContent.isEmpty && !toolCalls.isEmpty {
      msg["content"] = .null
    } else if !finalContent.isEmpty {
      msg["content"] = .string(finalContent)
    } else if !payload.hasReplayedReasoning && matchingOriginReasoning.isEmpty {
      return nil
    } else {
      msg["content"] = .string("")
    }

    return msg
  }
}
