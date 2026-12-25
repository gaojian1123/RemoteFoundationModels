import Foundation
import RemoteFoundationModelsCore

/// 4-state incremental `<think>...</think>` / `<thinking>...</thinking>` splitter with
/// partial-tag lookahead across arbitrary chunk boundaries.
struct TaggedReasoningSplitter: Sendable {
  struct Output: Sendable, Equatable {
    var reasoningDelta: String = ""
    var answerDelta: String = ""
  }

  private enum State: Sendable {
    case opening(buffer: String)
    case inside(openTag: String, closeTag: String, lookahead: String)
    case closed(pendingLiteral: String?)
    case answer
  }

  private static let openTags: [(open: String, close: String)] = [
    ("<think>", "</think>"),
    ("<thinking>", "</thinking>"),
  ]

  private var state: State
  private(set) var capturedVerbatimBlock: String = ""

  init(enabled: Bool) {
    state = enabled ? .opening(buffer: "") : .answer
  }

  /// Restore a literal prefix only before the first tagged reasoning text has streamed.
  mutating func preferStructuredReasoning() -> String {
    let prefix: String
    switch state {
    case .opening(let buffer):
      prefix = buffer
    case .inside(let openTag, _, let lookahead) where capturedVerbatimBlock == openTag:
      prefix = openTag + lookahead
    case .closed(let literal?):
      prefix = literal
    default:
      return ""
    }
    capturedVerbatimBlock = ""
    state = .answer
    return prefix
  }

  mutating func feed(_ chunk: String) -> Output {
    guard !chunk.isEmpty else { return Output() }
    var out = Output()

    switch state {
    case .answer:
      out.answerDelta = chunk
      return out

    case .closed(let pendingLiteral):
      let trimmedLeading = dropLeadingWhitespace(chunk)
      if !trimmedLeading.isEmpty {
        state = .answer
        out.answerDelta = trimmedLeading
      } else if let pendingLiteral {
        state = .closed(pendingLiteral: pendingLiteral + chunk)
      }
      return out

    case .opening(var buffer):
      buffer += chunk
      // Ignore leading whitespace before an opening `<think>` / `<thinking>` tag.
      let trimmed = dropLeadingWhitespace(buffer)
      if trimmed.isEmpty {
        state = .opening(buffer: buffer)
        return out
      }

      // Check exact opening tag match.
      for pair in Self.openTags where trimmed.hasPrefix(pair.open) {
        capturedVerbatimBlock = String(buffer.prefix(while: \.isWhitespace)) + pair.open
        let remainder = String(trimmed.dropFirst(pair.open.count))
        state = .inside(openTag: capturedVerbatimBlock, closeTag: pair.close, lookahead: "")
        if !remainder.isEmpty {
          let sub = feed(remainder)
          out.reasoningDelta += sub.reasoningDelta
          out.answerDelta += sub.answerDelta
        }
        return out
      }

      // Check if `trimmed` is a valid strict prefix of any open tag.
      if Self.openTags.contains(where: { $0.open.hasPrefix(trimmed) }) {
        state = .opening(buffer: buffer)
        return out
      }

      // Cannot match any opening tag — flush everything as normal answer.
      state = .answer
      out.answerDelta = buffer
      return out

    case .inside(let openTag, let closeTag, let lookahead):
      let combined = lookahead + chunk
      if let range = combined.range(of: closeTag) {
        let thoughtPart = String(combined[..<range.lowerBound])
        if !thoughtPart.isEmpty {
          out.reasoningDelta += thoughtPart
          capturedVerbatimBlock += thoughtPart
        }
        let isEmpty = capturedVerbatimBlock == openTag
        capturedVerbatimBlock += closeTag
        let remainder = String(combined[range.upperBound...])
        state = .closed(pendingLiteral: isEmpty ? capturedVerbatimBlock : nil)
        if !remainder.isEmpty {
          let sub = feed(remainder)
          out.reasoningDelta += sub.reasoningDelta
          out.answerDelta += sub.answerDelta
        }
        return out
      }

      // Hold back the longest suffix that could be a prefix of `closeTag`.
      let holdLen = longestPrefixSuffixLength(of: combined, matchingPrefixOf: closeTag)
      if holdLen > 0 {
        let splitIdx = combined.index(combined.endIndex, offsetBy: -holdLen)
        let safePart = String(combined[..<splitIdx])
        let nextLookahead = String(combined[splitIdx...])
        if !safePart.isEmpty {
          out.reasoningDelta += safePart
          capturedVerbatimBlock += safePart
        }
        state = .inside(openTag: openTag, closeTag: closeTag, lookahead: nextLookahead)
      } else {
        out.reasoningDelta += combined
        capturedVerbatimBlock += combined
        state = .inside(openTag: openTag, closeTag: closeTag, lookahead: "")
      }
      return out
    }
  }

