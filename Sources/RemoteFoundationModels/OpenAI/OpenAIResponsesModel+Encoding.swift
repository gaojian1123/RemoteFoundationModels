import Foundation
import FoundationModels

extension OpenAIResponsesModel {
  // MARK: - Request Builder

  static func buildRequest(
    context: OpenAIRequestBuildContext,
    configuration: Executor.Configuration,
  ) throws -> HTTPRequest {
    let options = configuration.options
    let bridged = context.bridged
    let schemaEncoding = options.schemaEncoding.preparedEncoding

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

    if options.storagePolicy == .notStored && options.includesEncryptedReasoning {
      body["include"] = .array([.string("reasoning.encrypted_content")])
    }

    // Structured output wire format (reusing pre-encoded `PreparedGenerationSchema`).
    var jsonObjectInstruction: String?
    if let preparedOutput = context.preparedSchemas.output {
      switch preparedOutput.wireFormat(for: schemaEncoding) {
      case .jsonSchema(let name, let schema):
        body["text"] = .object([
          "format": .object([
            "type": .string("json_schema"),
            "name": .string(name),
            "strict": .bool(true),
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

    let inputItems = encodeInput(from: bridged, origin: context.origin, options: options)
    if let instructions = bridged.joinedInstructions(appending: jsonObjectInstruction), !instructions.isEmpty {
      body["instructions"] = .string(instructions)
    }
    body["input"] = .array(inputItems)
    body["stream"] = .bool(true)

    if let maxTokens = bridged.options.maximumResponseTokens {
      body["max_output_tokens"] = .integer(Int64(maxTokens))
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

    if let activeTools = bridged.options.activeTools {
      var wireTools: [JSONValue] = []
      wireTools.reserveCapacity(context.preparedSchemas.tools.count)
      for tool in context.preparedSchemas.tools {
        var toolObj = JSONObject()
        toolObj["type"] = .string("function")
        toolObj["name"] = .string(tool.name)
        toolObj["description"] = .string(tool.description)
        toolObj["parameters"] = .object(tool.parameters.wireSchema(for: schemaEncoding))
        // CRITICAL: OpenAI Responses defaults omitted `strict` to `true`, so explicitly pass `false`
        // when operating in non-strict mode!
        toolObj["strict"] = .bool(options.usesStrictToolSchemas)
        wireTools.append(.object(toolObj))
      }
      body["tools"] = .array(wireTools)

      switch activeTools.choice {
      case .required:
        body["tool_choice"] = .string("required")
      case .allowed:
        body["tool_choice"] = .string("auto")
      }

      if let parallel = options.parallelToolCalls {
        body["parallel_tool_calls"] = .bool(parallel)
      }
    }

    let headers = try context.authHeaders.mergedRequestHeaders(
      defaults: [
        ("Accept", "text/event-stream")
      ],
      extraHeaders: options.extraHeaders,
      requiredHeaders: [
        ("Content-Type", "application/json")
      ],
    )

    return HTTPRequest(
      method: "POST",
      url: context.endpointURL,
      headers: headers,
      body: body.encodedData(),
      timeout: options.requestTimeout,
      sensitiveHeaderNames: context.authHeaders.sensitiveHeaderNames,
    )
  }

  // MARK: - Transcript Encoding & Ordered Replay

  private struct OrderedOutputRecord {
    var sequenceIndex: Int
    var wireOrder: Int
    var item: JSONObject
    var isReasoning: Bool
  }

  private static func encodeInput(
    from bridged: BridgedGenerationRequest,
    origin: String,
    options: OpenAIResponsesOptions,
  ) -> [JSONValue] {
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
        let encodedItems = encodeAssistantTurn(assistantTurn, origin: origin, options: options)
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

    return inputItems
  }

  private static func encodeInputContentParts(_ content: BridgedGenerationRequest.Content) -> [JSONValue] {
    content.mapParts(
      emptyTextFallback: true,
      text: { .object(["type": .string("input_text"), "text": .string($0)]) },
      image: { .object(["type": .string("input_image"), "image_url": .string($0.dataURI)]) },
      pdf: { encodePDFPart($0) },
    )
  }

  private static func encodePDFPart(_ pdfData: Data) -> JSONValue {
    .object([
      "type": .string("input_file"),
      "filename": .string("document.pdf"),
      "file_data": .string("data:application/pdf;base64,\(pdfData.base64EncodedString())"),
    ])
  }

  private static func encodeAssistantTurn(
    _ assistantTurn: BridgedGenerationRequest.AssistantTurn,
    origin: String,
    options: OpenAIResponsesOptions,
  ) -> [JSONValue] {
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
      if !options.replaysItemIDs {
        item.removeValue(forKey: "id")
      }
      return .object(item)
    }
  }
}
