import Foundation
import FoundationModels

struct AnthropicRequestEncoder {
  let schemas: PreparedTurnSchemas
  let transcript: Transcript

  func encode(
    _ request: BridgedGenerationRequest,
    configuration: AnthropicMessagesModel.Executor.Configuration,
    origin: String,
  ) throws -> JSONObject {
    let options = configuration.options
    let limit = request.options.maximumResponseTokens ?? options.defaultMaxTokens
    guard limit > 0 else {
      throw RemoteModelError.incompatibleEndpoint(message: "Messages generation requires positive max_tokens.")
    }
    var body: JSONObject = [
      "model": .string(configuration.modelID), "stream": true, "max_tokens": .integer(Int64(limit)),
      "messages": .array(try messages(request.turns, origin: origin)),
    ]
    let instructions = request.instructions.flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 }
    if let instructions { body["system"] = .string(instructions) }
    switch options.promptCaching {
    case .automatic(let ttl):
      body["cache_control"] = ["type": "ephemeral", "ttl": .string(ttl.rawValue)]
    case .systemPrefix(let ttl):
      if let instructions {
        body["system"] = [
          [
            "type": "text", "text": .string(instructions),
            "cache_control": ["type": "ephemeral", "ttl": .string(ttl.rawValue)],
          ]
        ]
      }
    case nil: break
    }
    if options.apiVersion == .v20230601 {
      let sampling = request.options.sampling
      if let temperature = sampling.temperature { body["temperature"] = .double(temperature) }
      if let topP = sampling.topP { body["top_p"] = .double(topP) }
      if let topK = sampling.topK { body["top_k"] = .integer(Int64(topK)) }
    }
    switch options.thinking {
    case .adaptive(let display):
      var thinking: JSONObject = ["type": "adaptive"]
      if let display { thinking["display"] = .string(display.rawValue) }
      body["thinking"] = .object(thinking)
    case .disabled:
      body["thinking"] = ["type": "disabled"]
    case nil: break
    }
    if let effort = request.options.reasoningEffort {
      body["output_config"] = ["effort": .string(effort)]
    }
    if let tools = request.options.activeTools {
      body["tool_choice"] = ["type": tools.choice == .required ? "any" : "auto"]
    }
    return body
  }

  func applyingSchemas(to base: JSONObject, portable: Bool, strictTools: Bool) -> JSONObject {
    func wire(_ schema: PreparedGenerationSchema) -> JSONValue {
      let projected = schema.anthropicSchema
      return .object(portable ? PreparedGenerationSchema.makePortableNode(projected) : projected)
    }
    var body = base
    if let output = schemas.output {
      var config = body["output_config"]?.objectValue ?? JSONObject()
      config["format"] = ["type": "json_schema", "schema": wire(output)]
      body["output_config"] = .object(config)
    }
    if schemas.hasTools {
      body["tools"] = .array(
        schemas.tools.map { tool in
          var definition: JSONObject = [
            "name": .string(tool.name), "description": .string(tool.description), "input_schema": wire(tool.parameters),
          ]
          if strictTools { definition["strict"] = true }
          return .object(definition)
        })
    }
    return body
  }

  private func messages(_ turns: [BridgedGenerationRequest.Turn], origin: String) throws -> [JSONValue] {
    var messages: [JSONValue] = []
    var results: [JSONValue] = []
    var userParts: [JSONValue] = []
    func flushUser() {
      guard !results.isEmpty || !userParts.isEmpty else { return }
      messages.append(["role": "user", "content": .array(results + userParts)])
      results.removeAll()
      userParts.removeAll()
    }
    for turn in turns {
      switch turn {
      case .instructions: continue
      case .prompt(let content):
        let prompt = parts(content)
        guard !prompt.isEmpty else {
          throw LanguageModelError.unsupportedTranscriptContent(
            .init(unsupportedContent: [], debugDescription: "Messages requires a nonempty user prompt."))
        }
        userParts += prompt
      case .toolOutput(let id, _, let content):
        results.append(["type": "tool_result", "tool_use_id": .string(id), "content": .array(parts(content))])
      case .assistant(let assistant):
        let blocks = try assistantBlocks(assistant, origin: origin)
        if !blocks.isEmpty {
          flushUser()
          messages.append(["role": "assistant", "content": .array(blocks)])
        }
      }
    }
    flushUser()
    return messages
  }

  private func parts(_ content: BridgedGenerationRequest.Content) -> [JSONValue] {
    normalizedTextBlocks(
      content.mapParts(
        emptyTextFallback: false,
        text: { ["type": "text", "text": .string($0)] },
        image: {
          [
            "type": "image",
            "source": ["type": "base64", "media_type": .string($0.mimeType), "data": .string($0.base64String)],
          ]
        },
        pdf: {
          [
            "type": "document",
            "source": ["type": "base64", "media_type": "application/pdf", "data": .string($0.base64EncodedString())],
          ]
        },
      ))
  }

  /// Fold standalone separators into neighboring text, never into a signed or non-text block.
  private func normalizedTextBlocks(_ blocks: [JSONValue]) -> [JSONValue] {
    var result: [JSONValue] = []
    var whitespace = ""
    for block in blocks {
      guard block["type"] == "text", let text = block["text"]?.stringValue else {
        whitespace = ""
        result.append(block)
        continue
      }
      if text.allSatisfy(\.isWhitespace) {
        if let last = result.last, last["type"] == "text", let previous = last["text"]?.stringValue {
          result[result.count - 1] = ["type": "text", "text": .string(previous + text)]
        } else {
          whitespace += text
        }
      } else {
        result.append(["type": "text", "text": .string(whitespace + text)])
        whitespace = ""
      }
    }
    return result
  }

  private func assistantBlocks(
    _ assistant: BridgedGenerationRequest.AssistantTurn, origin: String,
  ) throws -> [JSONValue] {
    var blocks: [JSONValue] = []
    var indexed: [(index: Int, block: JSONValue)] = []
    var lastToolBatch: Int?
    var messageID: String?
    func flushIndexed() {
      blocks += indexed.sorted { $0.index < $1.index }.map(\.block)
      indexed.removeAll(keepingCapacity: true)
    }
    func startMessage(_ metadata: [String: GeneratedContent]) -> JSONObject? {
      let record = AnthropicBlockRecord.read(metadata, origin: origin)
      let nextID = record?["message"]?.stringValue
      if nextID != messageID { flushIndexed() }
      messageID = nextID
      return record
    }
    func append(_ block: JSONValue, record: JSONObject?) {
      if let index = record?["index"]?.intValue {
        indexed.append((index, block))
      } else {
        // Unannotated transcript items stay in place, outside the wire block ordering.
        flushIndexed()
        blocks.append(block)
      }
    }
    func appendTexts(_ parts: [JSONValue]) {
      for item in parts {
        guard let index = item["index"]?.intValue, let text = item["text"]?.stringValue else { continue }
        indexed.append((index, ["type": "text", "text": .string(text)]))
      }
    }
    for item in assistant.items {
      switch item {
      case .reasoning(let reasoning, _, _):
        guard let record = startMessage(reasoning.metadata),
          let block = record["block"]?.objectValue,
          block["type"] == "thinking" || block["type"] == "redacted_thinking"
        else { continue }
        append(.object(block), record: record)
      case .response(let response, let text, _):
        if !text.isEmpty {
          let record = startMessage(response.metadata)
          if let parts = record?["texts"]?.arrayValue, parts.compactMap({ $0["text"]?.stringValue }).joined() == text {
            appendTexts(parts)
          } else {
            append(["type": "text", "text": .string(text)], record: record)
          }
        }
      case .toolCall(let call, let batchIndex):
        let record = startMessage(call.metadata)
        if batchIndex != lastToolBatch {
          lastToolBatch = batchIndex
          // The first call carries the batch's text even when its own result was pruned.
          // Only the bridge's paired calls below are eligible for tool replay.
          if case .toolCalls(let batch) = transcript[transcript.startIndex + batchIndex], let first = batch.first {
            let batchRecord = first.id == call.id ? record : AnthropicBlockRecord.read(first.metadata, origin: origin)
            if let parts = batchRecord?["texts"]?.arrayValue { appendTexts(parts) }
          }
        }
        let input = try JSONObject.parse(call.arguments.jsonString)
        append(
          ["type": "tool_use", "id": .string(call.id), "name": .string(call.toolName), "input": .object(input)],
          record: record,
        )
      }
    }
    flushIndexed()
    return normalizedTextBlocks(blocks)
  }
}

enum AnthropicBlockRecord {
  static let key = "rfm.anthropic_block"

  static func metadata(
    origin: String, messageID: String, index: Int, reasoning: JSONObject? = nil, heldText: [Int: String] = [:],
  ) -> [String: any ConvertibleToGeneratedContent] {
    var record: JSONObject = [
      "origin": .string(origin), "message": .string(messageID), "index": .integer(Int64(index)),
    ]
    if let reasoning { record["block"] = .object(reasoning) }
    if !heldText.isEmpty {
      record["texts"] = .array(
        heldText.sorted { $0.key < $1.key }.map { index, text in
          ["index": .integer(Int64(index)), "text": .string(text)]
        })
    }
    return [key: record.encodedString()]
  }

  static func read(_ metadata: [String: GeneratedContent], origin: String) -> JSONObject? {
    guard let raw = try? metadata[key]?.value(String.self),
      let record = try? JSONObject.parse(raw), record["origin"]?.stringValue == origin
    else { return nil }
    return record
  }
}
