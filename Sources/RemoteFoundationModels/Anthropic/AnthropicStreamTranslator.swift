import Foundation
import FoundationModels

/// Assembles a single HTTP attempt so partial blocks cannot survive a retry.
final class AnthropicStreamTranslator {
  private struct Block {
    var raw: JSONObject
    var text = ""
    var signature = ""
    var arguments = ""
    var type: String? { raw["type"]?.stringValue }
  }

  private let sink: GenerationChannelSink
  private let origin: String
  private let output: PreparedGenerationSchema?
  private let enabledToolNames: Set<String>
  private let deferGuidedText: Bool
  private let usageObserver: TokenUsageObserver?
  private let turnID = UUID().uuidString
  private var active: [Int: Block] = [:]
  private var seen: Set<Int> = []
  private var nextBlock = 0
  private var tools: [(index: Int, block: Block)] = []
  private var textBlocks: [Int: String] = [:]
  private var stopReason: String?
  private var counts = JSONObject()
  private var thinkingTokens = 0

  init(
    sink: GenerationChannelSink, origin: String, schemas: PreparedTurnSchemas,
    usageObserver: TokenUsageObserver?,
  ) {
    self.sink = sink
    self.origin = origin
    self.output = schemas.output
    self.enabledToolNames = Set(schemas.tools.map(\.name))
    self.deferGuidedText = schemas.output != nil && schemas.hasTools
    self.usageObserver = usageObserver
  }

  func process(_ delivery: RemoteHTTPDelivery, attempt: RemoteHTTPAttempt) async throws {
    switch delivery {
    case .buffered(let response):
      guard let message = try? JSONObject.parse(response.body) else {
        throw RemoteModelError.streamInterrupted(message: "Invalid Messages JSON.")
      }
      if RemoteHTTPClient.isErrorEnvelope(message) {
        throw attempt.decodeEmbeddedError(from: message)
      }
      updateMessage(message)
      for (index, value) in (message["content"]?.arrayValue ?? []).enumerated() {
        try await start(index, raw: value.objectValue)
        try await stop(index)
      }
    case .sse(let events):
      var completed = false
      for try await event in events {
        try Task.checkCancellation()
        guard let payload = try? JSONObject.parse(event.data) else {
          throw RemoteModelError.streamInterrupted(message: "Invalid Messages SSE data.")
        }
        if RemoteHTTPClient.isErrorEnvelope(payload, event: event.event) {
          throw attempt.decodeEmbeddedError(from: payload, event: event.event)
        }
        let index = payload["index"]?.intValue ?? -1
        switch payload["type"]?.stringValue ?? event.event {
        case "message_start":
          guard let message = payload["message"]?.objectValue else {
            throw RemoteModelError.streamInterrupted(message: "Missing initial message.")
          }
          updateMessage(message)
        case "content_block_start":
          try await start(index, raw: payload["content_block"]?.objectValue)
        case "content_block_delta":
          try await append(index, delta: payload["delta"]?.objectValue)
        case "content_block_stop":
          try await stop(index)
        case "message_delta":
          updateMessage(payload)
        case "message_stop":
          updateMessage(payload)
          completed = true
        default: continue
        }
        if completed { break }
      }
      // A whole block can be missing even if every observed start has a matching stop.
      guard completed, active.isEmpty, nextBlock == seen.count else {
        throw RemoteModelError.streamInterrupted(message: "Messages stream ended before all blocks and message_stop.")
      }
    }
    try Task.checkCancellation()
    try await finish()
  }

  private func updateMessage(_ message: JSONObject) {
    if let reason = message["delta"]?["stop_reason"]?.stringValue ?? message["stop_reason"]?.stringValue {
      stopReason = reason
    }
    // message_delta counters are cumulative; absent fields retain their message_start values.
    if let usage = message["usage"]?.objectValue {
      for (key, value) in usage where !value.isNull { counts[key] = value }
      if let thinking = usage["output_tokens_details"]?["thinking_tokens"]?.intValue {
        thinkingTokens = thinking
      }
    }
  }

