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
    var annotations: [JSONValue] = []
    var snapshot: JSONObject
  }

  struct DecodedHostedToolItem: Sendable, Equatable {
    var outputIndex: Int
    var type: String
    var item: JSONObject
  }

  enum Emission: Sendable, Equatable {
    case reasoningDelta(outputIndex: Int, text: String)
    case textDelta(entryID: String, text: String)
    case partialImage(entryKey: String, entry: CapturedDataEntry)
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
    var reasoningText: String = ""
    var refusal: String = ""
    var encryptedContent: String?
    var codeText: String = ""
    var emittedPartialImage = false
    var streamedAnnotations: [JSONValue] = []
    var doneItem: JSONObject?
    var emittedTextBytes = 0

    // Wire IDs can arrive late. A slot keeps its channel key even if replay order changes.
    var textEntryID: String { "resp_msg_\(outputIndex)" }
    var imageEntryKey: String { "img_\(outputIndex)" }

    mutating func mergeText(_ snapshot: String) {
      if snapshot.utf8.starts(with: text.utf8) { text = snapshot }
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
      var content = item["content"]?.arrayValue ?? []
      let indices = content.indices.filter { index in
        let type = content[index]["type"]?.stringValue
        return type == "output_text" || type == "text"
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
  private let defaultImageFormat: ModelSupport.ImageOutputFormat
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

  init(
    suppressesCommentaryForStructuredOutput: Bool,
    usesEnvelope: Bool,
    defaultImageFormat: ModelSupport.ImageOutputFormat = .png,
  ) {
    self.suppressesCommentaryForStructuredOutput = suppressesCommentaryForStructuredOutput
    self.usesEnvelope = usesEnvelope
    self.defaultImageFormat = defaultImageFormat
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
      guard let text = obj[isDelta ? "delta" : "text"]?.stringValue, !text.isEmpty else { return [] }
      let outputIndex = resolveOutputIndex(from: obj)
      var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "message")
      if slot.type.isEmpty { slot.type = "message" }
      if let itemID = obj["item_id"]?.stringValue, !itemID.isEmpty {
        slot.itemID = itemID
        indexByItemID[itemID] = outputIndex
      }
      if let phase = obj["phase"]?.stringValue, !phase.isEmpty { slot.phase = phase }
      if isDelta {
        slot.text += text
      } else {
        slot.mergeText(text)
      }
      itemsByIndex[outputIndex] = slot
      return publishText(at: outputIndex)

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

    case "response.output_text.annotation.added":
      if let annotation = obj["annotation"], !annotation.isNull {
        let outputIndex = resolveOutputIndex(from: obj)
        var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "message")
        if slot.type.isEmpty { slot.type = "message" }
        if let itemID = obj["item_id"]?.stringValue, !itemID.isEmpty {
          slot.itemID = itemID
          indexByItemID[itemID] = outputIndex
        }
        slot.streamedAnnotations.append(annotation)
        itemsByIndex[outputIndex] = slot
      }
      return []

    case "response.image_generation_call.partial_image":
      let outputIndex = resolveOutputIndex(from: obj)
      var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "image_generation_call")
      if slot.type.isEmpty { slot.type = "image_generation_call" }
      if slot.status == nil { slot.status = "generating" }
      slot.emittedPartialImage = true
      if let itemID = obj["item_id"]?.stringValue, !itemID.isEmpty {
        slot.itemID = itemID
        indexByItemID[itemID] = outputIndex
      }
      itemsByIndex[outputIndex] = slot
      guard let b64 = obj["partial_image_b64"]?.stringValue, !b64.isEmpty else { return [] }
      let partialIndex = obj["partial_image_index"]?.intValue ?? 0
      if let entry = OpenAIResponsesDataEntryBuilder.makePartialImage(
        outputIndex: outputIndex,
        itemID: slot.itemID,
        partialIndex: partialIndex,
        base64: b64,
        outputFormat: obj["output_format"]?.stringValue,
        fallbackFormat: defaultImageFormat,
        size: obj["size"]?.stringValue,
        quality: obj["quality"]?.stringValue,
        background: obj["background"]?.stringValue,
      ) {
        return [.partialImage(entryKey: slot.imageEntryKey, entry: entry)]
      }
      return []

    case "response.image_generation_call.in_progress",
      "response.image_generation_call.generating",
      "response.image_generation_call.completed":
      let outputIndex = resolveOutputIndex(from: obj)
      var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "image_generation_call")
      if slot.type.isEmpty { slot.type = "image_generation_call" }
      if eventType.hasSuffix(".in_progress"), slot.status == nil {
        slot.status = "in_progress"
      } else if eventType.hasSuffix(".generating"), slot.status != "completed" {
        slot.status = "generating"
      }
      if let itemID = obj["item_id"]?.stringValue, !itemID.isEmpty {
        slot.itemID = itemID
        indexByItemID[itemID] = outputIndex
      }
      itemsByIndex[outputIndex] = slot
      return []

    case "response.code_interpreter_call_code.delta", "response.code_interpreter_call_code.done":
      let outputIndex = resolveOutputIndex(from: obj)
      var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "code_interpreter_call")
      if slot.type.isEmpty { slot.type = "code_interpreter_call" }
      if let itemID = obj["item_id"]?.stringValue, !itemID.isEmpty {
        slot.itemID = itemID
        indexByItemID[itemID] = outputIndex
      }
      if eventType.hasSuffix(".delta"), let delta = obj["delta"]?.stringValue {
        slot.codeText += delta
      } else if let code = obj["code"]?.stringValue, !code.isEmpty {
        slot.codeText = code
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
      (slot.type == "function_call" || slot.type == "image_generation_call")
        && slot.status != nil && slot.status != "completed"
    }) {
      incompleteReason = "unfinished tool call"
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
      var doneAnnotations: [JSONValue] = []
      var partScalarOffset = 0
      for part in item["content"]?.arrayValue ?? [] {
        let partType = part["type"]?.stringValue
        guard partType == "output_text" || partType == "text" else { continue }
        for rawAnnotation in part["annotations"]?.arrayValue ?? [] {
          if partScalarOffset > 0, var annObj = rawAnnotation.objectValue {
            if let s = annObj["start_index"]?.intValue {
              let shifted = s.addingReportingOverflow(partScalarOffset)
              annObj["start_index"] = shifted.overflow ? nil : .integer(Int64(shifted.partialValue))
            }
            if let e = annObj["end_index"]?.intValue {
              let shifted = e.addingReportingOverflow(partScalarOffset)
              annObj["end_index"] = shifted.overflow ? nil : .integer(Int64(shifted.partialValue))
            }
            if let idx = annObj["index"]?.intValue {
              let shifted = idx.addingReportingOverflow(partScalarOffset)
              annObj["index"] = shifted.overflow ? nil : .integer(Int64(shifted.partialValue))
            }
            doneAnnotations.append(.object(annObj))
          } else {
            doneAnnotations.append(rawAnnotation)
          }
        }
        partScalarOffset += part["text"]?.stringValue?.unicodeScalars.count ?? 0
      }
      let itemAnnotations = doneAnnotations.isEmpty ? slot.streamedAnnotations : doneAnnotations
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
        annotations: visible ? itemAnnotations : [],
        snapshot: item,
      )
    }
  }

  func extractHostedToolItems() -> [DecodedHostedToolItem] {
    orderedIndices.compactMap { idx in
      guard let slot = itemsByIndex[idx] else { return nil }
      switch slot.type {
      case "image_generation_call", "web_search_call", "code_interpreter_call", "file_search_call":
        var item = slot.doneItem ?? JSONObject()
        item["type"] = .string(slot.type)
        if let id = slot.itemID, !id.isEmpty { item["id"] = .string(id) }
        if let status = slot.status, !status.isEmpty { item["status"] = .string(status) }
        if slot.type == "code_interpreter_call", item["code"]?.stringValue?.isEmpty != false,
          !slot.codeText.isEmpty
        {
          item["code"] = .string(slot.codeText)
        }
        return DecodedHostedToolItem(outputIndex: slot.outputIndex, type: slot.type, item: item)
      default:
        return nil
      }
    }
  }

  var hasUnfinishedImageGeneration: Bool {
    itemsByIndex.values.contains { slot in
      guard slot.type == "image_generation_call" else { return false }
      let hasFinalResult = slot.doneItem?["result"]?.stringValue?.isEmpty == false
      if slot.status != nil && slot.status != "completed" { return true }
      return slot.emittedPartialImage && !hasFinalResult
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
    if slot.type == "function_call" || slot.type == "image_generation_call",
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
  }

  private mutating func applyDoneItem(_ item: JSONObject, to slot: inout ItemSlot) -> [Emission] {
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
        for part in content where part["type"]?.stringValue == "refusal" && slot.refusal.isEmpty {
          slot.refusal = part["refusal"]?.stringValue ?? ""
        }
        slot.mergeText(Self.messageText(content))
      }
    default:
      break
    }

    return emissions
  }

  private static func messageText(_ content: [JSONValue]) -> String {
    content.compactMap { part in
      let type = part["type"]?.stringValue
      return type == "output_text" || type == "text" ? part["text"]?.stringValue : nil
    }.joined()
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

    func completes(_ slot: ItemSlot) -> Bool {
      if id != nil && slot.itemID != nil { return false }
      if let phase, let previous = slot.phase, phase != previous { return false }
      return text.utf8.starts(with: slot.text.utf8)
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
    if !fallbackOutputText.isEmpty {
      let slots = orderedIndices.compactMap { itemsByIndex[$0] }
      let messages = slots.filter { $0.type == "message" }
      let visible = messages.filter { !shouldSuppressText(for: $0) }
      // A gateway may concatenate just the commentary or include blank message slots too.
      if usesEnvelope, slots.contains(where: { $0.type == "function_call" }),
        visible.allSatisfy({ $0.text.allSatisfy(\.isWhitespace) }),
        messages.map(\.text).joined() == fallbackOutputText
          || messages.filter({ shouldSuppressText(for: $0) }).map(\.text).joined() == fallbackOutputText
      {
        fallbackOutputText = ""
      } else if visible.count == 1, var slot = visible.first {
        slot.mergeText(fallbackOutputText)
        itemsByIndex[slot.outputIndex] = slot
      }
    }
    if suppressesCommentaryForStructuredOutput || !fallbackOutputText.isEmpty {
      for index in orderedIndices {
        emissions.append(contentsOf: emitText(at: index))
      }
    }
    return emissions
  }
}
