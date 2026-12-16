import Foundation
import FoundationModels

enum GeminiStepMetadata {
  static let key = "gemini.steps"
}

/// Translates a pre-normalized `BridgedGenerationRequest` and `PreparedTurnSchemas` into a
/// deterministic insertion-ordered Gemini Interactions API wire JSON body.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
enum GeminiTranscriptEncoder {
  private struct SequencedStep {
    var turnGroup: Int
    var at: Int
    var fallbackOrder: Int
    var step: JSONObject
  }

  static func encode(
    bridged: BridgedGenerationRequest,
    schemas: PreparedTurnSchemas,
    modelID: String,
    options: GeminiInteractionsOptions,
    expectedOrigin: String,
    continuationToken: String? = nil,
  ) -> JSONObject {
    let schemaEncoding = options.schemaEncoding.preparedEncoding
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
          contentsOf: encodeAssistantTurn(
            assistantTurn,
            expectedOrigin: expectedOrigin,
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

    if let systemInstruction = bridged.instructions {
      body["system_instruction"] = .string(systemInstruction)
    }

    body["input"] = .array(steps.map { .object($0) })

    if schemas.hasTools {
      let encodedTools = schemas.tools.map { tool -> JSONValue in
        let paramsSchema = tool.parameters.wireSchema(for: schemaEncoding)
        // Never emit `strict` or `parallel_tool_calls` for Gemini Interactions.
        return .object(
          JSONObject([
            ("type", .string("function")),
            ("name", .string(tool.name)),
            ("description", .string(tool.description)),
            ("parameters", .object(paramsSchema)),
          ]))
      }
      body["tools"] = .array(encodedTools)
    }

    let generationConfig = buildGenerationConfig(
      requestOptions: bridged.options,
      options: options,
    )
    if !generationConfig.isEmpty {
      body["generation_config"] = .object(generationConfig)
    }

    if let outputSchema = schemas.output {
      let schemaObject = outputSchema.wireSchema(for: schemaEncoding)
      body["response_format"] = .object(
        JSONObject([
          ("type", .string("text")),
          ("mime_type", .string("application/json")),
          ("schema", .object(schemaObject)),
        ]))
    }

    return body
  }

  // MARK: - Assistant Turn Reconstruction & Ordering

  private static func encodeAssistantTurn(
    _ assistantTurn: BridgedGenerationRequest.AssistantTurn,
    expectedOrigin: String,
  ) -> [JSONObject] {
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

    for item in assistantTurn.items {
      switch item {
      case .reasoning(let reasoning, _, _):
        guard
          let record = extractStepRecord(
            from: reasoning.metadata[GeminiStepMetadata.key],
            expectedOrigin: expectedOrigin,
          )
        else {
          // Canonical origin isolation: never replay foreign or untagged reasoning.
          continue
        }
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

      case .response(let response, let entryText, _):
        if let record = extractStepRecord(
          from: response.metadata[GeminiStepMetadata.key],
          expectedOrigin: expectedOrigin,
        ), !record.steps.isEmpty {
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

      case .toolCall(let call, _):
        if let record = extractStepRecord(
          from: call.metadata[GeminiStepMetadata.key],
          expectedOrigin: expectedOrigin,
        ), !record.steps.isEmpty {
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
    expectedOrigin: String,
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

  // MARK: - Content Block & Generation Config Builders

  private static func contentBlocks(
    from content: BridgedGenerationRequest.Content,
    imageResolution: GeminiImageResolution,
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
      pdf: { pdfData in
        .object(
          JSONObject([
            ("type", .string("document")),
            ("mime_type", .string("application/pdf")),
            ("data", .string(pdfData.base64EncodedString())),
          ]))
      },
    )
  }

  private static func buildGenerationConfig(
    requestOptions: BridgedGenerationRequest.Options,
    options: GeminiInteractionsOptions,
  ) -> JSONObject {
    var config = JSONObject()

    if let thinkingLevel = requestOptions.reasoningEffort {
      config["thinking_level"] = .string(thinkingLevel)
    }

    config["thinking_summaries"] = .string(options.thinkingSummaries.rawValue)

    if let maxTokens = requestOptions.maximumResponseTokens {
      config["max_output_tokens"] = .integer(Int64(maxTokens))
    }

    if let activeTools = requestOptions.activeTools {
      switch activeTools.choice {
      case .required:
        config["tool_choice"] = .string("any")
      case .allowed:
        config["tool_choice"] = .string("auto")
      }
    }

    if options.streamFunctionCallArguments {
      config["stream_function_call_arguments"] = .bool(true)
    }

    if options.sendsDeprecatedSamplingParameters {
      if let temperature = requestOptions.sampling.temperature {
        config["temperature"] = .double(temperature)
      }
      if let topK = requestOptions.sampling.topK {
        config["top_k"] = .integer(Int64(topK))
      }
      if let topP = requestOptions.sampling.topP {
        config["top_p"] = .double(topP)
      }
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