  private func start(_ index: Int, raw: JSONObject?) async throws {
    guard index >= 0, seen.insert(index).inserted, let raw, let type = raw["type"]?.stringValue else {
      throw RemoteModelError.streamInterrupted(message: "Missing or repeated Messages content block.")
    }
    var block = Block(raw: raw)
    switch type {
    case "text", "thinking":
      block.text = raw[type]?.stringValue ?? ""
      block.signature = raw["signature"]?.stringValue ?? ""
      await emit(block.text, type: type, index: index)
    case "redacted_thinking", "tool_use": break
    default:
      throw RemoteModelError.incompatibleEndpoint(message: "Unsupported Messages content block: \(type).")
    }
    active[index] = block
  }

  private func append(_ index: Int, delta: JSONObject?) async throws {
    guard let type = active[index]?.type, let delta else {
      throw RemoteModelError.streamInterrupted(message: "Messages delta outside a content block.")
    }
    switch (type, delta["type"]?.stringValue) {
    case ("text", "text_delta"), ("thinking", "thinking_delta"):
      guard let value = delta[type]?.stringValue else {
        throw RemoteModelError.streamInterrupted(message: "Missing Messages text delta.")
      }
      active[index]?.text.append(value)
      await emit(value, type: type, index: index)
    case ("thinking", "signature_delta"):
      guard let signature = delta["signature"]?.stringValue else {
        throw RemoteModelError.streamInterrupted(message: "Missing thinking signature delta.")
      }
      active[index]?.signature.append(signature)
    case ("tool_use", "input_json_delta"):
      guard let part = delta["partial_json"]?.stringValue else {
        throw RemoteModelError.streamInterrupted(message: "Missing partial tool input.")
      }
      active[index]?.arguments.append(part)
    default:
      throw RemoteModelError.streamInterrupted(message: "Unexpected Messages delta for \(type).")
    }
  }

  private func emit(_ value: String, type: String, index: Int) async {
    guard !value.isEmpty else { return }
    if type == "thinking" {
      await sink.appendReasoningText(value, entryID: "\(turnID)_\(index)")
    } else if !deferGuidedText, index == nextBlock {
      // FoundationModels returns the last response entry, not the concatenation of all entries.
      await sink.appendResponseText(value, entryID: turnID)
    }
  }

  private func stop(_ index: Int) async throws {
    guard let block = active.removeValue(forKey: index) else {
      throw RemoteModelError.streamInterrupted(message: "Messages block ended without a start.")
    }
    let entryID = "\(turnID)_\(index)"
    switch block.type {
    case "thinking", "redacted_thinking":
      var raw = block.raw
      if block.type == "thinking" {
        raw["thinking"] = .string(block.text)
        if !block.signature.isEmpty {
          raw["signature"] = .string(block.signature)
          await sink.updateReasoningSignature(Data(block.signature.utf8), entryID: entryID)
        }
      }
      await sink.updateReasoningMetadata(
        AnthropicBlockRecord.metadata(origin: origin, messageID: turnID, index: index, reasoning: raw),
        entryID: entryID,
      )
    case "tool_use":
      tools.append((index, block))
    case "text":
      textBlocks[index] = block.text
    default: break
    }

    // A gateway may start the next text block before the preceding block finishes.
    // Emit only the contiguous prefix, in the same order used by final validation.
    guard index == nextBlock else { return }
    nextBlock += 1
    while seen.contains(nextBlock) {
      if let pending = active[nextBlock] {
        if pending.type == "text" { await emit(pending.text, type: "text", index: nextBlock) }
        break
      }
      if let text = textBlocks[nextBlock] { await emit(text, type: "text", index: nextBlock) }
      nextBlock += 1
    }
  }

