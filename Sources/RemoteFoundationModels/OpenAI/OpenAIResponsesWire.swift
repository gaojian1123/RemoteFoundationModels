import Foundation

/// Incremental SSE & unary JSON accumulator for the OpenAI Responses API (`POST .../responses`).
struct OpenAIResponsesSSEAccumulator: Sendable {
  struct DecodedReasoningItem: Sendable, Equatable {
    var outputIndex: Int
    var visibleText: String
    var encryptedContent: String?
    var replayJSON: String?
  }

  struct DecodedFunctionCall: Sendable, Equatable {
    var outputIndex: Int
    var callID: String
    var name: String
    var arguments: OpenAIToolArguments
    var replayJSON: String?
  }

  struct DecodedMessageItem: Sendable, Equatable {
    var order: Int
    var entryKey: String
    var phase: String?
    var visibleText: String?
    var snapshot: JSONObject
  }

  enum Emission: Sendable, Equatable {
    case reasoningDelta(outputIndex: Int, text: String)
    case textDelta(entryID: String, text: String)
  }

  private struct TextPart: Sendable {
    var text = ""
    var annotations: [Int: JSONValue] = [:]

    static func text(in part: JSONValue) -> String? {
      guard part["type"] == "output_text" || part["type"] == "text" else { return nil }
      return part["text"]?.stringValue
    }

    mutating func merge(_ snapshot: String, annotations values: [JSONValue]? = nil) {
      if snapshot.utf8.starts(with: text.utf8) {
        text = snapshot
      } else if !text.utf8.starts(with: snapshot.utf8) {
        annotations.removeAll()
        text = snapshot
      }
      // Snapshot arrays can omit earlier citations. Only streamed indices are authoritative.
      if let values, !values.isEmpty {
        var seen = Set(annotations.values)
        var next = 0
        for (index, value) in values.enumerated() where seen.insert(value).inserted {
          next = max(next, index)
          while annotations[next] != nil { next += 1 }
          annotations[next] = value
        }
      }
    }

    var replayBlock: JSONValue {
      var block: JSONObject = ["type": "output_text", "text": .string(text)]
      block.setIfPresent("annotations", replayAnnotations)
      return .object(block)
    }

    var replayAnnotations: JSONValue? {
      guard !annotations.isEmpty else { return nil }
      return .array(annotations.sorted { $0.key < $1.key }.map(\.value))
    }
  }

  private struct ItemSlot: Sendable {
    var outputIndex: Int
    var type: String = ""
    var itemID: String?
    var status: String?
    var callID: String?
    var name: String?
    var arguments = OpenAIToolArguments()
    var phase: String?
    var text: String = ""
    var textParts: [Int: TextPart] = [:]
    var activePart = 0
    var completedPartText: String?
    var reasoningText: String = ""
    var refusal: String = ""
    var encryptedContent: String?
    var doneItem: JSONObject?
    var emittedTextBytes = 0

    // Wire IDs can arrive late. A slot keeps its channel key even if replay order changes.
    var textEntryID: String { "resp_msg_\(outputIndex)" }

    mutating func mergeText(_ snapshot: String) {
      if snapshot.utf8.starts(with: text.utf8) { text = snapshot }
    }

    var orderedParts: [(key: Int, value: TextPart)] {
      textParts.sorted { $0.key < $1.key }
    }

    mutating func mergeRefusal(_ value: String) {
      if value.utf8.starts(with: refusal.utf8) { refusal = value }
    }

    mutating func flushCompletedParts() {
      if let completedPartText {
        mergeText(completedPartText)
        self.completedPartText = nil
      }
    }

    mutating func appendText(_ delta: String, at index: Int?) {
      flushCompletedParts()
      if let index { activePart = index }
      text += delta
      textParts[activePart, default: TextPart()].text += delta
    }

