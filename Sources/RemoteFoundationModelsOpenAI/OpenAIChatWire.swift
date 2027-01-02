import Foundation
import RemoteFoundationModelsCore

/// Collision-safe Chat Completions tool call assembler keyed by `Place(index, order)`.
/// Handles:
/// 1. Distinct `index` values.
/// 2. Omitted `index` (continues last place unless a new distinct `id` arrives).
/// 3. Colliding `index: 0` across parallel calls (bumps `order += 1` on distinct `id`,
///    different `name`, or new `{`/`[` once existing arguments form a valid JSON object).
/// 4. Arguments arriving before `name`.
/// 5. Missing `id` (synthesizes `call_<UUID>`).
struct OpenAIChatToolCallAssembler: Sendable {
  typealias Place = OpenAIToolCallSlot

  struct AssembledToolCall: Sendable, Equatable {
    var place: Place
    var id: String
    var name: String
    var arguments: OpenAIToolArguments
  }

  private struct Slot: Sendable {
    var id: String = ""
    var name: String = ""
    var arguments = OpenAIToolArguments()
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
}

/// Incremental SSE & unary JSON accumulator for OpenAI Chat Completions.
struct OpenAIChatSSEAccumulator: Sendable {
  enum Emission: Sendable, Equatable {
    case reasoningDelta(String)
    case textDelta(String)
  }

  private let isStructuredOutput: Bool
  private let expectsAudio: Bool
  private(set) var answerText: String = ""
  private(set) var refusalText: String = ""
  private(set) var finishReason: String?
  private(set) var extensionInterruptedReason: String?
  private(set) var seenDoneSentinel: Bool = false
  private(set) var usage: RemoteTokenUsage?
  private(set) var receivedFinalUsage = false
  private(set) var toolCallAssembler = OpenAIChatToolCallAssembler()
  private(set) var wireErrorPayload: JSONObject?
  private(set) var interruptedMessage: String?
  private(set) var audioID: String?
  private(set) var audioExpiresAt: Int64?
  private(set) var audioTranscript: String = ""
  private(set) var hasUnexpectedAudio = false
  private var audioBuffer = Base64AudioBuffer()
  private var seenExplicitContent = false
  private var pendingRawContent = ""
  private var hasRewrittenContent = false
  var rewroteMessageContent: Bool { hasRewrittenContent || !pendingRawContent.isEmpty }
  private(set) var annotations: [JSONValue] = []
  private var pendingChoice = false
  private static let pendingChoiceMessage = "Chat Completions ended with a pending choice."

  func finalizedAudioBytes() -> Data? {
    audioBuffer.finalize()
  }

  var incompleteReason: String? {
    finishReason == "length" || finishReason == "incomplete" ? finishReason : nil
  }

  var hasUnfinishedAudio: Bool {
    incompleteReason != nil && audioBuffer.hasData
  }

  init(isStructuredOutput: Bool, expectsAudio: Bool) {
    self.isStructuredOutput = isStructuredOutput
    self.expectsAudio = expectsAudio
  }