  mutating func finish() -> Output {
    var out = Output()
    switch state {
    case .opening(let buffer):
      if !buffer.isEmpty {
        out.answerDelta = buffer
      }
      state = .answer
    case .inside(_, _, let lookahead):
      if !lookahead.isEmpty {
        out.reasoningDelta = lookahead
        capturedVerbatimBlock += lookahead
      }
      state = .answer
    case .closed, .answer:
      break
    }
    return out
  }

  private func dropLeadingWhitespace(_ text: String) -> String {
    var idx = text.startIndex
    while idx < text.endIndex && text[idx].isWhitespace {
      idx = text.index(after: idx)
    }
    return String(text[idx...])
  }

  private func longestPrefixSuffixLength(of text: String, matchingPrefixOf tag: String) -> Int {
    let maxLen = min(text.count, tag.count - 1)
    guard maxLen > 0 else { return 0 }
    for len in stride(from: maxLen, through: 1, by: -1) {
      let suffix = text.suffix(len)
      if tag.hasPrefix(suffix) {
        return len
      }
    }
    return 0
  }
}

/// Collision-safe Chat Completions tool call assembler keyed by `Place(index, order)`.
/// Handles:
/// 1. Distinct `index` values.
/// 2. Omitted `index` (continues last place unless a new distinct `id` arrives).
/// 3. Colliding `index: 0` across parallel calls (bumps `order += 1` on distinct `id`,
///    different `name`, or new `{`/`[` once existing arguments form a valid JSON object).
/// 4. Arguments arriving before `name`.
/// 5. Missing `id` (synthesizes `call_<UUID>`).
struct OpenAIChatToolCallAssembler: Sendable {
  struct Place: Hashable, Comparable, Sendable {
    var index: Int
    var order: Int

    static func < (lhs: Place, rhs: Place) -> Bool {
      if lhs.index != rhs.index {
        return lhs.index < rhs.index
      }
      return lhs.order < rhs.order
    }
  }

  struct AssembledToolCall: Sendable, Equatable {
    var place: Place
    var id: String
    var name: String
    var arguments: OpenAIToolArguments
    var googleThoughtSignature: String?
  }

  private struct Slot: Sendable {
    var id: String = ""
    var name: String = ""
    var arguments = OpenAIToolArguments()
    var googleThoughtSignature: String?
  }

  private var slots: [Place: Slot] = [:]
  private var placeByID: [String: Place] = [:]
  private var activePlace: [Int: Place] = [:]
  private var maxOrderForIndex: [Int: Int] = [:]
  private var lastPlace: Place?
  private var nextSyntheticIndex: Int = 0

  init() {}

  var isEmpty: Bool {
    slots.isEmpty
  }

