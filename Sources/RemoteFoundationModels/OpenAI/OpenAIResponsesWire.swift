import Foundation

/// Incremental SSE & unary JSON accumulator for the OpenAI Responses API (`POST .../responses`).
struct OpenAIResponsesSSEAccumulator: Sendable {
  struct DecodedReasoningItem: Sendable, Equatable {
    var outputIndex: Int
    var itemID: String?
    var visibleText: String
    var encryptedContent: String?
    var verbatimJSON: String?
  }

  struct DecodedFunctionCall: Sendable, Equatable {
    var outputIndex: Int
    var itemID: String?
    var callID: String
    var name: String
    var arguments: String
    var verbatimJSON: String?
    var hasConflictingDoneArguments: Bool
  }

  struct DecodedMessageItem: Sendable, Equatable {
    var outputIndex: Int
    var itemID: String?
    var phase: String?
    var text: String
    var verbatimJSON: String?
  }

  enum Emission: Sendable, Equatable {
    case reasoningDelta(outputIndex: Int, text: String)
    case textDelta(entryID: String, text: String)
  }

  private struct ItemSlot: Sendable {
    var outputIndex: Int
    var type: String = ""
    var itemID: String?
    var callID: String?
    var name: String?
    var arguments: String = ""
    var phase: String?
    var text: String = ""
    var reasoningText: String = ""
    var refusal: String = ""
    var encryptedContent: String?
    var doneItemJSON: String?
    var streamedTextDelta: Bool = false
    var hasConflictingDoneArguments: Bool = false
  }

  var suppressesCommentaryForStructuredOutput: Bool
  private var itemsByIndex: [Int: ItemSlot] = [:]
  private var indexByItemID: [String: Int] = [:]

  private(set) var usage: RemoteTokenUsage = .zero
  private(set) var fallbackOutputText: String = ""
  private(set) var seenCompleted: Bool = false
  private(set) var seenDoneSentinel: Bool = false
  private(set) var incompleteReason: String?
  private(set) var wireErrorPayload: JSONObject?

  init(suppressesCommentaryForStructuredOutput: Bool = false) {
    self.suppressesCommentaryForStructuredOutput = suppressesCommentaryForStructuredOutput
  }

  private static let cancelledErrorPayload = JSONObject([
    ("status", .string("cancelled")),
    ("message", .string("Response was cancelled.")),
  ])