    mutating func completePart(_ value: String, at index: Int, annotations: [JSONValue]? = nil) {
      textParts[index, default: TextPart()].merge(value, annotations: annotations)
      if index >= activePart, index < Int.max { activePart = index + 1 }
      // A part can supply a suffix, but a later item snapshot can still disagree before publication.
      let candidate = orderedParts.map(\.value.text).joined()
      completedPartText =
        candidate.utf8.count > text.utf8.count && candidate.utf8.starts(with: text.utf8) ? candidate : nil
    }

    // Some streams never repeat an added item's ID in a final snapshot.
    var replayJSON: String? {
      if let doneItem { return doneItem.encodedString() }
      guard let itemID else { return nil }
      return JSONValue.object(["type": .string(type), "id": .string(itemID)]).encodedString()
    }

    func messageSnapshot(forEnvelope: Bool) -> JSONObject? {
      guard doneItem != nil || itemID != nil || !text.isEmpty else { return nil }
      var item = doneItem ?? JSONObject()
      item["type"] = "message"
      item["role"] = "assistant"
      if let itemID { item["id"] = .string(itemID) }
      if let phase { item["phase"] = .string(phase) }
      // Restore part boundaries before adding any aggregate suffix. Offsets are part-local.
      let snapshot = item["content"]?.arrayValue ?? []
      var content = snapshot
      for (index, part) in orderedParts {
        if snapshot.indices.contains(index) {
          guard TextPart.text(in: snapshot[index]) != nil, var block = snapshot[index].objectValue
          else { continue }
          block["text"] = .string(part.text)
          content[index] = .object(block)
        } else {
          content.append(part.replayBlock)
        }
      }
      if !text.utf8.starts(with: OpenAIResponsesSSEAccumulator.messageText(content).utf8) { content = snapshot }
      // An unindexed delta can span parts. Restore citations only after choosing the text layout.
      let indices = content.indices.filter { TextPart.text(in: content[$0]) != nil }
      for index in indices where index < snapshot.count {
        guard let part = textParts[index], let annotations = part.replayAnnotations,
          var block = content[index].objectValue, let value = block["text"]?.stringValue,
          value.utf8.elementsEqual(part.text.utf8)
        else { continue }
        block["annotations"] = annotations
        content[index] = .object(block)
      }
      let stored = indices.compactMap { content[$0]["text"]?.stringValue }.joined()
      let matches = text.utf8.starts(with: stored.utf8)
      if forEnvelope && !matches {
        // mergeText rejected this snapshot. Its text and annotations do not describe the validated answer.
        content = [["type": "output_text", "text": .string(text)]]
      } else if text.utf8.count > stored.utf8.count, matches {
        if let last = indices.last, var part = content[last].objectValue {
          let suffix = String(decoding: text.utf8.dropFirst(stored.utf8.count), as: UTF8.self)
          part["text"] = .string((part["text"]?.stringValue ?? "") + suffix)
          content[last] = .object(part)
        } else {
          content.append(["type": "output_text", "text": .string(text)])
        }
      }
      item["content"] = .array(content)
      return item
    }
  }

  private let suppressesCommentaryForStructuredOutput: Bool
  let usesEnvelope: Bool
  private var pendingEnvelopeIndices: Set<Int> = []
  private var itemsByIndex: [Int: ItemSlot] = [:]
  private var indexByItemID: [String: Int] = [:]
  private var indexByCallID: [String: Int] = [:]
  private var replayPositions: [Int: Int] = [:]

  func replayOrder(for outputIndex: Int) -> Int {
    replayPositions[outputIndex] ?? outputIndex
  }

  private var orderedIndices: [Int] {
    itemsByIndex.keys.sorted { replayOrder(for: $0) < replayOrder(for: $1) }
  }

  private(set) var usage: RemoteTokenUsage = .zero
  private(set) var fallbackOutputText: String = ""
  private(set) var seenCompleted: Bool = false
  private(set) var seenDoneSentinel: Bool = false
  private(set) var incompleteReason: String?
  private(set) var wireErrorPayload: JSONObject?

