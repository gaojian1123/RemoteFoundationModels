import FoundationModels

/// Strips the outer `{"value": ...}` syntax without re-encoding the inner JSON.
///
/// Keep the original tokens for incremental delivery and exact numeric validation.
struct OpenAIOutputEnvelope: Sendable {
  private enum Phase { case open, quote, key, colon, value, content, close, complete, invalid }

  private var phase = Phase.open
  private var key = ""
  private var closers: [Unicode.Scalar] = []
  private var inString = false
  private var escaped = false

  static func unwrap(_ text: String) throws(GeneratedContent.ParsingError) -> String {
    var envelope = Self()
    let inner = envelope.consume(text)
    guard envelope.phase == .complete else {
      throw GeneratedContent.ParsingError(
        rawContent: text, debugDescription: "Expected a JSON object with exactly one 'value' field.",
      )
    }
    return inner
  }

  mutating func consume(_ fragment: String) -> String {
    var inner = ""
    for scalar in fragment.unicodeScalars {
      if phase == .invalid { break }
      if consume(scalar) { inner.unicodeScalars.append(scalar) }
    }
    return inner
  }

  private mutating func consume(_ scalar: Unicode.Scalar) -> Bool {
    if phase == .key {
      if scalar == "\"" {
        let matches = key == "value" || (try? JSONValue.parse("\"\(key)\"")) == "value"
        phase = matches ? .colon : .invalid
      } else if key.utf8.count < 30 {  // Five letters, each possibly encoded as \uXXXX.
        key.unicodeScalars.append(scalar)
      } else {
        phase = .invalid
      }
      return false
    }

    if phase == .content {
      if inString {
        if escaped {
          escaped = false
        } else if scalar == "\\" {
          escaped = true
        } else if scalar == "\"" {
          inString = false
          if closers.isEmpty { phase = .close }
        }
        return true
      }
      if !closers.isEmpty {
        switch scalar {
        case "\"": inString = true
        case "[": closers.append("]")
        case "{": closers.append("}")
        case "]", "}":
          guard closers.popLast() == scalar else {
            phase = .invalid
            return false
          }
          if closers.isEmpty { phase = .close }
        default: break
        }
        return true
      }
      // An unquoted scalar can end at a chunk boundary only once a delimiter arrives.
      switch scalar {
      case "0"..."9", "+", "-", ".", "e", "E", "a", "l", "s", "u", "r": return true
      default: phase = .close
      }
    }

    switch scalar {
    case " ", "\t", "\n", "\r": return false
    default: break
    }
    switch phase {
    case .open where scalar == "{": phase = .quote
    case .quote where scalar == "\"": phase = .key
    case .colon where scalar == ":": phase = .value
    case .value:
      switch scalar {
      case "[": closers.append("]")
      case "\"": inString = true
      case "0"..."9", "-", "t", "f", "n": break
      default:
        phase = .invalid
        return false
      }
      phase = .content
      return true
    case .close where scalar == "}": phase = .complete
    default: phase = .invalid
    }
    return false
  }
}
