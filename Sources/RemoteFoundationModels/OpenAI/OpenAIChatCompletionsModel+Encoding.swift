import Foundation
import FoundationModels

extension OpenAIChatCompletionsModel {
  // MARK: - Request Builder

  func buildRequest(context: OpenAIRequestBuildContext) throws -> OpenAIBuiltRequest {
    let options = configuration.options
    let caps = context.capabilities
    let bridged = context.bridged
    let sendTools = bridged.options.hasActiveTools
    let useStreaming = !(sendTools && caps.toolStreaming == .nonStreamingTools)

    var body = JSONObject()
    body["model"] = .string(configuration.modelID)

    // Structured output wire format (reusing pre-encoded `PreparedGenerationSchema`).
    var tier3Instruction: String?
    if let preparedOutput = context.preparedSchemas.output, let tier = context.structuredTier {
      switch preparedOutput.wireFormat(for: tier) {
      case .jsonSchema(let name, let schema):
        body["response_format"] = .object([
          "type": .string("json_schema"),
          "json_schema": .object([
            "name": .string(name),
            "strict": .bool(true),
            "schema": .object(schema),
          ]),
        ])
      case .jsonObject(_, let promptInstruction):
        body["response_format"] = .object([
          "type": .string("json_object")
        ])
        tier3Instruction = promptInstruction
      }
    }

    let messages = encodeMessages(
      from: bridged,
      origin: context.origin,
      tier3Instruction: tier3Instruction,
    )
    body["messages"] = .array(messages)
    body["stream"] = .bool(useStreaming)

    var sentStreamOptions = false
    if useStreaming && caps.streamUsage == .includeUsage {
      body["stream_options"] = .object(["include_usage": .bool(true)])
      sentStreamOptions = true
    }

    // Token limit
    var sentMaxCompletionTokens = false
    if let maxTokens = bridged.options.maximumResponseTokens {
      if caps.usesLegacyMaxTokens {
        body["max_tokens"] = .integer(Int64(maxTokens))
      } else {
        body["max_completion_tokens"] = .integer(Int64(maxTokens))
        sentMaxCompletionTokens = true
      }
    }

    // Temperature & sampling
    var sentTemperature = false
    if !caps.omitsTemperature, let temperature = bridged.options.sampling.temperature {
      body["temperature"] = .double(temperature)
      sentTemperature = true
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
    var sentStrictTools = false
    var sentParallelToolCalls = false
    var sentNonAutoToolChoice = false
    var sentToolStream = false

    if let activeTools = bridged.options.activeTools {
      let useStrict = caps.toolCalling == .nativeStrict
      var wireTools: [JSONValue] = []
      wireTools.reserveCapacity(context.preparedSchemas.tools.count)
      for tool in context.preparedSchemas.tools {
        var fnObj = JSONObject()
        fnObj["name"] = .string(tool.name)
        fnObj["description"] = .string(tool.description)
        fnObj["parameters"] = .object(tool.parameters.strictSchema)
        if useStrict {
          fnObj["strict"] = .bool(true)
          sentStrictTools = true
        }
        wireTools.append(
          .object([
            "type": .string("function"),
            "function": .object(fnObj),
          ]))
      }
      body["tools"] = .array(wireTools)

      switch activeTools.choice {
      case .required:
        if caps.avoidsNonAutoToolChoice {
          body["tool_choice"] = .string("auto")
        } else {
          body["tool_choice"] = .string("required")
          sentNonAutoToolChoice = true
        }
      case .allowed:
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

    var headers: [String: String] = [
      "Content-Type": "application/json",
      "Accept": useStreaming ? "text/event-stream" : "application/json",
    ]
    for (k, v) in options.extraHeaders {
      headers[k] = v
    }
    for (k, v) in context.authHeaders.headers {
      headers[k] = v
    }

    let httpRequest = HTTPRequest(
      method: "POST",
      url: context.endpointURL,
      headers: headers,
      body: body.encodedData(),
      timeout: options.requestTimeout,
      sensitiveHeaderNames: context.authHeaders.sensitiveHeaderNames,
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
      structuredTier: context.structuredTier,
      allowsPortableSchemaFallback: options.allowsPortableSchemaFallback,
      allowsJSONObjectFallback: options.allowsJSONObjectFallback,
    )

    return OpenAIBuiltRequest(
      httpRequest: httpRequest,
      sseIdleTimeout: useStreaming ? options.sseIdleTimeout : nil,
      features: features,
    )
  }

  // MARK: - Transcript Encoding

  private func encodeMessages(
    from bridged: BridgedGenerationRequest,
    origin: String,
    tier3Instruction: String?,
  ) -> [JSONValue] {
    var messages: [JSONValue] = []
    messages.reserveCapacity(bridged.turns.count + (tier3Instruction == nil ? 0 : 1))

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
        if let msg = encodeAssistantTurn(assistantTurn, origin: origin) {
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

    // Ensure OpenAI's `json_object` requirement ("messages must contain the word 'json'") is satisfied in Tier 3.
    if let tier3Instruction {
      messages.insert(
        .object([
          "role": .string("system"),
          "content": .string(tier3Instruction),
        ]),
        at: 0,
      )
    }

    return messages
  }

  private func encodeContent(_ content: BridgedGenerationRequest.Content) -> JSONValue {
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
      pdfPart: { pdfData in
        .object([
          "type": .string("file"),
          "file": .object([
            "filename": .string("document.pdf"),
            "file_data": .string("data:application/pdf;base64,\(pdfData.base64EncodedString())"),
          ]),
        ])
      },
    )
  }

  private func encodeAssistantTurn(
    _ turn: BridgedGenerationRequest.AssistantTurn,
    origin: String,
  ) -> JSONObject? {
    let dialect = configuration.options.reasoningDialect
    let joinedText = turn.joinedResponseText
    let toolCalls = turn.toolCalls

    // Filter reasoning entries strictly by `canonicalOrigin`.
    let matchingOriginReasoning = turn.reasonings.filter { entry in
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

    if finalContent.isEmpty && !toolCalls.isEmpty {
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
    case .googleThoughtSignature:
      if toolCalls.isEmpty, let sig = messageThoughtSignature, !sig.isEmpty {
        msg["extra_content"] = .object([
          "google": .object([
            "thought_signature": .string(sig)
          ])
        ])
      }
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

        if dialect == .googleThoughtSignature || (dialect == .auto && callSig != nil) {
          if let sig = callSig ?? (idx == 0 ? messageThoughtSignature : nil), !sig.isEmpty {
            callObj["extra_content"] = .object([
              "google": .object([
                "thought_signature": .string(sig)
              ])
            ])
          } else if dialect == .googleThoughtSignature && idx == 0 {
            // Substitute validator bypass sentinel when replaying foreign-origin tool calls.
            callObj["extra_content"] = .object([
              "google": .object([
                "thought_signature": .string("skip_thought_signature_validator")
              ])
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
