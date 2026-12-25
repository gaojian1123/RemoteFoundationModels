import Foundation

/// 4-state incremental `<think>...</think>` / `<thinking>...</thinking>` splitter with
/// partial-tag lookahead across arbitrary chunk boundaries and literal-prefix preservation
/// when structured reasoning arrives.
struct CompatibleTaggedReasoningSplitter: Sendable {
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

  /// Restore a buffered literal prefix only before any tagged reasoning text has streamed.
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
      let trimmed = dropLeadingWhitespace(buffer)
      if trimmed.isEmpty {
        state = .opening(buffer: buffer)
        return out
      }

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

      if Self.openTags.contains(where: { $0.open.hasPrefix(trimmed) }) {
        state = .opening(buffer: buffer)
        return out
      }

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
    for len in stride(from: maxLen, through: 1, by: -1) where tag.hasPrefix(text.suffix(len)) {
      return len
    }
    return 0
  }
}