  private func usage() throws -> RemoteTokenUsage {
    func count(_ key: String) -> Int { max(0, counts[key]?.intValue ?? 0) }
    let cached = count("cache_read_input_tokens")
    let outputTokens = count("output_tokens")
    var inputTokens = 0
    for value in [count("input_tokens"), count("cache_creation_input_tokens"), cached] {
      guard value <= Int.max - inputTokens - outputTokens else {
        throw RemoteModelError.streamInterrupted(message: "Invalid Messages token counts.")
      }
      inputTokens += value
    }
    return RemoteTokenUsage(
      inputTokens: inputTokens, outputTokens: outputTokens, cachedInputTokens: cached,
      reasoningTokens: thinkingTokens,
    )
  }

  private func finish() async throws {
    guard let stopReason else {
      throw RemoteModelError.streamInterrupted(message: "Missing Messages stop_reason.")
    }
    let usage = try usage()
    sink.notifyUsageObserver(usage, observer: usageObserver)
    let text = textBlocks.sorted { $0.key < $1.key }.map(\.value).joined()
    switch stopReason {
    case "end_turn", "stop_sequence":
      guard tools.isEmpty else {
        throw RemoteModelError.streamInterrupted(message: "Unexpected tool blocks at \(stopReason).")
      }
      if let output {
        let validated = try output.validateOutput(text)
        if deferGuidedText {
          await sink.appendResponseText(validated, entryID: turnID, tokenCount: max(1, usage.outputTokens))
        }
      }
    case "tool_use":
      try await emitTools()
    case "refusal":
      throw LanguageModelError.refusal(.init(explanation: text, debugDescription: "Messages request refused."))
    case "max_tokens":
      if output != nil {
        throw GeneratedContent.ParsingError(rawContent: text, debugDescription: "Messages reached max_tokens.")
      }
      guard tools.isEmpty, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw RemoteModelError.streamInterrupted(message: "Messages truncated without a usable text response.")
      }
    case "model_context_window_exceeded":
      throw LanguageModelError.contextSizeExceeded(
        .init(contextSize: 0, tokenCount: usage.totalTokens, debugDescription: "Messages context window exceeded."))
    case "pause_turn":
      throw RemoteModelError.incompatibleEndpoint(message: "Messages server tool continuation is not supported.")
    default:
      throw RemoteModelError.streamInterrupted(message: "Unknown Messages stop_reason: \(stopReason).")
    }
    if sink.didEmitResponseText, let first = textBlocks.keys.min() {
      let metadata = AnthropicBlockRecord.metadata(
        origin: origin, messageID: turnID, index: first, heldText: textBlocks.count > 1 ? textBlocks : [:],
      )
      await sink.updateResponseMetadata(metadata, entryID: turnID)
    }
    if !usage.isZero { await sink.attachUsage(usage, preferToolCalls: stopReason == "tool_use") }
  }

  private func emitTools() async throws {
    guard !tools.isEmpty else {
      throw RemoteModelError.streamInterrupted(message: "Messages tool_use stop without tool calls.")
    }
    var ids = Set<String>()
    // Validate the entire batch before emitting any calls. Argument constraints belong to the tool.
    let calls = try tools.sorted { $0.index < $1.index }.map { index, block in
      let input = block.arguments.isEmpty ? block.raw["input"]?.objectValue?.encodedString() : block.arguments
      guard let id = block.raw["id"]?.stringValue, !id.isEmpty, ids.insert(id).inserted,
        let name = block.raw["name"]?.stringValue, !name.isEmpty, enabledToolNames.contains(name), let input,
        JSONObject.isValidJSONObjectString(input), (try? GeneratedContent(json: input)) != nil
      else {
        throw RemoteModelError.incompatibleEndpoint(
          statusCode: 200, message: "Invalid Messages tool call at block \(index).",
        )
      }
      return (index, id, name, input)
    }
    // Guided commentary belongs to the batch, not the final JSON answer.
    for (index, id, name, input) in calls {
      let held = deferGuidedText && index == calls.first?.0 ? textBlocks : [:]
      await sink.emitToolCall(
        entryID: "\(turnID)_tools", callID: id, name: name, arguments: input,
        metadata: AnthropicBlockRecord.metadata(origin: origin, messageID: turnID, index: index, heldText: held),
      )
    }
  }
}