  @discardableResult
  mutating func ingest(deltaToolCall obj: JSONObject, isFinal: Bool = false) -> Place {
    let incomingIndex = obj["index"]?.intValue
    let incomingID = obj["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let functionObj = obj["function"]?.objectValue
    let incomingName = functionObj?["name"]?.stringValue ?? ""
    let incomingArgs = functionObj?["arguments"]
    let thoughtSig = extractGoogleThoughtSignature(from: obj)

    let place = resolvePlace(
      incomingIndex: incomingIndex,
      incomingID: incomingID,
      incomingName: incomingName,
      incomingArgs: incomingArgs?.stringValue ?? "",
    )

    var slot = slots[place] ?? Slot()
    if !incomingID.isEmpty && slot.id.isEmpty {
      slot.id = incomingID
      placeByID[incomingID] = place
    }
    if !incomingName.isEmpty {
      // Some gateways stream function name in fragments or repeat the full name;
      // if the slot name is empty, set it; if a non-empty fragment arrives on the same call,
      // only append when it's not an identical repeat.
      if slot.name.isEmpty {
        slot.name = incomingName
      } else if slot.name != incomingName {
        slot.name += incomingName
      }
    }
    if isFinal {
      slot.arguments.mergeFinal(incomingArgs)
    } else {
      slot.arguments.append(incomingArgs)
    }
    if let thoughtSig, !thoughtSig.isEmpty {
      slot.googleThoughtSignature = thoughtSig
    }

    slots[place] = slot
    activePlace[place.index] = place
    lastPlace = place
    if place.index >= nextSyntheticIndex {
      nextSyntheticIndex = place.index + 1
    }
    return place
  }

  func finalize() -> [AssembledToolCall] {
    slots.keys.sorted().map { place in
      let slot = slots[place] ?? Slot()
      let finalID: String
      if !slot.id.isEmpty {
        finalID = slot.id
      } else {
        let raw = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24)
        finalID = "call_\(raw)"
      }
      return AssembledToolCall(
        place: place,
        id: finalID,
        name: slot.name.trimmingCharacters(in: .whitespacesAndNewlines),
        arguments: slot.arguments,
        googleThoughtSignature: slot.googleThoughtSignature,
      )
    }
  }

  private mutating func resolvePlace(
    incomingIndex: Int?,
    incomingID: String,
    incomingName: String,
    incomingArgs: String,
  ) -> Place {
    if !incomingID.isEmpty, let known = placeByID[incomingID] { return known }
    if let idx = incomingIndex {
      let currentOrder = maxOrderForIndex[idx] ?? 0
      let candidate = activePlace[idx] ?? Place(index: idx, order: currentOrder)
      if let existing = slots[candidate],
        shouldSplitCollision(
          existing: existing,
          incomingID: incomingID,
          incomingName: incomingName,
          incomingArgs: incomingArgs,
        )
      {
        let nextOrder = currentOrder + 1
        maxOrderForIndex[idx] = nextOrder
        return Place(index: idx, order: nextOrder)
      }
      if maxOrderForIndex[idx] == nil {
        maxOrderForIndex[idx] = 0
      }
      return candidate
    }

    // Omitted index: continue `lastPlace` unless a new distinct `id` or collision arrives.
    if let last = lastPlace, let existing = slots[last] {
      if !incomingID.isEmpty && !existing.id.isEmpty && incomingID != existing.id {
        let nextIdx = nextSyntheticIndex
        nextSyntheticIndex += 1
        maxOrderForIndex[nextIdx] = 0
        return Place(index: nextIdx, order: 0)
      }
      if shouldSplitCollision(
        existing: existing,
        incomingID: incomingID,
        incomingName: incomingName,
        incomingArgs: incomingArgs,
      ) {
        let nextOrder = (maxOrderForIndex[last.index] ?? last.order) + 1
        maxOrderForIndex[last.index] = nextOrder
        return Place(index: last.index, order: nextOrder)
      }
      return last
    }

    let allocated = nextSyntheticIndex
    nextSyntheticIndex += 1
    maxOrderForIndex[allocated] = 0
    return Place(index: allocated, order: 0)
  }

