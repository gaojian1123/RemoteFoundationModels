import Foundation

extension PreparedGenerationSchema {
  private static let specificConstraintKeywords: [String] = [
    "minimum",
    "maximum",
    "exclusiveminimum",
    "exclusivemaximum",
    "minitems",
    "maxitems",
    "minlength",
    "maxlength",
    "multipleof",
    "uniqueitems",
    "pattern",
    "format",
    "additionalproperties",
    "x-order",
    "oneof",
    "keyword",
  ]

  private static let wholeFormatMarkers: [String] = [
    "json_schema",
    "response_format",
    "text.format",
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
  /// Strips `response_format` and `text.format` before matching specific constraint keywords
  /// so the `"format"` substring inside those parameter names never triggers a false positive.
  static func classifyRejection(
    statusCode: Int,
    message: String,
    providerCode: String? = nil,
  ) -> Rejection {
    guard statusCode == 400 else { return .unrelated }

    let lowered = message.lowercased()
    let codeLower = providerCode?.lowercased() ?? ""
    let stripped =
      lowered
      .replacingOccurrences(of: "response_format", with: "")
      .replacingOccurrences(of: "text.format", with: "")

    let mentionsSpecificConstraint = specificConstraintKeywords.contains { stripped.contains($0) }
    let mentionsWholeFormat = wholeFormatMarkers.contains { lowered.contains($0) }
    let mentionsSchema = lowered.contains("schema") || codeLower.contains("schema")
    let hasRejectionSignal = rejectionSignals.contains { lowered.contains($0) }

    if mentionsSpecificConstraint && hasRejectionSignal {
      return .constraintUnsupported
    }

    if !mentionsWholeFormat && mentionsSchema && hasRejectionSignal {
      return .constraintUnsupported
    }

    let hasWholeFormatSignal =
      hasRejectionSignal || formatUnavailableSignals.contains { lowered.contains($0) }
    if !mentionsSpecificConstraint && mentionsWholeFormat && hasWholeFormatSignal {
      return .wholeFormatUnsupported
    }

    return .unrelated
  }
}
