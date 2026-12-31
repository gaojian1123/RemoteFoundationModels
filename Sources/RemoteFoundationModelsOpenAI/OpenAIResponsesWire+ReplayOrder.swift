import Foundation
import RemoteFoundationModelsCore

extension OpenAIResponsesSSEAccumulator {
  struct TerminalMessage {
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

  func knownIndex(for item: JSONObject) -> Int? {
    if let id = item["id"]?.stringValue, let index = indexByItemID[id] {
      return index
    }
    if let callID = item["call_id"]?.stringValue,
      let type = item["type"]?.stringValue, !type.isEmpty,
      let index = indexByCallID[TypedCallKey(type: type, callID: callID)]
    {
      return index
    }
    return nil
  }

  func terminalMatches(_ output: [JSONValue]) -> [Int: Int] {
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

  mutating func mergeReplayOrder(streamed: [Int], terminal: [Int]) {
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

  mutating func backfillOutput(
    from responseObj: JSONObject,
    capturesToolCalls: Bool,
    toolCallDeltas: inout [OpenAIStreamToolCallDelta],
  ) -> [Emission] {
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
      if capturesToolCalls, slot.type == "function_call" {
        toolCallDeltas.append(.init(slot: .init(index: idx, order: 0), rawObject: item))
      }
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

  mutating func ingestTextDelta(
    _ obj: JSONObject,
    streamExtension: inout (any OpenAIStreamExtension)?,
  ) -> [Emission] {
    let rawDelta = obj["delta"]?.stringValue ?? ""
    if streamExtension == nil, rawDelta.isEmpty { return [] }
    let outputIndex = resolveOutputIndex(from: obj)
    var slot = itemsByIndex[outputIndex] ?? ItemSlot(outputIndex: outputIndex, type: "message")
    if slot.type.isEmpty { slot.type = "message" }
    if let itemID = obj["item_id"]?.stringValue, !itemID.isEmpty {
      slot.itemID = itemID
      indexByItemID[itemID] = outputIndex
    }
    if let phase = obj["phase"]?.stringValue, !phase.isEmpty { slot.phase = phase }

    var emissions: [Emission] = []
    var injectedText = false
    let update = streamExtension?.ingest(payload: obj, streaming: true, toolCalls: [])
    if let update {
      for delta in update.deltas {
        switch delta {
        case .reasoning(let text) where !text.isEmpty:
          extensionReasoningText += text
          emissions.append(.extensionReasoningDelta(text))
        case .text(let text) where !text.isEmpty:
          slot.text += text
          injectedText = true
        case .reasoning, .text:
          break
        }
      }
    }
    if update?.handledMessageContent != true, !rawDelta.isEmpty {
      slot.text += rawDelta
    }
    if update?.handledMessageContent == true || injectedText {
      slot.hasRewrittenText = true
      lastRewrittenTextSlotIndex = outputIndex
    }
    itemsByIndex[outputIndex] = slot
    return emissions + publishText(at: outputIndex)
  }

  mutating func applyStreamExtension(
    payload: JSONObject,
    streaming: Bool,
    toolCalls: [OpenAIStreamToolCallDelta],
    coreEmissions: [Emission],
    includeFinish: Bool,
    streamExtension: inout (any OpenAIStreamExtension)?,
  ) -> [Emission] {
    var extDeltas: [OpenAIExtensionStreamDelta] = []
    var handled = false
    if let update = streamExtension?.ingest(payload: payload, streaming: streaming, toolCalls: toolCalls) {
      handled = update.handledMessageContent
      extDeltas = update.deltas
    }
    if includeFinish, let finished = streamExtension?.finish(), !finished.isEmpty {
      extDeltas.append(contentsOf: finished)
    }
    let hasNonEmptyExtText = extDeltas.contains {
      if case .text(let text) = $0 { return !text.isEmpty }
      return false
    }
    let hasRawSnapshotText =
      coreEmissions.contains {
        if case .textDelta = $0 { return true }
        return false
      }
      || itemsByIndex.values.contains { $0.type == "message" && !$0.text.isEmpty && $0.emittedTextBytes == 0 }
      || !fallbackOutputText.isEmpty
    if handled, !streaming || hasNonEmptyExtText || (lastRewrittenTextSlotIndex == nil && hasRawSnapshotText) {
      hasRewrittenSnapshotText = true
    }
    let suppressCoreText = handled || hasRewrittenSnapshotText
    let keptCore =
      suppressCoreText
      ? coreEmissions.filter {
        if case .textDelta = $0 { return false }
        return true
      }
      : coreEmissions
    return keptCore
      + appendExtensionDeltas(
        extDeltas,
        deferText: streaming && suppressesCommentaryForStructuredOutput && !seenCompleted && incompleteReason == nil,
      )
  }

  mutating func finish(streamExtension: inout (any OpenAIStreamExtension)?) -> [Emission] {
    guard let deltas = streamExtension?.finish(), !deltas.isEmpty else { return [] }
    if !hasRewrittenSnapshotText, let slotIndex = lastRewrittenTextSlotIndex, var slot = itemsByIndex[slotIndex] {
      var emissions: [Emission] = []
      var appendedText = false
      for delta in deltas {
        switch delta {
        case .reasoning(let text) where !text.isEmpty:
          extensionReasoningText += text
          emissions.append(.extensionReasoningDelta(text))
        case .text(let text) where !text.isEmpty:
          slot.text += text
          appendedText = true
        case .reasoning, .text:
          break
        }
      }
      if appendedText {
        itemsByIndex[slotIndex] = slot
        emissions.append(contentsOf: emitText(at: slotIndex))
      }
      return emissions
    }
    return appendExtensionDeltas(deltas, deferText: false)
  }

  private mutating func appendExtensionDeltas(
    _ deltas: [OpenAIExtensionStreamDelta],
    deferText: Bool,
  ) -> [Emission] {
    var emissions: [Emission] = []
    for delta in deltas {
      switch delta {
      case .reasoning(let text) where !text.isEmpty:
        extensionReasoningText += text
        emissions.append(.extensionReasoningDelta(text))
      case .text(let text) where !text.isEmpty:
        extraExtensionText += text
        if !deferText {
          emissions.append(.extensionTextDelta(text))
        }
      case .reasoning, .text:
        break
      }
    }
    return emissions
  }

  mutating func applyAddedItem(_ item: JSONObject, to slot: inout ItemSlot) {
    if let type = item["type"]?.stringValue, !type.isEmpty {
      slot.type = type
    }
    if slot.type == "shell_call" || slot.type == "shell_call_output" || slot.type == "code_interpreter_call" {
      hasObservedContainerToolActivity = true
    }
    if let id = item["id"]?.stringValue, !id.isEmpty {
      slot.itemID = id
    }
    if let status = item["status"]?.stringValue {
      slot.status = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    if slot.type == "function_call" || slot.type == "image_generation_call",
      WireErrorFamily.openAI.hasCancellationStatus(in: item) || WireErrorFamily.openAI.hasFailureStatus(in: item)
        || WireErrorFamily.openAI.hasExplicitEmbeddedError(in: item)
    {
      wireErrorPayload = item
    }
    if let callID = item["call_id"]?.stringValue, !callID.isEmpty {
      slot.callID = callID
      if !slot.type.isEmpty {
        indexByCallID[TypedCallKey(type: slot.type, callID: callID)] = slot.outputIndex
      }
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

  mutating func applyDoneItem(_ item: JSONObject, to slot: inout ItemSlot) -> [Emission] {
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
      if slot.reasoningText.isEmpty {
        for key in ["summary", "content"] {
          guard let parts = item[key]?.arrayValue else { continue }
          let joined = parts.compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
          if !joined.isEmpty {
            slot.reasoningText = joined
            emissions.append(.reasoningDelta(outputIndex: slot.outputIndex, text: joined))
            break
          }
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

  static func messageText(_ content: [JSONValue]) -> String {
    content.compactMap { part in
      let type = part["type"]?.stringValue
      return type == "output_text" || type == "text" ? part["text"]?.stringValue : nil
    }.joined()
  }
}