  mutating func process(
    event: SSEEvent,
    streamExtension: inout (any OpenAIStreamExtension)?,
  ) -> [Emission] {
    let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }
    if event.isDoneSentinel {
      seenDoneSentinel = true
      if pendingChoice { interruptedMessage = Self.pendingChoiceMessage }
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

  var allowsTerminalFlush: Bool {
    guard wireErrorPayload == nil, interruptedMessage == nil, !hasUnexpectedAudio, audioBuffer.canFinalize,
      finishReason != "content_filter",
      extensionInterruptedReason == nil
    else {
      return false
    }
    if incompleteReason != nil, isStructuredOutput || !toolCallAssembler.isEmpty || audioBuffer.hasData {
      return false
    }
    return true
  }

  mutating func ingestNonStreamingJSON(
    _ root: JSONObject,
    streamExtension: inout (any OpenAIStreamExtension)?,
  ) -> [Emission] {
    var emissions = ingest(root, streaming: false, streamExtension: &streamExtension)
    if allowsTerminalFlush {
      emissions.append(contentsOf: finish(streamExtension: &streamExtension))
    }
    return emissions
  }

  private mutating func ingest(
    _ root: JSONObject,
    streaming: Bool,
    streamExtension: inout (any OpenAIStreamExtension)?,
  ) -> [Emission] {
    let payloadKeys = streaming ? ["choices", "usage"] : ["choices"]
    if WireErrorFamily.openAI.hasCancellationStatus(in: root)
      || WireErrorFamily.openAI.hasFailureStatus(in: root)
      || WireErrorFamily.openAI.hasExplicitEmbeddedError(in: root)
      || WireErrorFamily.openAI.hasFlatErrorEnvelope(in: root, unlessPresent: payloadKeys)
    {
      wireErrorPayload = root
      return []
    }

    let choice = root["choices"]?.arrayValue?.first?.objectValue
    if let choice {
      let reason = choice["finish_reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if reason == "error" || reason == "failed" || WireErrorFamily.openAI.hasFailureStatus(in: choice)
        || WireErrorFamily.openAI.hasExplicitEmbeddedError(in: choice)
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
      interruptedMessage = Self.pendingChoiceMessage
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
    let isFinal = delta == nil

    var emissions: [Emission] = []
    var toolCallDeltas: [OpenAIStreamToolCallDelta] = []
    if let rawToolCalls = message?["tool_calls"]?.arrayValue {
      for rawCall in rawToolCalls {
        if case .object(let callObj) = rawCall {
          let place = toolCallAssembler.ingest(deltaToolCall: callObj, isFinal: isFinal)
          if streamExtension != nil {
            toolCallDeltas.append(OpenAIStreamToolCallDelta(slot: place, rawObject: callObj))
          }
        }
      }
    }

    let rawContent = message?["content"]?.stringValue ?? ""
    let update = streamExtension?.ingest(payload: root, streaming: streaming, toolCalls: toolCallDeltas)
    if let interrupted = update?.interruptedReason, !interrupted.isEmpty {
      extensionInterruptedReason = interrupted
      return []
    }
    if extensionInterruptedReason != nil {
      return []
    }
    if update?.handledMessageContent == true, !rawContent.isEmpty, !hasRewrittenContent {
      pendingRawContent += rawContent
    }
    if let deltas = update?.deltas, !deltas.isEmpty {
      appendExtensionDeltas(deltas, handledContent: update?.handledMessageContent == true, to: &emissions)
    }

    guard let message else { return emissions }

    if let refusal = message["refusal"]?.stringValue, !refusal.isEmpty {
      refusalText += refusal
    }

    if !rawContent.isEmpty {
      seenExplicitContent = true
      if update?.handledMessageContent != true {
        if !pendingRawContent.isEmpty {
          hasRewrittenContent = true
          pendingRawContent = ""
        }
        answerText += rawContent
        emissions.append(.textDelta(rawContent))
      }
    }

    ingestAudioAndAnnotations(from: message, into: &emissions)
    return emissions
  }

  mutating func finish(streamExtension: inout (any OpenAIStreamExtension)?) -> [Emission] {
    guard let deltas = streamExtension?.finish(), !deltas.isEmpty else { return [] }
    var emissions: [Emission] = []
    appendExtensionDeltas(deltas, handledContent: !pendingRawContent.isEmpty, to: &emissions)
    return emissions
  }

  private mutating func appendExtensionDeltas(
    _ deltas: [OpenAIExtensionStreamDelta],
    handledContent: Bool,
    to emissions: inout [Emission],
  ) {
    for delta in deltas {
      switch delta {
      case .reasoning(let text) where !text.isEmpty:
        emissions.append(.reasoningDelta(text))
      case .text(let text) where !text.isEmpty:
        if !hasRewrittenContent {
          if handledContent, pendingRawContent.hasPrefix(text) {
            pendingRawContent.removeFirst(text.count)
          } else {
            hasRewrittenContent = true
            pendingRawContent = ""
          }
        }
        answerText += text
        emissions.append(.textDelta(text))
      case .reasoning, .text:
        break
      }
    }
  }

  private mutating func ingestAudioAndAnnotations(from delta: JSONObject, into emissions: inout [Emission]) {
    if let rawAnnotations = delta["annotations"]?.arrayValue, !rawAnnotations.isEmpty {
      annotations.append(contentsOf: rawAnnotations)
    }

    if let audioObj = delta["audio"]?.objectValue {
      guard expectsAudio else {
        // Do not publish the transcript or guess an encoding. Keep reading for terminal usage.
        if audioObj["data"]?.stringValue?.isEmpty == false || audioObj["transcript"]?.stringValue?.isEmpty == false {
          hasUnexpectedAudio = true
        }
        return
      }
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
      audioBuffer.append(audioObj["data"])
      if let transcriptChunk = audioObj["transcript"]?.stringValue, !transcriptChunk.isEmpty {
        audioTranscript += transcriptChunk
        if !seenExplicitContent {
          answerText += transcriptChunk
          emissions.append(.textDelta(transcriptChunk))
        }
      }
    }
  }
}