  private static func isCancelledStatus(_ status: String?) -> Bool {
    guard let normalized = status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
      return false
    }
    return normalized == "cancelled" || normalized == "canceled"
  }

  mutating func process(event: SSEEvent) -> [Emission] {
    let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }
    if event.isDoneSentinel {
      seenDoneSentinel = true
      return []
    }

    let rawEventName = event.event?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if rawEventName == "response.cancelled" || rawEventName == "response.canceled" {
      wireErrorPayload = Self.cancelledErrorPayload
      return []
    }

    if rawEventName == "error" || rawEventName == "response.failed" {
      if let errObj = try? JSONObject.parse(trimmed) {
        if Self.isCancelledStatus(errObj["status"]?.stringValue ?? errObj["response"]?["status"]?.stringValue) {
          wireErrorPayload = Self.cancelledErrorPayload
        } else {
          wireErrorPayload = errObj
        }
      } else {
        wireErrorPayload = JSONObject([("message", .string(trimmed))])
      }
      return []
    }

    guard let obj = try? JSONObject.parse(trimmed) else {
      return []
    }

    let eventType = (obj["type"]?.stringValue ?? rawEventName ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    let responseStatus = (obj["response"]?["status"]?.stringValue ?? obj["status"]?.stringValue)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    if eventType == "response.cancelled"
      || eventType == "response.canceled"
      || Self.isCancelledStatus(responseStatus)
    {
      wireErrorPayload = Self.cancelledErrorPayload
      return []
    }

    if RemoteHTTPClient.hasExplicitEmbeddedError(in: obj)
      || responseStatus == "failed"
      || responseStatus == "error"
    {
      wireErrorPayload = obj
      return []
    }

    switch eventType {
    case "response.created", "response.in_progress":
      if let usageObj = obj["response"]?["usage"]?.objectValue {
        usage = OpenAITokenUsageParser.parse(from: usageObj)
      }
      return []

    case "response.output_item.added":
      let outputIndex = obj["output_index"]?.intValue ?? itemsByIndex.count
      if let item = obj["item"]?.objectValue {
        var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex)
        applyAddedItem(item, to: &slot)
        itemsByIndex[outputIndex] = slot
        if let itemID = slot.itemID, !itemID.isEmpty {
          indexByItemID[itemID] = outputIndex
        }
      }
      return []

    case "response.output_text.delta":
      guard let delta = obj["delta"]?.stringValue, !delta.isEmpty else { return [] }
      let outputIndex = resolveOutputIndex(from: obj)
      var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "message")
      if slot.type.isEmpty { slot.type = "message" }
      if let itemID = obj["item_id"]?.stringValue, !itemID.isEmpty {
        slot.itemID = itemID
        indexByItemID[itemID] = outputIndex
      }
      slot.text += delta
      if shouldSuppressText(for: slot) {
        itemsByIndex[outputIndex] = slot
        return []
      }
      slot.streamedTextDelta = true
      itemsByIndex[outputIndex] = slot
      let entryID = slot.itemID ?? "resp_msg_\(outputIndex)"
      return [.textDelta(entryID: entryID, text: delta)]

    case "response.output_text.done":
      let outputIndex = resolveOutputIndex(from: obj)
      var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "message")
      if slot.type.isEmpty { slot.type = "message" }
      if let itemID = obj["item_id"]?.stringValue, !itemID.isEmpty {
        slot.itemID = itemID
        indexByItemID[itemID] = outputIndex
      }
      if let fullText = obj["text"]?.stringValue, !fullText.isEmpty {
        if slot.text.isEmpty {
          slot.text = fullText
        }
        if !shouldSuppressText(for: slot), !slot.streamedTextDelta {
          slot.streamedTextDelta = true
          itemsByIndex[outputIndex] = slot
          let entryID = slot.itemID ?? "resp_msg_\(outputIndex)"
          return [.textDelta(entryID: entryID, text: fullText)]
        }
      }
      itemsByIndex[outputIndex] = slot
      return []

    case "response.refusal.delta":
      if let delta = obj["delta"]?.stringValue, !delta.isEmpty {
        let outputIndex = resolveOutputIndex(from: obj)
        var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "message")
        slot.refusal += delta
        itemsByIndex[outputIndex] = slot
      }
      return []

    case "response.refusal.done":
      if let refusal = obj["refusal"]?.stringValue, !refusal.isEmpty {
        let outputIndex = resolveOutputIndex(from: obj)
        var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "message")
        if slot.refusal.isEmpty { slot.refusal = refusal }
        itemsByIndex[outputIndex] = slot
      }
      return []

    case "response.reasoning_text.delta", "response.reasoning_summary_text.delta":
      guard let delta = obj["delta"]?.stringValue, !delta.isEmpty else { return [] }
      let outputIndex = resolveOutputIndex(from: obj)
      var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "reasoning")
      if slot.type.isEmpty { slot.type = "reasoning" }
      if let itemID = obj["item_id"]?.stringValue, !itemID.isEmpty {
        slot.itemID = itemID
        indexByItemID[itemID] = outputIndex
      }
      slot.reasoningText += delta
      itemsByIndex[outputIndex] = slot
      return [.reasoningDelta(outputIndex: outputIndex, text: delta)]

    case "response.function_call_arguments.delta":
      guard let delta = obj["delta"]?.stringValue else { return [] }
      let outputIndex = resolveOutputIndex(from: obj)
      var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "function_call")
      if slot.type.isEmpty { slot.type = "function_call" }
      if let itemID = obj["item_id"]?.stringValue, !itemID.isEmpty {
        slot.itemID = itemID
        indexByItemID[itemID] = outputIndex
      }
      slot.arguments += delta
      itemsByIndex[outputIndex] = slot
      return []

    case "response.function_call_arguments.done":
      let outputIndex = resolveOutputIndex(from: obj)
      var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "function_call")
      if slot.type.isEmpty { slot.type = "function_call" }
      if let itemID = obj["item_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !itemID.isEmpty {
        slot.itemID = itemID
        indexByItemID[itemID] = outputIndex
      }
      if let callID = obj["call_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !callID.isEmpty {
        slot.callID = callID
      }
      if let name = obj["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
        slot.name = name
      }
      if let args = obj["arguments"]?.stringValue {
        Self.mergeAuthoritativeArguments(args, into: &slot)
      }
      itemsByIndex[outputIndex] = slot
      return []

    case "response.output_item.done":
      let outputIndex = obj["output_index"]?.intValue ?? resolveOutputIndex(from: obj)
      guard let item = obj["item"]?.objectValue else { return [] }
      var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex)
      let emissions = applyDoneItem(item, to: &slot)
      itemsByIndex[outputIndex] = slot
      if let itemID = slot.itemID, !itemID.isEmpty {
        indexByItemID[itemID] = outputIndex
      }
      return emissions

    case "response.completed":
      if let resp = obj["response"]?.objectValue {
        if resp["status"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "failed" {
          wireErrorPayload = obj
          return []
        }
        seenCompleted = true
        if let usageObj = resp["usage"]?.objectValue {
          usage = OpenAITokenUsageParser.parse(from: usageObj)
        }
        if let outputText = resp["output_text"]?.stringValue, !outputText.isEmpty {
          fallbackOutputText = outputText
        }
        return backfillOutput(from: resp)
      }
      seenCompleted = true
      return []

    case "response.incomplete":
      if let resp = obj["response"]?.objectValue {
        if let usageObj = resp["usage"]?.objectValue {
          usage = OpenAITokenUsageParser.parse(from: usageObj)
        }
        incompleteReason = resp["incomplete_details"]?["reason"]?.stringValue ?? "unknown"
        return backfillOutput(from: resp)
      } else {
        incompleteReason = "unknown"
      }
      return []

    case "response.failed", "error":
      wireErrorPayload = obj
      return []

    default:
      if eventType.isEmpty,
        obj["response"] == nil,
        obj["output"] == nil,
        obj["delta"] == nil,
        obj["item"] == nil,
        RemoteHTTPClient.hasFlatErrorEnvelope(in: obj)
      {
        wireErrorPayload = obj
      }
      return []
    }
  }

  mutating func ingestNonStreamingJSON(_ root: JSONObject) -> [Emission] {
    let status = (root["status"]?.stringValue ?? root["response"]?["status"]?.stringValue)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    if Self.isCancelledStatus(status) {
      wireErrorPayload = Self.cancelledErrorPayload
      return []
    }
    if RemoteHTTPClient.hasExplicitEmbeddedError(in: root) {
      wireErrorPayload = root
      return []
    }
    if status == "failed" || status == "error" {
      wireErrorPayload = root
      return []
    }
    if root["output"] == nil && root["output_text"] == nil && status == nil
      && RemoteHTTPClient.hasFlatErrorEnvelope(in: root)
    {
      wireErrorPayload = root
      return []
    }
    if let usageObj = root["usage"]?.objectValue {
      usage = OpenAITokenUsageParser.parse(from: usageObj)
    }
    if status == "incomplete" {
      incompleteReason = root["incomplete_details"]?["reason"]?.stringValue ?? "unknown"
    } else {
      seenCompleted = true
    }
    if let outputText = root["output_text"]?.stringValue, !outputText.isEmpty {
      fallbackOutputText = outputText
    }
    return backfillOutput(from: root)
  }

  // MARK: - Extraction

  func extractReasoningItems() -> [DecodedReasoningItem] {
    itemsByIndex.keys.sorted().compactMap { idx in
      guard let slot = itemsByIndex[idx], slot.type == "reasoning" else { return nil }
      let hasContent =
        !slot.reasoningText.isEmpty
        || !(slot.encryptedContent?.isEmpty ?? true)
        || !(slot.doneItemJSON?.isEmpty ?? true)
      guard hasContent else { return nil }
      return DecodedReasoningItem(
        outputIndex: slot.outputIndex,
        itemID: slot.itemID,
        visibleText: slot.reasoningText,
        encryptedContent: slot.encryptedContent,
        verbatimJSON: slot.doneItemJSON,
      )
    }
  }

  func extractFunctionCalls() -> [DecodedFunctionCall] {
    itemsByIndex.keys.sorted().compactMap { idx in
      guard let slot = itemsByIndex[idx], slot.type == "function_call" else { return nil }
      let trimmedArgs = slot.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
      let effectiveArgs = trimmedArgs.isEmpty ? "{}" : trimmedArgs
      return DecodedFunctionCall(
        outputIndex: slot.outputIndex,
        itemID: slot.itemID,
        callID: (slot.callID ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
        name: (slot.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
        arguments: effectiveArgs,
        verbatimJSON: slot.doneItemJSON,
        hasConflictingDoneArguments: slot.hasConflictingDoneArguments,
      )
    }
  }

  func extractHeldCommentaryItems() -> [DecodedMessageItem] {
    guard suppressesCommentaryForStructuredOutput else { return [] }
    return itemsByIndex.keys.sorted().compactMap { idx in
      guard let slot = itemsByIndex[idx],
        slot.type == "message",
        shouldSuppressText(for: slot)
      else {
        return nil
      }
      return DecodedMessageItem(
        outputIndex: slot.outputIndex,
        itemID: slot.itemID,
        phase: slot.phase,
        text: slot.text,
        verbatimJSON: slot.doneItemJSON,
      )
    }
  }

  func extractVisibleMessages() -> [DecodedMessageItem] {
    itemsByIndex.keys.sorted().compactMap { idx in
      guard let slot = itemsByIndex[idx],
        slot.type == "message",
        !shouldSuppressText(for: slot)
      else {
        return nil
      }
      return DecodedMessageItem(
        outputIndex: slot.outputIndex,
        itemID: slot.itemID,
        phase: slot.phase,
        text: slot.text,
        verbatimJSON: slot.doneItemJSON,
      )
    }
  }

  func extractPreferredMessageText() -> String {
    let visible = extractVisibleMessages().map(\.text).filter { !$0.isEmpty }
    if !visible.isEmpty {
      return visible.joined(separator: "\n")
    }
    return fallbackOutputText
  }

  func extractRefusals() -> [String] {
    itemsByIndex.keys.sorted().compactMap { idx in
      guard let slot = itemsByIndex[idx], !slot.refusal.isEmpty else { return nil }
      return slot.refusal
    }
  }

  // MARK: - Internal Helpers

  private func shouldSuppressText(for slot: ItemSlot) -> Bool {
    guard suppressesCommentaryForStructuredOutput else { return false }
    guard let phase = slot.phase?.lowercased(), !phase.isEmpty else { return false }
    return phase != "final_answer"
  }

  private func resolveOutputIndex(from obj: JSONObject) -> Int {
    if let explicit = obj["output_index"]?.intValue {
      return explicit
    }
    if let itemID = obj["item_id"]?.stringValue, let known = indexByItemID[itemID] {
      return known
    }
    return itemsByIndex.keys.max() ?? 0
  }

  private mutating func applyAddedItem(_ item: JSONObject, to slot: inout ItemSlot) {
    if let type = item["type"]?.stringValue, !type.isEmpty {
      slot.type = type
    }
    if let id = item["id"]?.stringValue, !id.isEmpty {
      slot.itemID = id
    }
    if let callID = item["call_id"]?.stringValue, !callID.isEmpty {
      slot.callID = callID
    }
    if let name = item["name"]?.stringValue, !name.isEmpty {
      slot.name = name
    }
    if let phase = item["phase"]?.stringValue, !phase.isEmpty {
      slot.phase = phase
    }
    if let enc = item["encrypted_content"]?.stringValue, !enc.isEmpty {
      slot.encryptedContent = enc
    }
    if let args = item["arguments"]?.stringValue, !args.isEmpty, slot.arguments.isEmpty {
      slot.arguments = args
    }
  }

  private mutating func applyDoneItem(_ item: JSONObject, to slot: inout ItemSlot) -> [Emission] {
    applyAddedItem(item, to: &slot)
    slot.doneItemJSON = item.encodedString()

    var emissions: [Emission] = []

    switch slot.type {
    case "reasoning":
      if slot.reasoningText.isEmpty, let summary = item["summary"]?.arrayValue {
        let joined = summary.compactMap { part -> String? in
          part["text"]?.stringValue
        }.joined(separator: "\n")
        if !joined.isEmpty {
          slot.reasoningText = joined
          emissions.append(.reasoningDelta(outputIndex: slot.outputIndex, text: joined))
        }
      }
      if let enc = item["encrypted_content"]?.stringValue, !enc.isEmpty {
        slot.encryptedContent = enc
      }

    case "function_call":
      if let args = item["arguments"]?.stringValue {
        Self.mergeAuthoritativeArguments(args, into: &slot)
      }

    case "message":
      if let contentArr = item["content"]?.arrayValue {
        var extractedText = ""
        for part in contentArr {
          let partType = part["type"]?.stringValue ?? ""
          if partType == "output_text" || partType == "text",
            let t = part["text"]?.stringValue
          {
            extractedText += t
          } else if partType == "refusal",
            let r = part["refusal"]?.stringValue,
            slot.refusal.isEmpty
          {
            slot.refusal += r
          }
        }
        if slot.text.isEmpty && !extractedText.isEmpty {
          slot.text = extractedText
        }
        if !shouldSuppressText(for: slot), !slot.streamedTextDelta, !slot.text.isEmpty {
          slot.streamedTextDelta = true
          let entryID = slot.itemID ?? "resp_msg_\(slot.outputIndex)"
          emissions.append(.textDelta(entryID: entryID, text: slot.text))
        }
      }

    default:
      break
    }

    return emissions
  }

  private mutating func backfillOutput(from responseObj: JSONObject) -> [Emission] {
    guard let output = responseObj["output"]?.arrayValue else {
      return []
    }
    var emissions: [Emission] = []
    for (idx, rawItem) in output.enumerated() {
      guard case .object(let item) = rawItem else { continue }
      var slot = itemsByIndex[idx] ?? ItemSlot(outputIndex: idx)
      emissions.append(contentsOf: applyDoneItem(item, to: &slot))
      itemsByIndex[idx] = slot
      if let itemID = slot.itemID, !itemID.isEmpty {
        indexByItemID[itemID] = idx
      }
    }
    return emissions
  }

  private static func mergeAuthoritativeArguments(_ doneArgs: String, into slot: inout ItemSlot) {
    let trimmedStreamed = slot.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedDone = doneArgs.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedStreamed.isEmpty {
      slot.arguments = doneArgs
      return
    }
    if trimmedDone.isEmpty {
      return
    }
    if trimmedStreamed == trimmedDone {
      return
    }
    // Compare parsed JSON equality if both parse cleanly; if they disagree, flag corruption so L2 can retry!
    if let streamedVal = try? JSONValue.parse(trimmedStreamed),
      let doneVal = try? JSONValue.parse(trimmedDone),
      streamedVal == doneVal
    {
      slot.arguments = doneArgs
    } else {
      slot.hasConflictingDoneArguments = true
    }
  }
}
