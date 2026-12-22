import Foundation
import FoundationModels

extension OpenAIResponsesModel {
  // MARK: - Request Builder

  static func buildRequestBody(
    context: OpenAIRequestBuildContext,
    configuration: Executor.Configuration,
  ) throws -> JSONObject {
    let options = configuration.options
    let bridged = context.bridged

    var body = JSONObject()
    body["model"] = .string(configuration.id)
    body["store"] = .bool(false)
    if options.requestsEncryptedReasoning {
      body["include"] = .array([.string("reasoning.encrypted_content")])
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

    let inputItems = try encodeInput(from: bridged, origin: context.origin)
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
        toolObj["parameters"] = .object(tool.parameters.wireSchema)
        // Omission lets Responses normalize compatible tools into strict mode.
        toolObj["strict"] = .bool(options.tools.schema.strict)
        wireTools.append(.object(toolObj))
      }
      body["tools"] = .array(wireTools)

      switch activeTools.choice {
      case .required:
        body["tool_choice"] = .string("required")
      case .allowed:
        body["tool_choice"] = .string("auto")
      }

      if let parallel = options.tools.parallelToolCalls {
        body["parallel_tool_calls"] = .bool(parallel)
      }
    }

    return body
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
        let encodedItems = try encodeAssistantTurn(assistantTurn, origin: origin)
        inputItems.append(contentsOf: encodedItems)

      case .toolOutput(let id, _, let content):
        let outputValue: JSONValue = content.fold(
          plainText: { .string($0) },
          multimodal: { .array($0) },
          textPart: { .object(["type": .string("input_text"), "text": .string($0)]) },
          imagePart: { .object(["type": .string("input_image"), "image_url": .string($0.dataURI)]) },
          documentPart: encodeDocument,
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
    )
  }

  private static func encodeDocument(_ document: InlineDocument) -> JSONValue {
    .object([
      "type": .string("input_file"),
      "filename": .string(document.filename),
      "file_data": .string(document.dataURI),
    ])
  }

  private static func encodeAssistantTurn(
    _ assistantTurn: BridgedGenerationRequest.AssistantTurn,
    origin: String,
  ) throws -> [JSONValue] {
    var records: [OrderedOutputRecord] = []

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

        let encrypted =
          OpenAIReplayMetadata.string(for: OpenAIReplayMetadata.encryptedContent, in: reasoning.metadata)
          ?? reasoning.signature.flatMap { String(data: $0, encoding: .utf8) }

        // Stateless replay requires non-empty `encrypted_content`.
        guard let encrypted, !encrypted.isEmpty else { continue }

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

        let wireOrder =
          OpenAIReplayMetadata.int(for: OpenAIReplayMetadata.outputOrder, in: reasoning.metadata) ?? transcriptIndex
        records.append(
          OrderedOutputRecord(
            sequenceIndex: records.count,
            wireOrder: wireOrder,
            item: itemObj,
            source: item,
          ))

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

    return try trimmed.map { record in
      try assistantTurn.validateReplay(
        record.item, from: record.source,
        imageType: "input_image", fileType: "input_file",
      )
      return .object(record.item)
    }
  }
}