  init(suppressesCommentaryForStructuredOutput: Bool, usesEnvelope: Bool) {
    self.suppressesCommentaryForStructuredOutput = suppressesCommentaryForStructuredOutput
    self.usesEnvelope = usesEnvelope
  }

  private static let cancelledErrorPayload = JSONObject([
    ("status", .string("cancelled")),
    ("message", .string("Response was cancelled.")),
  ])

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

    if let error = event.explicitErrorPayload {
      wireErrorPayload = error
      return []
    }
    guard let obj = try? JSONObject.parse(trimmed) else { return [] }

    let eventType = (obj["type"]?.stringValue ?? rawEventName ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    if eventType == "response.cancelled"
      || eventType == "response.canceled"
      || RemoteHTTPClient.hasCancellationStatus(in: obj)
    {
      wireErrorPayload = Self.cancelledErrorPayload
      return []
    }

    if RemoteHTTPClient.hasFailureStatus(in: obj)
      || RemoteHTTPClient.hasExplicitEmbeddedError(in: obj)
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
        if slot.arguments.text.isEmpty {
          slot.arguments.append(item["arguments"])
        }
        itemsByIndex[outputIndex] = slot
        if let itemID = slot.itemID, !itemID.isEmpty {
          indexByItemID[itemID] = outputIndex
        }
        return publishText(at: outputIndex)
      }
      return []

    case "response.output_text.delta", "response.output_text.done":
      let isDelta = eventType == "response.output_text.delta"
      let contentIndex = obj["content_index"]?.intValue
      guard (contentIndex ?? 0) >= 0, let text = obj[isDelta ? "delta" : "text"]?.stringValue,
        !text.isEmpty || (!isDelta && contentIndex != nil)
      else { return [] }
      let outputIndex = prepareMessage(from: obj)
      if isDelta {
        itemsByIndex[outputIndex]?.appendText(text, at: contentIndex)
      } else {
        if let contentIndex {
          itemsByIndex[outputIndex]?.completePart(text, at: contentIndex)
        } else {
          // An unindexed completion describes the whole message, not part zero.
          itemsByIndex[outputIndex]?.mergeText(text)
        }
        itemsByIndex[outputIndex]?.flushCompletedParts()
      }
      return publishText(at: outputIndex)

    case "response.output_text.annotation.added":
      guard let annotation = obj["annotation"]?.objectValue,
        let index = obj["annotation_index"]?.intValue, index >= 0,
        let part = obj["content_index"]?.intValue, part >= 0
      else { return [] }
      let outputIndex = prepareMessage(from: obj)
      itemsByIndex[outputIndex]?.textParts[part, default: TextPart()].annotations[index] = .object(annotation)
      return []

    case "response.content_part.added", "response.content_part.done":
      guard let part = obj["part"], let index = obj["content_index"]?.intValue, index >= 0 else { return [] }
      let completed = eventType == "response.content_part.done"
      if let text = TextPart.text(in: part) {
        let outputIndex = prepareMessage(from: obj)
        let annotations = part["annotations"]?.arrayValue
        if completed {
          itemsByIndex[outputIndex]?.completePart(text, at: index, annotations: annotations)
        } else {
          itemsByIndex[outputIndex]?.activePart = index
          itemsByIndex[outputIndex]?.textParts[index, default: TextPart()].merge(text, annotations: annotations)
        }
      } else if completed, part["type"] == "refusal", let refusal = part["refusal"]?.stringValue, !refusal.isEmpty {
        let outputIndex = prepareMessage(from: obj)
        itemsByIndex[outputIndex]?.mergeRefusal(refusal)
      }
      return []

    case "response.refusal.delta":
      if let delta = obj["delta"]?.stringValue, !delta.isEmpty {
        let outputIndex = prepareMessage(from: obj)
        itemsByIndex[outputIndex]?.refusal += delta
      }
      return []

