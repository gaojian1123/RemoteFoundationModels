import Foundation
import FoundationModels

extension OpenAIResponsesModel {
  // MARK: - Request Builder

  func buildRequest(context: OpenAIRequestBuildContext) throws -> OpenAIBuiltRequest {
    let options = configuration.options
    let caps = context.capabilities
    let bridged = context.bridged
    let sendTools = bridged.options.hasActiveTools
    let useStreaming = !(sendTools && caps.toolStreaming == .nonStreamingTools)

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

    // Structured output wire format (reusing pre-encoded `PreparedGenerationSchema`).
    var tier3Instruction: String?
    if let preparedOutput = context.preparedSchemas.output, let tier = context.structuredTier {
      switch preparedOutput.wireFormat(for: tier) {
      case .jsonSchema(let name, let schema):
        body["text"] = .object([
          "format": .object([
            "type": .string("json_schema"),
            "name": .string(name),
            "strict": .bool(true),
            "schema": .object(schema),
          ])
        ])
      case .jsonObject(_, let promptInstruction):
        body["text"] = .object([
          "format": .object([
            "type": .string("json_object")
          ])
        ])
        tier3Instruction = promptInstruction
      }
    }

    let encoded = encodeInput(from: bridged, origin: context.origin, caps: caps)
    if let instructions = bridged.joinedInstructions(appending: tier3Instruction), !instructions.isEmpty {
      body["instructions"] = .string(instructions)
    }
    body["input"] = .array(encoded.input)
    body["stream"] = .bool(useStreaming)

    if let maxTokens = bridged.options.maximumResponseTokens {
      body["max_output_tokens"] = .integer(Int64(maxTokens))
    }

    var sentTemperature = false
    if !caps.omitsTemperature, let temperature = bridged.options.sampling.temperature {
      body["temperature"] = .double(temperature)
      sentTemperature = true
    }
    if let topP = bridged.options.sampling.topP {
      body["top_p"] = .double(topP)
    }

    // Reasoning effort (whitespace-trimmed by `BridgedGenerationRequest`)
    if let effort = bridged.options.reasoningEffort {
      body["reasoning"] = .object(["effort": .string(effort)])
    }

    var sentStrictTools = false
    var sentParallelToolCalls = false
    var sentNonAutoToolChoice = false

    if let activeTools = bridged.options.activeTools {
      let useStrict = caps.toolCalling == .nativeStrict
      var wireTools: [JSONValue] = []
      wireTools.reserveCapacity(context.preparedSchemas.tools.count)
      for tool in context.preparedSchemas.tools {
        var toolObj = JSONObject()
        toolObj["type"] = .string("function")
        toolObj["name"] = .string(tool.name)
        toolObj["description"] = .string(tool.description)
        toolObj["parameters"] = .object(tool.parameters.strictSchema)
        // CRITICAL: OpenAI Responses defaults omitted `strict` to `true`, so explicitly pass `false`
        // when operating in non-strict mode!
        toolObj["strict"] = .bool(useStrict)
        if useStrict {
          sentStrictTools = true
        }
        wireTools.append(.object(toolObj))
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

  // MARK: - Transcript Encoding & Ordered Replay

  private struct EncodedInput {
    var input: [JSONValue]
    var sentReplayItemIDs: Bool
  }

  private struct OrderedOutputRecord {
    var sequenceIndex: Int
    var wireOrder: Int
    var item: JSONObject
    var isReasoning: Bool
  }

  private func encodeInput(
    from bridged: BridgedGenerationRequest,
    origin: String,
    caps: OpenAICompatibilityCapabilities,
  ) -> EncodedInput {
    var inputItems: [JSONValue] = []
    var sentReplayItemIDs = false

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
        let encodedItems = encodeAssistantTurn(
          assistantTurn,
          origin: origin,
          caps: caps,
          sentReplayItemIDs: &sentReplayItemIDs,
        )
        inputItems.append(contentsOf: encodedItems)

      case .toolOutput(let id, _, let content):
        let outputValue: JSONValue = content.fold(
          plainText: { .string($0) },
          multimodal: { .array($0) },
          textPart: { .object(["type": .string("input_text"), "text": .string($0)]) },
          imagePart: { .object(["type": .string("input_image"), "image_url": .string($0.dataURI)]) },
          pdfPart: { encodePDFPart($0) },
        )
        inputItems.append(
          .object([
            "type": .string("function_call_output"),
            "call_id": .string(id),
            "output": outputValue,
          ]))
      }
    }

    return EncodedInput(
      input: inputItems,
      sentReplayItemIDs: sentReplayItemIDs,
    )
  }

  private func encodeInputContentParts(_ content: BridgedGenerationRequest.Content) -> [JSONValue] {
    content.mapParts(
      emptyTextFallback: true,
      text: { .object(["type": .string("input_text"), "text": .string($0)]) },
      image: { .object(["type": .string("input_image"), "image_url": .string($0.dataURI)]) },
      pdf: { encodePDFPart($0) },
    )
  }

  private func encodePDFPart(_ pdfData: Data) -> JSONValue {
    .object([
      "type": .string("input_file"),
      "filename": .string("document.pdf"),
      "file_data": .string("data:application/pdf;base64,\(pdfData.base64EncodedString())"),
    ])
  }

  private func encodeAssistantTurn(
    _ assistantTurn: BridgedGenerationRequest.AssistantTurn,
    origin: String,
    caps: OpenAICompatibilityCapabilities,
    sentReplayItemIDs: inout Bool,
  ) -> [JSONValue] {
    let options = configuration.options
    var records: [OrderedOutputRecord] = []

    for item in assistantTurn.items {
      switch item {
      case .reasoning(let reasoning, let plainText, let transcriptIndex):
        // Strict `canonicalOrigin` isolation: never replay foreign reasoning items.
        guard OpenAIReplayMetadata.matchesOrigin(reasoning.metadata, expectedOrigin: origin) else {
          continue
        }

        let encrypted =
          OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.encryptedContent, in: reasoning.metadata)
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
          if !plainText.isEmpty {
            itemObj["summary"] = .array([
              .object(["type": .string("summary_text"), "text": .string(plainText)])
            ])
          } else {
            itemObj["summary"] = .array([])
          }
          if let encrypted, !encrypted.isEmpty {
            itemObj["encrypted_content"] = .string(encrypted)
          }
        }

        let wireOrder =
          OpenAIReplayMetadata.int(for: OpenAIReplayMetadata.outputOrder, in: reasoning.metadata) ?? transcriptIndex
        records.append(
          OrderedOutputRecord(
            sequenceIndex: records.count,
            wireOrder: wireOrder,
            item: itemObj,
            isReasoning: true,
          ))

      case .response(let response, let plainText, let transcriptIndex):
        let sameOrigin = OpenAIReplayMetadata.matchesOrigin(response.metadata, expectedOrigin: origin)
        let baseOrder =
          OpenAIReplayMetadata.int(for: OpenAIReplayMetadata.outputOrder, in: response.metadata) ?? transcriptIndex

        // Replay held commentary items (e.g. suppressed during structured generation) before final message.
        if sameOrigin,
          let heldJSON = OpenAIReplayMetadata.string(
            for: OpenAIReplayMetadata.heldCommentaryJSON,
            in: response.metadata,
          ),
          let parsed = try? JSONValue.parse(heldJSON),
          case .array(let commentaryItems) = parsed
        {
          for commentaryVal in commentaryItems {
            if case .object(let commentaryObj) = commentaryVal {
              records.append(
                OrderedOutputRecord(
                  sequenceIndex: records.count,
                  wireOrder: max(0, baseOrder - 1),
                  item: commentaryObj,
                  isReasoning: false,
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
            isReasoning: false,
          ))

      case .toolCall(let call, let transcriptIndex):
        let sameOrigin = OpenAIReplayMetadata.matchesOrigin(call.metadata, expectedOrigin: origin)
        let itemObj: JSONObject
        if sameOrigin,
          let verbatim = OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.itemJSON, in: call.metadata),
          let parsed = try? JSONObject.parse(verbatim)
        {
          itemObj = parsed
        } else {
          let rawArgs =
            (sameOrigin
              ? OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.rawArguments, in: call.metadata)
              : nil) ?? call.arguments.jsonString
          itemObj = [
            "type": .string("function_call"),
            "call_id": .string(call.id),
            "name": .string(call.toolName),
            "arguments": .string(rawArgs),
          ]
        }
        let wireOrder =
          OpenAIReplayMetadata.int(for: OpenAIReplayMetadata.outputOrder, in: call.metadata) ?? transcriptIndex
        records.append(
          OrderedOutputRecord(
            sequenceIndex: records.count,
            wireOrder: wireOrder,
            item: itemObj,
            isReasoning: false,
          ))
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
    while let last = trimmed.last, last.isReasoning {
      trimmed.removeLast()
    }

    return trimmed.map { record in
      var item = record.item
      if caps.stripsReplayItemIDs {
        item.removeValue(forKey: "id")
      } else if item["id"] != nil {
        sentReplayItemIDs = true
      }
      return .object(item)
    }
  }
}