  private func shouldSplitCollision(
    existing: Slot,
    incomingID: String,
    incomingName: String,
    incomingArgs: String,
  ) -> Bool {
    // 1. Distinct non-empty tool call ID at the same index -> parallel collision.
    if !incomingID.isEmpty && !existing.id.isEmpty && incomingID != existing.id {
      return true
    }
    // 2. Existing already has a complete JSON object for arguments:
    //    either a new name arrives OR a new JSON object/array opening arrives.
    let hasWholeArguments = JSONObject.isValidJSONObjectString(existing.arguments.text)
    if hasWholeArguments {
      if !incomingName.isEmpty && !existing.name.isEmpty {
        return true
      }
      let trimmedIncomingArgs = incomingArgs.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmedIncomingArgs.hasPrefix("{") || trimmedIncomingArgs.hasPrefix("[") {
        return true
      }
    }
    // 3. Different non-empty name when existing already has arguments or a distinct complete name
    //    and incoming starts fresh with a new ID or already-formed JSON arguments.
    if !incomingName.isEmpty && !existing.name.isEmpty && incomingName != existing.name {
      if !existing.arguments.trimmed.isEmpty {
        return true
      }
    }
    return false
  }

  private func extractGoogleThoughtSignature(from obj: JSONObject) -> String? {
    obj["extra_content"]?["google"]?["thought_signature"]?.stringValue
  }
}

/// Merged OpenRouter `reasoning_details` entry accumulator.
struct OpenRouterReasoningDetailsMerger: Sendable {
  private struct Key: Hashable, Sendable {
    var type: String
    var index: Int
    var id: String
  }

  private var orderedKeys: [Key] = []
  private var entries: [Key: JSONObject] = [:]

  init() {}

  var isEmpty: Bool { orderedKeys.isEmpty }

  mutating func ingest(_ details: [JSONValue]) {
    for (fallbackIdx, raw) in details.enumerated() {
      guard case .object(let obj) = raw else { continue }
      let type = obj["type"]?.stringValue ?? "reasoning.text"
      let index = obj["index"]?.intValue ?? fallbackIdx
      let id = obj["id"]?.stringValue ?? ""
      let key = Key(type: type, index: index, id: id)

      if var existing = entries[key] {
        if let text = obj["text"]?.stringValue, !text.isEmpty {
          let prev = existing["text"]?.stringValue ?? ""
          existing["text"] = .string(prev + text)
        }
        if let summary = obj["summary"]?.stringValue, !summary.isEmpty {
          let prev = existing["summary"]?.stringValue ?? ""
          existing["summary"] = .string(prev + summary)
        }
        if let data = obj["data"]?.stringValue, !data.isEmpty {
          let prev = existing["data"]?.stringValue ?? ""
          existing["data"] = .string(prev + data)
        }
        if let sig = obj["signature"]?.stringValue, !sig.isEmpty {
          existing["signature"] = .string(sig)
        }
        if let format = obj["format"]?.stringValue, !format.isEmpty {
          existing["format"] = .string(format)
        }
        entries[key] = existing
      } else {
        orderedKeys.append(key)
        entries[key] = obj
      }
    }
  }

  func mergedArray() -> [JSONValue] {
    orderedKeys.compactMap { key in
      entries[key].map { .object($0) }
    }
  }

  /// Filters merged `reasoning_details` for replay, dropping unsigned `reasoning.text` items
  /// for `anthropic-claude-v1` and `google-gemini-v1` formats.
  static func filteredForReplay(_ rawDetails: [JSONValue]) -> [JSONValue] {
    rawDetails.filter { item in
      guard case .object(let obj) = item else { return false }
      let type = obj["type"]?.stringValue ?? ""
      let format = obj["format"]?.stringValue?.lowercased() ?? ""
      if type == "reasoning.text",
        format == "anthropic-claude-v1" || format == "google-gemini-v1"
      {
        let sig = obj["signature"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !sig.isEmpty
      }
      return true
    }
  }
}

/// Incremental SSE & unary JSON accumulator for OpenAI Chat Completions.
struct OpenAIChatSSEAccumulator: Sendable {
  enum Emission: Sendable, Equatable {
    case reasoningDelta(String)
    case textDelta(String)
  }

