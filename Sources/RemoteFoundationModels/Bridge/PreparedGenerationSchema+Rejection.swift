import Foundation

extension PreparedGenerationSchema {
  /// Unambiguous JSON Schema constraint keywords safe to match anywhere in an error message.
  private static let unambiguousConstraintKeywords: [String] = [
    "exclusiveminimum",
    "exclusivemaximum",
    "minitems",
    "maxitems",
    "minlength",
    "maxlength",
    "multipleof",
    "uniqueitems",
    "additionalproperties",
    "x-order",
    "oneof",
  ]

  /// Common English words that also name JSON Schema keywords; require standalone token matching
  /// plus schema/structured-output context so unrelated errors (such as max_completion_tokens
  /// limits) are never misclassified.
  private static let contextualConstraintKeywords: [String] = [
    "minimum",
    "maximum",
    "pattern",
    "keyword",
  ]

  private static let wholeFormatMarkers: [String] = [
    "json_schema",
    "response_format",
    "text.format",
    "output_config.format",
    "structured output",
  ]

  private static let rejectionSignals: [String] = [
    "unsupported",
    "not support",
    "not allowed",
    "not permitted",
    "unknown keyword",
    "invalid schema",
    "cannot use",
    "is not valid",
    "does not support",
    "unrecognized keyword",
  ]

  private static let formatUnavailableSignals: [String] = [
    "invalid",
    "unavailable",
    "json_object",
  ]

  /// Classifies an HTTP error response into a structured-output rejection category.
  ///
  /// Only HTTP 400 responses participate; all other status codes return `.unrelated`.
  /// Strips provider format paths before matching constraint
  /// keywords and requires explicit schema/keyword context for ambiguous English words such as
  /// `format`, `minimum`, `maximum`, and `pattern`.
  static func classifyRejection(
    statusCode: Int,
    message: String,
    providerCode: String? = nil,
    requiresExplicitConstraint: Bool = false,
  ) -> Rejection {
    guard statusCode == 400 else { return .unrelated }

    let lowered = message.lowercased()
    let codeLower = providerCode?.lowercased() ?? ""
    let stripped =
      lowered
      .replacingOccurrences(of: "response_format", with: "")
      .replacingOccurrences(of: "text.format", with: "")
      .replacingOccurrences(of: "output_config.format", with: "")
      .replacingOccurrences(of: "output format", with: "")

    let mentionsWholeFormat = wholeFormatMarkers.contains { lowered.contains($0) }
    let mentionsSchema =
      containsStandaloneToken("schema", in: stripped)
      || containsStandaloneToken("input_schema", in: stripped) || codeLower.contains("schema")
    let hasExplicitKeywordSignal =
      lowered.contains("unknown keyword") || lowered.contains("unrecognized keyword")
    let hasSchemaContext = mentionsSchema || mentionsWholeFormat || hasExplicitKeywordSignal

    let mentionsUnambiguousConstraint = unambiguousConstraintKeywords.contains { stripped.contains($0) }
    let mentionsContextualConstraint =
      hasSchemaContext
      && contextualConstraintKeywords.contains { containsStandaloneToken($0, in: stripped) }
    let mentionsFormatConstraint =
      containsStandaloneToken("format", in: stripped)
      && (mentionsSchema
        || stripped.contains("'format'")
        || stripped.contains("\"format\"")
        || containsStandaloneToken("keyword", in: stripped)
        || containsStandaloneToken("constraint", in: stripped))

    // "keyword", "maximum" and "JSON schema format" can describe a parameter error
    // rather than a rejected schema keyword. Require a named constraint for Messages.
    let mentionsSpecificConstraint: Bool
    if requiresExplicitConstraint {
      if lowered.contains("unsupported regex feature in pattern field")
        || lowered.contains("invalid regex in pattern field")
      {
        return .constraintUnsupported
      }
      let namesConstraint =
        stripped.contains(
          /(?:\b(?:keyword|constraint)\s*:?\s*|\b(?:schema|input_schema):\s*|[."'`])(?:minimum|maximum|pattern|format)\b/
        )
        || containsStandaloneToken("pattern", in: stripped)
      mentionsSpecificConstraint = mentionsUnambiguousConstraint || (hasSchemaContext && namesConstraint)
    } else {
      mentionsSpecificConstraint =
        mentionsUnambiguousConstraint || mentionsContextualConstraint || mentionsFormatConstraint
    }
    let hasRejectionSignal = rejectionSignals.contains { lowered.contains($0) }

    if mentionsSpecificConstraint && hasRejectionSignal {
      return .constraintUnsupported
    }

    if !requiresExplicitConstraint && !mentionsWholeFormat && mentionsSchema && hasRejectionSignal {
      return .constraintUnsupported
    }

    let hasWholeFormatSignal =
      hasRejectionSignal || formatUnavailableSignals.contains { lowered.contains($0) }
    if !mentionsSpecificConstraint && mentionsWholeFormat && hasWholeFormatSignal {
      return .wholeFormatUnsupported
    }

    return .unrelated
  }

  private static func containsStandaloneToken(_ token: String, in text: String) -> Bool {
    var searchStart = text.startIndex
    while let range = text.range(of: token, range: searchStart..<text.endIndex) {
      let beforeIsWord =
        range.lowerBound > text.startIndex && isTokenWordCharacter(text[text.index(before: range.lowerBound)])
      let afterIsWord = range.upperBound < text.endIndex && isTokenWordCharacter(text[range.upperBound])
      if !beforeIsWord && !afterIsWord {
        return true
      }
      searchStart = range.upperBound
    }
    return false
  }

  private static func isTokenWordCharacter(_ character: Character) -> Bool {
    character.isASCII && (character.isLetter || character.isNumber || character == "_")
  }
}
