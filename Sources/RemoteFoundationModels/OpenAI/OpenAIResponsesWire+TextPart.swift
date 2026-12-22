extension OpenAIResponsesSSEAccumulator {
  /// A Responses text block with its own citation indices and offsets.
  struct TextPart: Sendable {
    private(set) var text = ""
    private var unindexedBytes = 0
    var indexedAnnotations: [Int: JSONValue] = [:]
    private var snapshotAnnotations: [JSONValue] = []

    var hasAnnotations: Bool { !indexedAnnotations.isEmpty || !snapshotAnnotations.isEmpty }

    static func text(in part: JSONValue) -> String? {
      guard part["type"] == "output_text" || part["type"] == "text" else { return nil }
      return part["text"]?.stringValue
    }

    mutating func append(_ delta: String, indexed: Bool) {
      text += delta
      unindexedBytes = indexed ? 0 : unindexedBytes + delta.utf8.count
    }

    // An unindexed tail may already belong to the next part. Never move explicitly indexed bytes.
    mutating func reconcileBoundary(with next: inout String) {
      guard unindexedBytes > 0, !next.isEmpty else { return }
      let tail = text.utf8.suffix(unindexedBytes)
      let count: Int
      if next.utf8.starts(with: tail) {
        count = tail.count
      } else if tail.suffix(next.utf8.count).elementsEqual(next.utf8) {
        count = next.utf8.count
      } else if tail.starts(with: next.utf8) {
        next = String(decoding: tail, as: UTF8.self)
        count = tail.count
      } else {
        return
      }
      text = String(decoding: text.utf8.dropLast(count), as: UTF8.self)
      unindexedBytes = 0
    }

    mutating func merge(_ snapshot: String, annotations values: [JSONValue]? = nil) {
      if snapshot.utf8.starts(with: text.utf8) {
        text = snapshot
      } else if !text.utf8.starts(with: snapshot.utf8) {
        indexedAnnotations.removeAll()
        snapshotAnnotations.removeAll()
        text = snapshot
      }
      unindexedBytes = 0
      if let values { snapshotAnnotations.append(contentsOf: values) }
    }

    // A snapshot can repeat a subset of the streamed citations, in any order.
    var replayAnnotations: JSONValue? {
      guard hasAnnotations else { return nil }
      var annotations = indexedAnnotations
      var seen = Set(annotations.values)
      var next = 0
      for value in snapshotAnnotations where seen.insert(value).inserted {
        while annotations[next] != nil { next += 1 }
        annotations[next] = value
      }
      return .array(annotations.sorted { $0.key < $1.key }.map(\.value))
    }

    var replayBlock: JSONValue {
      var block: JSONObject = ["type": "output_text", "text": .string(text)]
      block.setIfPresent("annotations", replayAnnotations)
      return .object(block)
    }

    static func keepsLayout(of streamed: [String], over content: [JSONValue]) -> Bool {
      let terminal = content.compactMap(text(in:))
      // Adding whole blocks or extending the last block doesn't move earlier offsets.
      guard terminal.count == content.count, !terminal.starts(with: streamed), !streamed.starts(with: terminal),
        !streamed.dropLast().elementsEqual(terminal.dropLast())
      else { return false }
      let original = streamed.joined().utf8
      let snapshot = terminal.joined().utf8
      return original.starts(with: snapshot) || snapshot.starts(with: original)
    }
  }
}