  private var taggedSplitter: TaggedReasoningSplitter
  private let delegatesReasoningToExtension: Bool
  var taggedVerbatimBlock: String { taggedSplitter.capturedVerbatimBlock }

  private(set) var reasoningContentText: String = ""
  private(set) var genericReasoningText: String = ""
  private(set) var reasoningDetailsMerger = OpenRouterReasoningDetailsMerger()
  private(set) var messageGoogleThoughtSignature: String?

  private(set) var answerText: String = ""
  private(set) var refusalText: String = ""
  private(set) var finishReason: String?
  private(set) var seenDoneSentinel: Bool = false
  private(set) var usage: RemoteTokenUsage?
  private(set) var receivedFinalUsage = false
  private(set) var toolCallAssembler = OpenAIChatToolCallAssembler()
  private(set) var wireErrorPayload: JSONObject?
  private(set) var audioID: String?
  private(set) var audioExpiresAt: Int64?
  private(set) var audioTranscript: String = ""
  private var audioBuffer = Base64AudioBuffer()
  private var seenExplicitContent = false
  private(set) var annotations: [JSONValue] = []
  private var pendingChoice = false
  private static let pendingError: JSONObject = ["message": "Chat Completions ended with a pending choice."]

  func finalizedAudioBytes() -> Data {
    audioBuffer.finalize()
  }

  init(extractsTaggedReasoning: Bool, delegatesReasoningToExtension: Bool = false) {
    self.delegatesReasoningToExtension = delegatesReasoningToExtension
    taggedSplitter = TaggedReasoningSplitter(enabled: !delegatesReasoningToExtension && extractsTaggedReasoning)
  }

  mutating func process(
    event: SSEEvent,
    streamExtension: inout (any OpenAIStreamExtension)?,
  ) -> [Emission] {
    let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }
    if event.isDoneSentinel {
      seenDoneSentinel = true
      if pendingChoice { wireErrorPayload = Self.pendingError }
      return []
    }

    if let error = event.explicitErrorPayload {
      wireErrorPayload = error
      return []
    }

    guard let obj = try? JSONObject.parse(trimmed) else {
      return []
    }
    return ingest(obj, streaming: true, streamExtension: &streamExtension)
  }

  mutating func ingestNonStreamingJSON(
    _ root: JSONObject,
    streamExtension: inout (any OpenAIStreamExtension)?,
  ) -> [Emission] {
    ingest(root, streaming: false, streamExtension: &streamExtension) + finish(streamExtension: &streamExtension)
  }