    case "response.refusal.done":
      if let refusal = obj["refusal"]?.stringValue, !refusal.isEmpty {
        let outputIndex = prepareMessage(from: obj)
        itemsByIndex[outputIndex]?.mergeRefusal(refusal)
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
      guard let delta = obj["delta"], !delta.isNull else { return [] }
      let outputIndex = resolveOutputIndex(from: obj)
      var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "function_call")
      if slot.type.isEmpty { slot.type = "function_call" }
      if let itemID = obj["item_id"]?.stringValue, !itemID.isEmpty {
        slot.itemID = itemID
        indexByItemID[itemID] = outputIndex
      }
      slot.arguments.append(delta)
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
        indexByCallID[callID] = outputIndex
      }
      if let name = obj["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
        slot.name = name
      }
      slot.arguments.mergeFinal(obj["arguments"])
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
      return emissions + publishText(at: outputIndex)

    case "response.completed", "response.incomplete":
      return finishResponse(obj, incompleteEvent: eventType == "response.incomplete")

    case "response.failed", "error":
      wireErrorPayload = obj
      return []

    default:
      if eventType.isEmpty,
        RemoteHTTPClient.hasFlatErrorEnvelope(in: obj, unlessPresent: ["response", "output", "delta", "item"])
      {
        wireErrorPayload = obj
      }
      return []
    }
  }

  mutating func ingestNonStreamingJSON(_ root: JSONObject) -> [Emission] {
    if RemoteHTTPClient.hasCancellationStatus(in: root) {
      wireErrorPayload = Self.cancelledErrorPayload
      return []
    }
    if RemoteHTTPClient.hasFailureStatus(in: root)
      || RemoteHTTPClient.hasExplicitEmbeddedError(in: root)
      || RemoteHTTPClient.hasFlatErrorEnvelope(in: root, unlessPresent: ["output", "output_text"])
    {
      wireErrorPayload = root
      return []
    }
    return finishResponse(root, incompleteEvent: false)
  }

  private mutating func finishResponse(_ root: JSONObject, incompleteEvent: Bool) -> [Emission] {
    let nested = root["response"]?.objectValue
    let response = nested ?? root
    if RemoteHTTPClient.hasFlatErrorEnvelope(in: response, unlessPresent: ["output", "output_text"]) {
      wireErrorPayload = root
      return []
    }
    let statuses = RemoteHTTPClient.completionStatuses(in: root, nested: nested)
    guard statuses.allSatisfy({ $0 == "completed" || $0 == "incomplete" }) else {
      wireErrorPayload = ["message": "Responses returned a nonterminal status instead of a completed response."]
      return []
    }
    if let usageObj = response["usage"]?.objectValue ?? root["usage"]?.objectValue {
      usage = OpenAITokenUsageParser.parse(from: usageObj)
    }
    if let outputText = response["output_text"]?.stringValue, !outputText.isEmpty {
      fallbackOutputText = outputText
    }
    let emissions = backfillOutput(from: response)
    if incompleteEvent || statuses.contains("incomplete") {
      incompleteReason =
        response["incomplete_details"]?["reason"]?.stringValue
        ?? root["incomplete_details"]?["reason"]?.stringValue ?? "unknown"
    } else if itemsByIndex.values.contains(where: { slot in
      slot.type == "function_call" && slot.status != nil && slot.status != "completed"
    }) {
      incompleteReason = "unfinished function call"
    } else {
      seenCompleted = true
    }
    return emissions
  }

  // MARK: - Extraction

  func extractReasoningItems() -> [DecodedReasoningItem] {
    orderedIndices.compactMap { idx in
      guard let slot = itemsByIndex[idx], slot.type == "reasoning" else { return nil }
      let hasContent =
        !slot.reasoningText.isEmpty
        || !(slot.encryptedContent?.isEmpty ?? true)
        || slot.doneItem != nil
      guard hasContent else { return nil }
      return DecodedReasoningItem(
        outputIndex: slot.outputIndex,
        visibleText: slot.reasoningText,
        encryptedContent: slot.encryptedContent,
        replayJSON: slot.replayJSON,
      )
    }
  }

  func extractFunctionCalls() -> [DecodedFunctionCall] {
    orderedIndices.compactMap { idx in
      guard let slot = itemsByIndex[idx], slot.type == "function_call" else { return nil }
      return DecodedFunctionCall(
        outputIndex: slot.outputIndex,
        callID: (slot.callID ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
        name: (slot.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
        arguments: slot.arguments,
        replayJSON: slot.replayJSON,
      )
    }
  }

  func extractMessages() -> [DecodedMessageItem] {
    // A single answer can span several message IDs, including items held only for replay.
    var envelope = OpenAIOutputEnvelope()
    return orderedIndices.compactMap { idx in
      guard let slot = itemsByIndex[idx], slot.type == "message" else { return nil }
      let visible = !slot.text.isEmpty && !shouldSuppressText(for: slot)
      let unwrap = usesEnvelope && visible
      guard var item = slot.messageSnapshot(forEnvelope: unwrap) else { return nil }
      if unwrap, var content = item["content"]?.arrayValue {
        for index in content.indices {
          guard var part = content[index].objectValue, part["type"] == "output_text" || part["type"] == "text",
            let text = part["text"]?.stringValue
          else { continue }
          let inner = envelope.consume(text)
          guard inner != text else { continue }
          part["text"] = .string(inner)
          // Citation offsets refer to the original text, not the unwrapped fragment.
          part["annotations"] = nil
          content[index] = .object(part)
        }
        item["content"] = .array(content)
      }
      return DecodedMessageItem(
        order: replayOrder(for: idx),
        entryKey: slot.textEntryID,
        phase: slot.phase,
        visibleText: visible ? slot.text : nil,
        snapshot: item,
      )
    }
  }

  func extractRefusals() -> [String] {
    orderedIndices.compactMap { idx in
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

  private mutating func publishText(at index: Int) -> [Emission] {
    guard let slot = itemsByIndex[index], slot.type == "message" else { return [] }
    guard usesEnvelope else {
      if suppressesCommentaryForStructuredOutput, slot.phase == nil { return [] }
      return emitText(at: index)
    }

    // A phase identifies the answer, not its end. Stream the first unfinished message
    // but don't let a later one advance the same JSON parser until this item is done.
    pendingEnvelopeIndices.insert(index)
    var emissions: [Emission] = []
    for pending in pendingEnvelopeIndices.sorted() {
      guard let message = itemsByIndex[pending], message.phase != nil else { break }
      emissions.append(contentsOf: emitText(at: pending))
      guard message.doneItem != nil || shouldSuppressText(for: message) else { break }
      pendingEnvelopeIndices.remove(pending)
    }
    return emissions
  }

  private mutating func emitText(at index: Int) -> [Emission] {
    guard var slot = itemsByIndex[index], slot.type == "message",
      slot.text.utf8.count > slot.emittedTextBytes, !shouldSuppressText(for: slot)
    else { return [] }
    // A delta can end between scalars of a single grapheme.
    let suffix = String(decoding: slot.text.utf8.dropFirst(slot.emittedTextBytes), as: UTF8.self)
    slot.emittedTextBytes = slot.text.utf8.count
    itemsByIndex[index] = slot
    return [.textDelta(entryID: slot.textEntryID, text: suffix)]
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

  private mutating func prepareMessage(from obj: JSONObject) -> Int {
    let index = resolveOutputIndex(from: obj)
    if itemsByIndex[index]?.type.isEmpty ?? true {
      itemsByIndex[index, default: ItemSlot(outputIndex: index)].type = "message"
    }
    if let id = obj["item_id"]?.stringValue, !id.isEmpty {
      itemsByIndex[index]?.itemID = id
      indexByItemID[id] = index
    }
    if let phase = obj["phase"]?.stringValue, !phase.isEmpty { itemsByIndex[index]?.phase = phase }
    return index
  }

  private mutating func applyAddedItem(_ item: JSONObject, to slot: inout ItemSlot) {
    if let type = item["type"]?.stringValue, !type.isEmpty {
      slot.type = type
    }
    if let id = item["id"]?.stringValue, !id.isEmpty {
      slot.itemID = id
    }
    if let status = item["status"]?.stringValue {
      slot.status = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    if slot.type == "function_call",
      RemoteHTTPClient.hasCancellationStatus(in: item) || RemoteHTTPClient.hasFailureStatus(in: item)
        || RemoteHTTPClient.hasExplicitEmbeddedError(in: item)
    {
      wireErrorPayload = item
    }
    if let callID = item["call_id"]?.stringValue, !callID.isEmpty {
      slot.callID = callID
      indexByCallID[callID] = slot.outputIndex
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
    if slot.type == "message", let content = item["content"]?.arrayValue {
      for (index, part) in content.enumerated() {
        guard let text = TextPart.text(in: part) else { continue }
        slot.textParts[index, default: TextPart()].merge(text, annotations: part["annotations"]?.arrayValue)
      }
    }
  }

  private mutating func applyDoneItem(_ item: JSONObject, to slot: inout ItemSlot) -> [Emission] {
    var item = item
    if slot.type == "message", let content = item["content"]?.arrayValue,
      slot.textParts.values.contains(where: { !$0.text.isEmpty && !$0.annotations.isEmpty })
    {
      let parts = slot.orderedParts.map(\.value)
      let streamed = parts.map(\.text)
      let terminal = content.compactMap(TextPart.text(in:))
      // Part-local offsets cannot follow a split or joined block. Keep the cited layout.
      if terminal.count == content.count, streamed != terminal,
        streamed.joined().utf8.elementsEqual(terminal.joined().utf8)
      {
        item["content"] = .array(parts.map(\.replayBlock))
      }
    }
    applyAddedItem(item, to: &slot)
    var snapshot = slot.doneItem ?? JSONObject()
    for (key, value) in item where !value.isNull {
      snapshot[key] = value
    }
    if let id = slot.itemID { snapshot["id"] = .string(id) }
    slot.doneItem = snapshot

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
    case "function_call":
      slot.arguments.mergeFinal(item["arguments"])

    case "message":
      if let content = item["content"]?.arrayValue {
        for part in content where part["type"] == "refusal" {
          if let refusal = part["refusal"]?.stringValue { slot.mergeRefusal(refusal) }
        }
        slot.mergeText(Self.messageText(content))
      }
      slot.flushCompletedParts()
    default:
      break
    }

    return emissions
  }

  private static func messageText(_ content: [JSONValue]) -> String {
    content.compactMap(TextPart.text(in:)).joined()
  }

  private func knownIndex(for item: JSONObject) -> Int? {
    item["id"]?.stringValue.flatMap { indexByItemID[$0] }
      ?? item["call_id"]?.stringValue.flatMap { indexByCallID[$0] }
  }

  private struct TerminalMessage {
    let position: Int
    let id: String?
    let phase: String?
    let text: String

    private func canMatch(_ slot: ItemSlot) -> Bool {
      if id != nil && slot.itemID != nil { return false }
      if let phase, let previous = slot.phase, phase != previous { return false }
      return true
    }

    func completes(_ slot: ItemSlot) -> Bool {
      canMatch(slot) && text.utf8.starts(with: (slot.completedPartText ?? slot.text).utf8)
    }

    func shortens(_ slot: ItemSlot) -> Bool {
      !text.isEmpty && canMatch(slot) && (slot.completedPartText ?? slot.text).utf8.starts(with: text.utf8)
    }
  }

  private func terminalMatches(_ output: [JSONValue]) -> [Int: Int] {
    guard !itemsByIndex.isEmpty, !output.isEmpty else { return [:] }
    var matches: [Int: Int] = [:]
    var messages: [TerminalMessage] = []
    for (position, item) in output.enumerated() {
      if let object = item.objectValue, let index = knownIndex(for: object) {
        matches[position] = index
      } else if item["type"]?.stringValue == "message", let content = item["content"]?.arrayValue {
        messages.append(
          TerminalMessage(
            position: position, id: item["id"]?.stringValue, phase: item["phase"]?.stringValue,
            text: Self.messageText(content),
          ))
      }
    }

    // Reserve explicit IDs. Newly inserted reasoning can shift message indices
    // without changing their relative order, even when several prefixes overlap.
    guard !messages.isEmpty else { return matches }
    let reserved = Set(matches.values)
    var candidates = itemsByIndex.values.filter {
      $0.type == "message" && $0.refusal.isEmpty && !reserved.contains($0.outputIndex)
    }.sorted { $0.outputIndex < $1.outputIndex }
    guard !candidates.isEmpty else { return matches }

    // A partial snapshot can omit streamed messages or add terminal-only ones.
    var ordered: [Int: Int] = [:]
    var nextMessage = 0
    var nextSlot = 0
    while nextMessage < messages.count, nextSlot < candidates.count {
      let message = messages[nextMessage]
      let slot = candidates[nextSlot]
      if message.completes(slot) {
        ordered[message.position] = slot.outputIndex
        nextMessage += 1
        nextSlot += 1
      } else if messages.count > candidates.count {
        nextMessage += 1
      } else {
        nextSlot += 1
      }
    }
    if ordered.count == min(messages.count, candidates.count) {
      for (position, index) in ordered { matches[position] = index }
      return matches
    }

    // For partial or reordered snapshots, give the least ambiguous matches first choice.
    var ranked = messages.map { message in
      (message: message, count: candidates.count(where: message.completes))
    }
    ranked.sort { $0.count < $1.count }
    for (message, count) in ranked where count > 0 {
      if let index = candidates.firstIndex(where: message.completes) {
        matches[message.position] = candidates.remove(at: index).outputIndex
      }
    }
    // A gateway can return a shorter prefix under a late ID. Never displace a fuller match.
    let unmatched = messages.filter { matches[$0.position] == nil }
    for message in unmatched {
      let compatible = candidates.filter(message.shortens)
      guard compatible.count == 1, let slot = compatible.first,
        unmatched.count(where: { $0.shortens(slot) }) == 1
      else { continue }
      matches[message.position] = slot.outputIndex
    }
    return matches
  }

  private mutating func mergeReplayOrder(streamed: [Int], terminal: [Int]) {
    guard !streamed.isEmpty, itemsByIndex.count > streamed.count else { return }
    let existing = Set(streamed)
    let matched = terminal.filter(existing.contains)
    if matched == streamed {
      // A complete snapshot consistent with the stream already specifies the full order.
      for (position, index) in terminal.enumerated() { replayPositions[index] = position }
      return
    }
    // A reordered snapshot can identify the anchors but cannot reorder the
    // original stream. Consume them in wire order so their gaps remain available.
    var anchors = matched.sorted()[...]
    var remaining = streamed[...]
    var pending: [Int] = []
    var order: [Int] = []
    var waitingForReasoning: Int?

    // Fill gaps in the original stream first. Extra items precede the next
    // matched anchor; their temporary storage keys never determine replay order.
    func flush(before anchor: Int?) {
      var deferredCalls: [Int] = []
      for inserted in pending {
        while let first = remaining.first, first != anchor, first <= order.count {
          order.append(remaining.removeFirst())
        }
        if let anchor, anchor <= order.count,
          itemsByIndex[anchor]?.type == "function_call", itemsByIndex[inserted]?.type == "function_call"
        {
          // Only a conflicting call yields its position to an already streamed call.
          deferredCalls.append(inserted)
        } else {
          order.append(inserted)
        }
      }
      pending = deferredCalls
    }

    for index in terminal {
      if existing.contains(index) {
        let anchor = anchors.removeFirst()
        if waitingForReasoning == nil { flush(before: anchor) }
        while let next = remaining.first, next <= anchor { order.append(remaining.removeFirst()) }
        // Keep a displaced reasoning item and its supplements together, before
        // any subsequent streamed call omitted from the terminal snapshot.
        if anchor == waitingForReasoning {
          order.append(contentsOf: pending)
          pending.removeAll(keepingCapacity: true)
          waitingForReasoning = nil
        }
        if index > anchor, itemsByIndex[index]?.type == "reasoning" {
          waitingForReasoning = max(waitingForReasoning ?? index, index)
        }
      } else {
        pending.append(index)
      }
    }
    flush(before: nil)
    order.append(contentsOf: remaining)
    for (position, index) in order.enumerated() { replayPositions[index] = position }
  }

  private mutating func backfillOutput(from responseObj: JSONObject) -> [Emission] {
    let output = responseObj["output"]?.arrayValue ?? []
    var emissions: [Emission] = []
    let matches = terminalMatches(output)
    let claimed = Set(matches.values)
    var nextFree = max(output.count, itemsByIndex.count)
    let streamed = itemsByIndex.keys.sorted()
    var terminal: [Int] = []
    var seen: Set<Int> = []
    for (position, rawItem) in output.enumerated() {
      guard case .object(let item) = rawItem else { continue }
      let id = item["id"]?.stringValue
      let callID = item["call_id"]?.stringValue
      let idx: Int
      if let known = matches[position] ?? knownIndex(for: item) {
        idx = known
      } else if let existing = itemsByIndex[position],
        claimed.contains(position) || (item["type"]?.stringValue.map { $0 != existing.type } ?? false)
          || (id != nil && existing.itemID != nil) || (callID != nil && existing.callID != nil)
      {
        // A terminal-only item cannot replace a different item that already streamed.
        while itemsByIndex[nextFree] != nil { nextFree += 1 }
        idx = nextFree
      } else {
        idx = position
      }
      if seen.insert(idx).inserted { terminal.append(idx) }
      var slot = itemsByIndex[idx] ?? ItemSlot(outputIndex: idx)
      emissions.append(contentsOf: applyDoneItem(item, to: &slot))
      itemsByIndex[idx] = slot
      // For envelopes, wait for the reconciled order below before emitting terminal text.
      if !usesEnvelope { emissions.append(contentsOf: publishText(at: idx)) }
      if let itemID = slot.itemID, !itemID.isEmpty {
        indexByItemID[itemID] = idx
      }
    }
    mergeReplayOrder(streamed: streamed, terminal: terminal)
    for index in streamed where !seen.contains(index) { itemsByIndex[index]?.flushCompletedParts() }
    if !fallbackOutputText.isEmpty {
      let slots = orderedIndices.compactMap { itemsByIndex[$0] }
      let messages = slots.filter { $0.type == "message" }
      let visible = messages.filter { !shouldSuppressText(for: $0) }
      let commentary = messages.filter { shouldSuppressText(for: $0) }
      // A gateway may concatenate just the commentary or include blank message slots too.
      if usesEnvelope, slots.contains(where: { $0.type == "function_call" }),
        visible.allSatisfy({ $0.text.allSatisfy(\.isWhitespace) }),
        messages.map(\.text).joined() == fallbackOutputText
          || commentary.map(\.text).joined() == fallbackOutputText
          || commentary.compactMap({ $0.doneItem?["content"]?.arrayValue.map(Self.messageText) }).joined()
            == fallbackOutputText
      {
        fallbackOutputText = ""
      } else if visible.count == 1, var slot = visible.first {
        slot.mergeText(fallbackOutputText)
        itemsByIndex[slot.outputIndex] = slot
      }
    }
    for index in orderedIndices { emissions.append(contentsOf: emitText(at: index)) }
    return emissions
  }
}
