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

  mutating func backfillOutput(from responseObj: JSONObject) -> [Emission] {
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
      if capturesToolCallDeltas, slot.type == "function_call" {
        lastToolCallDeltas.append(
          OpenAIStreamToolCallDelta(slot: OpenAIToolCallSlot(index: idx, order: 0), rawObject: item)
        )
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
}