  private mutating func ingest(
    _ root: JSONObject,
    streaming: Bool,
    streamExtension: inout (any OpenAIStreamExtension)?,
  ) -> [Emission] {
    let payloadKeys = streaming ? ["choices", "usage"] : ["choices"]
    if RemoteHTTPClient.hasCancellationStatus(in: root)
      || RemoteHTTPClient.hasFailureStatus(in: root)
      || RemoteHTTPClient.hasExplicitEmbeddedError(in: root)
      || RemoteHTTPClient.hasFlatErrorEnvelope(in: root, unlessPresent: payloadKeys)
    {
      wireErrorPayload = root
      return []
    }

    let choice = root["choices"]?.arrayValue?.first?.objectValue
    if let choice {
      let reason = choice["finish_reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if reason == "error" || reason == "failed" || RemoteHTTPClient.hasFailureStatus(in: choice)
        || RemoteHTTPClient.hasExplicitEmbeddedError(in: choice)
      {
        var failure = root
        for (key, value) in choice where !value.isNull {
          if key == "message", value.objectValue != nil { continue }
          failure[key] = value
        }
        wireErrorPayload = failure
        return []
      }
      if let reason, !reason.isEmpty { finishReason = reason }
    }
    let statuses = RemoteHTTPClient.completionStatuses(in: root, nested: choice)
    if statuses.contains("incomplete"), finishReason != "content_filter" { finishReason = "incomplete" }
    if statuses.contains("in_progress") || statuses.contains("queued") {
      pendingChoice = true
    } else if finishReason != nil || statuses.contains("completed") {
      pendingChoice = false
    }
    if pendingChoice, !streaming || finishReason != nil {
      wireErrorPayload = Self.pendingError
      return []
    }
    if let usageObj = root["usage"]?.objectValue {
      let parsed = OpenAITokenUsageParser.parse(from: usageObj)
      if !parsed.isZero {
        usage = parsed
        // Choice frames can carry estimates, including the frame with finish_reason.
        receivedFinalUsage = finishReason != nil && choice == nil
      }
    }
    let delta = streaming ? choice?["delta"]?.objectValue : nil
    let message = delta ?? choice?["message"]?.objectValue

    if delegatesReasoningToExtension {
      return ingestWithExtension(
        root: root, message: message, streaming: streaming, isFinal: delta == nil, streamExtension: &streamExtension, )
    }

    guard let message else { return [] }
    return ingestMessageOrDelta(message, isFinal: delta == nil)
  }

  mutating func finish(streamExtension: inout (any OpenAIStreamExtension)?) -> [Emission] {
    var emissions: [Emission] = []
    if delegatesReasoningToExtension {
      if let deltas = streamExtension?.finish() {
        appendExtensionDeltas(deltas, to: &emissions)
      }
    } else {
      append(taggedSplitter.finish(), to: &emissions)
    }
    return emissions
  }

  private mutating func appendExtensionDeltas(
    _ deltas: [OpenAIExtensionStreamDelta],
    to emissions: inout [Emission],
  ) {
    for delta in deltas {
      switch delta {
      case .reasoning(let text) where !text.isEmpty:
        emissions.append(.reasoningDelta(text))
      case .text(let text) where !text.isEmpty:
        answerText += text
        emissions.append(.textDelta(text))
      case .reasoning, .text:
        break
      }
    }
  }

  private mutating func ingestWithExtension(
    root: JSONObject,
    message: JSONObject?,
    streaming: Bool,
    isFinal: Bool,
    streamExtension: inout (any OpenAIStreamExtension)?,
  ) -> [Emission] {
    var emissions: [Emission] = []
    var toolCallDeltas: [OpenAIStreamToolCallDelta] = []

    if let rawToolCalls = message?["tool_calls"]?.arrayValue {
      for rawCall in rawToolCalls {
        if case .object(let callObj) = rawCall {
          let place = toolCallAssembler.ingest(deltaToolCall: callObj, isFinal: isFinal)
          toolCallDeltas.append(
            OpenAIStreamToolCallDelta(
              slot: OpenAIToolCallSlot(index: place.index, order: place.order),
              rawObject: callObj,
            ))
        }
      }
    }

    let update = streamExtension?.ingest(payload: root, streaming: streaming, toolCalls: toolCallDeltas)
    if let deltas = update?.deltas, !deltas.isEmpty {
      appendExtensionDeltas(deltas, to: &emissions)
    }

    guard let message else { return emissions }

    if let refusal = message["refusal"]?.stringValue, !refusal.isEmpty {
      refusalText += refusal
    }

    if let content = message["content"]?.stringValue, !content.isEmpty {
      seenExplicitContent = true
      if update?.handledMessageContent != true {
        answerText += content
        emissions.append(.textDelta(content))
      }
    }

    ingestAudioAndAnnotations(from: message, into: &emissions)
    return emissions
  }

  private mutating func ingestAudioAndAnnotations(from delta: JSONObject, into emissions: inout [Emission]) {
    if let audioObj = delta["audio"]?.objectValue {
      if let id = audioObj["id"]?.stringValue, !id.isEmpty {
        audioID = id
      }
      if let exp = audioObj["expires_at"]?.intValue {
        audioExpiresAt = Int64(exp)
      } else if let expDouble = audioObj["expires_at"]?.doubleValue, expDouble.isFinite,
        let exact = Int64(exactly: expDouble.rounded(.towardZero))
      {
        audioExpiresAt = exact
      }
      if let chunk = audioObj["data"]?.stringValue, !chunk.isEmpty {
        audioBuffer.append(chunk)
      }
      if let transcriptChunk = audioObj["transcript"]?.stringValue, !transcriptChunk.isEmpty {
        audioTranscript += transcriptChunk
        if !seenExplicitContent {
          answerText += transcriptChunk
          emissions.append(.textDelta(transcriptChunk))
        }
      }
    }

    if let rawAnnotations = delta["annotations"]?.arrayValue, !rawAnnotations.isEmpty {
      annotations.append(contentsOf: rawAnnotations)
    }
  }

  private mutating func append(_ split: TaggedReasoningSplitter.Output, to emissions: inout [Emission]) {
    if !split.reasoningDelta.isEmpty {
      emissions.append(.reasoningDelta(split.reasoningDelta))
    }
    if !split.answerDelta.isEmpty {
      answerText += split.answerDelta
      emissions.append(.textDelta(split.answerDelta))
    }
  }

  private mutating func ingestMessageOrDelta(_ delta: JSONObject, isFinal: Bool) -> [Emission] {
    var emissions: [Emission] = []

    // Structured reasoning fields (DeepSeek `reasoning_content`, Groq/Ollama/vLLM `reasoning`, OpenRouter `reasoning_details`)
    let contentReasoning = delta["reasoning_content"]?.stringValue ?? ""
    let reasoning = delta["reasoning"]?.stringValue ?? ""
    let details = delta["reasoning_details"]?.arrayValue ?? []
    if !contentReasoning.isEmpty || !reasoning.isEmpty || !details.isEmpty {
      let prefix = taggedSplitter.preferStructuredReasoning()
      append(.init(answerDelta: prefix), to: &emissions)
    }
    if !contentReasoning.isEmpty {
      reasoningContentText += contentReasoning
      emissions.append(.reasoningDelta(contentReasoning))
    }
    if !reasoning.isEmpty {
      genericReasoningText += reasoning
      if contentReasoning.isEmpty {
        emissions.append(.reasoningDelta(reasoning))
      }
    }
    if !details.isEmpty {
      reasoningDetailsMerger.ingest(details)
      // Extract visible reasoning text when neither `reasoning_content` nor `reasoning` carried it
      if contentReasoning.isEmpty && reasoning.isEmpty {
        for item in details {
          if let text = item["text"]?.stringValue ?? item["summary"]?.stringValue, !text.isEmpty {
            emissions.append(.reasoningDelta(text))
          }
        }
      }
    }

    // Gemini OpenAI-compat message-level thought signature
    if let sig = delta["extra_content"]?["google"]?["thought_signature"]?.stringValue, !sig.isEmpty {
      messageGoogleThoughtSignature = sig
    }

    // Refusal
    if let refusal = delta["refusal"]?.stringValue, !refusal.isEmpty {
      refusalText += refusal
    }

    // Tool calls
    if let toolCalls = delta["tool_calls"]?.arrayValue {
      for rawCall in toolCalls {
        if case .object(let callObj) = rawCall {
          toolCallAssembler.ingest(deltaToolCall: callObj, isFinal: isFinal)
        }
      }
    }

    if let content = delta["content"]?.stringValue, !content.isEmpty {
      seenExplicitContent = true
      append(taggedSplitter.feed(content), to: &emissions)
    }

    ingestAudioAndAnnotations(from: delta, into: &emissions)
    return emissions
  }
}
