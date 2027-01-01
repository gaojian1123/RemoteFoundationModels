import Foundation

/// Protocol family whose documented wire error formats and machine-readable codes guide decoding.
package enum WireErrorFamily: Sendable, Equatable {
  /// OpenAI Responses, Chat Completions, OpenRouter, DeepSeek, and OpenAI-compatible gateways.
  case openAI
  /// Native Google Gemini Interactions API and Google RPC model discovery.
  case gemini
}

struct ExtractedErrorPayload: Equatable {
  var code: String?
  var numericStatus: Int?
  var type: String?
  var validationCode: String?
  var status: String?
  var reason: String?
  var message: String?
  var retryDelay: Duration?
}

extension WireErrorFamily {
  private struct Rules: Sendable {
    let envelopeKey: String
    let supportsChoiceCancellation: Bool
    let supportsErrorArrays: Bool
    let supportsFastAPIDetail: Bool
    let quotaCodes: Set<String>
    let quotaSuffixes: [String]
    let treatResourceExhaustedAsQuotaUnlessRateLimited: Bool
    let unauthorizedCodes: Set<String>
    let forbiddenCodes: Set<String>
    let rateLimitCodes: Set<String>
    let contextCodes: Set<String>
    let contextMessageAlternatives: [[String]]
    let guardrailCodes: Set<String>
    let timeoutCodes: Set<String>
    let incompatibleEndpointCodes: Set<String>
    let transientServerCodes: Set<String>

    /// OpenAI Error Codes + OpenRouter/DeepSeek/Gemini OpenAI-compatible & FastAPI 422 gateway conventions.
    ///
    /// Deliberately excludes `"api_error"` from `transientServerCodes` because third-party
    /// gateways reuse it on HTTP 200 parameter rejections.
    static let openAI = Rules(
      envelopeKey: "response",
      supportsChoiceCancellation: true,
      supportsErrorArrays: false,
      supportsFastAPIDetail: true,
      quotaCodes: [
        "insufficient_quota", "credit_balance_exhausted", "billing_hard_limit_reached",
        "billing_not_active", "organization_usage_limit_exceeded", "payment_required", "quota_exceeded",
      ],
      quotaSuffixes: ["_spend_limit_exceeded"],
      treatResourceExhaustedAsQuotaUnlessRateLimited: false,
      unauthorizedCodes: ["invalid_api_key", "authentication_error", "api_key_invalid"],
      forbiddenCodes: ["forbidden", "permission_denied"],
      rateLimitCodes: ["rate_limit_exceeded", "too_many_requests"],
      contextCodes: ["context_length_exceeded", "string_above_max_length"],
      contextMessageAlternatives: [
        ["maximum context length"],
        ["input token count", "exceeds the maximum number of tokens"],
      ],
      guardrailCodes: ["content_filter", "content_policy_violation"],
      timeoutCodes: ["timeout", "deadline_exceeded"],
      incompatibleEndpointCodes: ["not_found", "model_not_found"],
      transientServerCodes: [
        "server_error", "internal_error", "service_unavailable", "server_is_overloaded", "overloaded",
      ],
    )

    /// Google Gemini Interactions API Error Codes + Google RPC (`ErrorInfo`, `RetryInfo`, `RESOURCE_EXHAUSTED`).
    static let gemini = Rules(
      envelopeKey: "interaction",
      supportsChoiceCancellation: false,
      supportsErrorArrays: true,
      supportsFastAPIDetail: false,
      quotaCodes: ["payment_required", "quota_exceeded"],
      quotaSuffixes: [],
      treatResourceExhaustedAsQuotaUnlessRateLimited: true,
      unauthorizedCodes: ["authentication", "unauthenticated", "api_key_invalid"],
      forbiddenCodes: ["permission_denied"],
      rateLimitCodes: ["rate_limit_exceeded", "too_many_requests"],
      contextCodes: ["context_length_exceeded"],
      contextMessageAlternatives: [["input token count", "exceeds the maximum number of tokens"]],
      guardrailCodes: [
        "safety", "recitation", "prohibited_content", "spii", "blocklist",
        "image_safety", "image_prohibited_content", "image_recitation", "image_other", "content_blocked",
      ],
      timeoutCodes: ["deadline_exceeded", "timeout"],
      incompatibleEndpointCodes: ["not_found", "model_not_found", "unimplemented"],
      transientServerCodes: [
        "api_error", "service_unavailable", "unavailable", "internal", "server_error", "overloaded",
      ],
    )
  }

  private var rules: Rules {
    switch self {
    case .openAI: .openAI
    case .gemini: .gemini
    }
  }

  // MARK: - Envelope Detection

  package static func isNonEmptyErrorValue(_ value: JSONValue?) -> Bool {
    guard let value else { return false }
    switch value {
    case .null, .bool(false):
      return false
    case .string(let text):
      return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .array(let items):
      return items.contains(where: { isNonEmptyErrorValue($0) })
    case .object, .bool(true), .integer, .double:
      return true
    }
  }

  /// Checks explicit errors on the root and this protocol family's envelope.
  package func hasExplicitEmbeddedError(in root: JSONObject) -> Bool {
    let rules = rules
    let envelope = root[rules.envelopeKey]
    if Self.isNonEmptyErrorValue(root["error"]) || Self.isNonEmptyErrorValue(envelope?["error"]) {
      return true
    }
    guard rules.supportsErrorArrays else { return false }
    return Self.isNonEmptyErrorValue(root["errors"]) || Self.isNonEmptyErrorValue(envelope?["errors"])
  }

  package func hasCancellationStatus(in root: JSONObject) -> Bool {
    if hasStatus(in: root, matching: "cancelled", or: "canceled") { return true }
    guard rules.supportsChoiceCancellation, let choice = root["choices"]?.arrayValue?.first else { return false }
    return [choice["status"], choice["finish_reason"]].contains {
      let marker = $0?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      return marker == "cancelled" || marker == "canceled"
    }
  }

  package func hasFailureStatus(in root: JSONObject) -> Bool {
    if hasStatus(in: root, matching: "failed", or: "error") { return true }
    for object in [root, root[rules.envelopeKey]?.objectValue] {
      if let status = object?["status"]?.intValue, (400...599).contains(status) { return true }
      if object?["type"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "error" {
        return true
      }
    }
    return false
  }

  /// Returns `true` when a payload-less HTTP 200 JSON object carries a flat top-level error
  /// indicator (`detail`, `message`, `type == "error"`, or `status == "error"`).
  package func hasFlatErrorEnvelope(in root: JSONObject, unlessPresent payloadKeys: [String] = []) -> Bool {
    for key in payloadKeys {
      if let value = root[key], !value.isNull { return false }
    }
    if let detail = root["detail"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
      return true
    }
    if rules.supportsFastAPIDetail,
      Self.extractValidationDetail(from: root["detail"], requirePydanticShape: true) != nil
    {
      return true
    }
    if let message = root["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty {
      return true
    }
    if root["type"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "error" {
      return true
    }
    if root["status"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "error" {
      return true
    }
    return false
  }

  private func hasStatus(in root: JSONObject, matching first: String, or second: String) -> Bool {
    for value in [root["status"], root[rules.envelopeKey]?["status"]] {
      guard let status = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
        continue
      }
      if status == first || status == second { return true }
    }
    return false
  }

  // MARK: - Payload Extraction

  func extractJSONError(from json: JSONValue) -> ExtractedErrorPayload {
    if case .array(let items) = json, let first = items.first {
      return extractJSONError(from: first)
    }
    guard case .object(let root) = json else { return ExtractedErrorPayload() }

    let rules = rules
    let envelope = root[rules.envelopeKey]?.objectValue
    let firstRootErr = rules.supportsErrorArrays ? root["errors"]?.arrayValue?.first(where: { !$0.isNull }) : nil
    let firstEnvErr = rules.supportsErrorArrays ? envelope?["errors"]?.arrayValue?.first(where: { !$0.isNull }) : nil

    let nestedObj =
      root["error"]?.objectValue
      ?? envelope?["error"]?.objectValue
      ?? firstRootErr?.objectValue
      ?? firstEnvErr?.objectValue
      ?? (envelope.flatMap { hasFailureStatus(in: $0) ? $0 : nil })
    let errorObj = nestedObj ?? root
    let sources = [errorObj, envelope, root].compactMap { $0 }

    let inlineMessage =
      root["error"]?.stringValue ?? envelope?["error"]?.stringValue
      ?? firstRootErr?.stringValue ?? firstEnvErr?.stringValue
    let directMessage =
      sources.compactMap { $0["message"]?.stringValue ?? $0["detail"]?.stringValue }.first ?? inlineMessage
    let directType = errorObj["type"]?.stringValue

    var payload = ExtractedErrorPayload(type: directType)
    if rules.supportsFastAPIDetail, directMessage == nil || directType == nil {
      let validation =
        Self.extractValidationDetail(from: errorObj["detail"])
        ?? (nestedObj != nil ? Self.extractValidationDetail(from: root["detail"]) : nil)
      payload.message = directMessage ?? validation?.message
      payload.validationCode = validation?.code
    } else {
      payload.message = directMessage
    }

    payload.status = hasCancellationStatus(in: root) ? "cancelled" : errorObj["status"]?.stringValue

    for source in sources {
      if let numeric = ["code", "status", "status_code"].compactMap({ source[$0]?.intValue })
        .first(where: { (400...599).contains($0) })
      {
        payload.numericStatus = numeric
        break
      }
    }

    if let code = sources.compactMap({ $0["code"] }).first(where: { !$0.isNull }) {
      if let text = code.stringValue {
        payload.code = text
      } else if let intVal = code.intValue, payload.status == nil {
        payload.code = String(intVal)
      }
    }

    // Parse explicitly `@type`-namespaced Google RPC details on both families so Gemini's
    // OpenAI-compatible route retains `API_KEY_INVALID` and `RetryInfo` fidelity.
    if let details = errorObj["details"]?.arrayValue {
      for detail in details {
        guard let obj = detail.objectValue else { continue }
        let typeURL = obj["@type"]?.stringValue ?? ""
        if typeURL.hasSuffix("google.rpc.ErrorInfo"), let reason = obj["reason"]?.stringValue, !reason.isEmpty {
          payload.reason = reason
        } else if typeURL.hasSuffix("google.rpc.RetryInfo"), let raw = obj["retryDelay"]?.stringValue {
          payload.retryDelay = Self.parseProtobufDuration(raw)
        }
      }
    }

    return payload
  }

  // MARK: - Classification

  func classify(
    resolvedStatus: Int?,
    effectiveCode: String?,
    loweredCodes: Set<String>,
    loweredMessage: String,
    message: String,
    retryAfter: Duration?,
    now: Date,
  ) -> WireErrorClassification {
    let rules = rules
    // 1. Cancellation (HTTP 499 / cancelled)
    if resolvedStatus == 499 || !loweredCodes.isDisjoint(with: ["cancelled", "canceled"]) {
      return .cancelled
    }
    // 2. Quota exhaustion MUST precede HTTP 429 rate-limit classification.
    if resolvedStatus == 402 || isQuotaExhausted(codes: loweredCodes, rules: rules) {
      return .remote(.quotaExceeded(statusCode: resolvedStatus, providerCode: effectiveCode, message: message))
    }
    // 3. Authentication & authorization (Google RPC ErrorInfo API_KEY_INVALID overrides HTTP 400).
    if resolvedStatus == 401 || !loweredCodes.isDisjoint(with: rules.unauthorizedCodes) {
      return .remote(.unauthorized(statusCode: resolvedStatus, providerCode: effectiveCode, message: message))
    }
    if resolvedStatus == 403 || !loweredCodes.isDisjoint(with: rules.forbiddenCodes) {
      return .remote(.forbidden(statusCode: resolvedStatus, providerCode: effectiveCode, message: message))
    }
    // 4. Rate limit
    if resolvedStatus == 429 || !loweredCodes.isDisjoint(with: rules.rateLimitCodes) {
      let resetDate = retryAfter.map { now.addingTimeInterval($0.secondsDouble) }
      return .rateLimited(
        statusCode: resolvedStatus, resetDate: resetDate, retryAfter: retryAfter,
        providerCode: effectiveCode, message: message,
      )
    }
    // 5. Context window exceeded (retains minimal prose checks + integer extraction required by FoundationModels).
    if !loweredCodes.isDisjoint(with: rules.contextCodes)
      || rules.contextMessageAlternatives.contains(where: { $0.allSatisfy(loweredMessage.contains) })
    {
      let (contextSize, tokenCount) = Self.parseContextTokens(from: loweredMessage)
      return .contextSizeExceeded(
        statusCode: resolvedStatus, contextSize: contextSize, tokenCount: tokenCount, message: message,
      )
    }
    // 6. Guardrail / safety blocks
    if !loweredCodes.isDisjoint(with: rules.guardrailCodes) {
      return .guardrailViolation(statusCode: resolvedStatus, providerCode: effectiveCode, message: message)
    }
    // 7. Timeouts
    if resolvedStatus == 408 || resolvedStatus == 504 || !loweredCodes.isDisjoint(with: rules.timeoutCodes) {
      return .timeout(
        statusCode: resolvedStatus, retryAfter: retryAfter, providerCode: effectiveCode, message: message,
      )
    }
    // 8. Incompatible endpoint / missing model / unsupported method or media type
    if [404, 405, 410, 415, 501].contains(resolvedStatus)
      || !loweredCodes.isDisjoint(with: rules.incompatibleEndpointCodes)
    {
      return .remote(.incompatibleEndpoint(statusCode: resolvedStatus, providerCode: effectiveCode, message: message))
    }
    // 9. Remote 5xx server failures and documented statusless transient server error codes
    if let status = resolvedStatus, (500...599).contains(status) {
      return .remote(
        .serverError(statusCode: status, providerCode: effectiveCode, retryAfter: retryAfter, message: message)
      )
    }
    if resolvedStatus == nil, !loweredCodes.isDisjoint(with: rules.transientServerCodes) {
      return .remote(
        .serverError(statusCode: nil, providerCode: effectiveCode, retryAfter: retryAfter, message: message)
      )
    }
    // 10. Remaining HTTP status errors (real HTTP status or 4xx numeric status inside payload)
    if let status = resolvedStatus {
      return .remote(
        .httpError(statusCode: status, providerCode: effectiveCode, retryAfter: retryAfter, message: message)
      )
    }
    // 11. Statusless unclassified embedded errors never fabricate HTTP statuses; preserve providerCode directly.
    let trimmedCode = effectiveCode?.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedCode = trimmedCode?.isEmpty == false ? trimmedCode : nil
    return .remote(.providerError(providerCode: normalizedCode, message: message))
  }

  private func isQuotaExhausted(codes: Set<String>, rules: Rules) -> Bool {
    if !codes.isDisjoint(with: rules.quotaCodes) { return true }
    if rules.quotaSuffixes.contains(where: { suffix in codes.contains { $0.hasSuffix(suffix) } }) { return true }
    return rules.treatResourceExhaustedAsQuotaUnlessRateLimited
      && codes.contains("resource_exhausted")
      && !codes.contains("rate_limit_exceeded")
  }

  // MARK: - Protocol-Specific Field Parsers

  /// Extracts a human-readable summary and optional first error type from FastAPI / Pydantic
  /// validation `detail` arrays (such as `[{"loc": ["body", "stream_options"], "msg": "...", "type": "extra_forbidden"}]`).
  ///
  /// When `requirePydanticShape` is `true` (used for HTTP 200 flat-envelope detection), entries must
  /// carry Pydantic's required `loc`, `msg`, and `type` fields so non-error metadata frames are ignored.
  private static func extractValidationDetail(
    from value: JSONValue?,
    requirePydanticShape: Bool = false,
  ) -> (code: String?, message: String)? {
    guard case .array(let items) = value, !items.isEmpty else { return nil }

    var parts: [String] = []
    var firstCode: String?

    for item in items {
      guard case .object(let obj) = item else { continue }
      let typeStr = obj["type"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
      let nonEmptyType = (typeStr?.isEmpty == false) ? typeStr : nil

      let rawPydanticMsg = obj["msg"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
      let pydanticMsg = (rawPydanticMsg?.isEmpty == false) ? rawPydanticMsg : nil
      let rawFallbackMsg = obj["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
      let msg = pydanticMsg ?? ((rawFallbackMsg?.isEmpty == false) ? rawFallbackMsg : nil)

      let locPath = parseValidationLocation(obj["loc"])
      let nonEmptyLoc = (locPath?.isEmpty == false) ? locPath : nil
      if requirePydanticShape {
        guard locPath != nil, let pydanticMsg, let nonEmptyType else { continue }
        parts.append(nonEmptyLoc.map { "\($0): \(pydanticMsg)" } ?? pydanticMsg)
        if firstCode == nil { firstCode = nonEmptyType }
        continue
      }

      if let nonEmptyLoc, let msg {
        parts.append("\(nonEmptyLoc): \(msg)")
      } else if let msg {
        parts.append(msg)
      } else if let nonEmptyLoc, let nonEmptyType {
        parts.append("\(nonEmptyLoc): \(nonEmptyType)")
      } else {
        continue
      }
      if firstCode == nil, let nonEmptyType { firstCode = nonEmptyType }
    }

    guard !parts.isEmpty else { return nil }
    return (firstCode, parts.joined(separator: "; "))
  }

  /// Parses a Pydantic `loc` array into a dotted path (`""` for valid root `loc: []`, `nil` otherwise).
  private static func parseValidationLocation(_ value: JSONValue?) -> String? {
    guard let segments = value?.arrayValue else { return nil }
    var rendered: [String] = []
    rendered.reserveCapacity(segments.count)
    for segment in segments {
      switch segment {
      case .string(let text):
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        rendered.append(trimmed)
      case .integer(let number):
        rendered.append(String(number))
      default:
        return nil
      }
    }
    return rendered.joined(separator: ".")
  }

  /// Extracts `(contextSize, tokenCount)` from English error prose because
  /// `LanguageModelError.contextSizeExceeded` requires integer counts that wire APIs do not return
  /// as structured fields.
  private static func parseContextTokens(from message: String) -> (contextSize: Int, tokenCount: Int) {
    func count(_ value: Substring?) -> Int {
      guard let value else { return 0 }
      return Int(value.replacingOccurrences(of: ",", with: "")) ?? 0
    }
    let text = EndpointURLResolver.redactingURLs(in: message)
    let limit = text.firstMatch(
      of:
        /\b(?:maximum context length|maximum number of tokens|context size|token limit)(?:\s+(?:is|of|allowed))?[\s:=(]*([0-9][0-9,]*)/
    )
    let input = text.firstMatch(
      of:
        /\b(?:input token count|requested|resulted in|input tokens|prompt tokens)(?:\s+(?:is|of))?[\s:=(]*([0-9][0-9,]*)/
    )
    return (count(limit?.1), count(input?.1))
  }

  private static func parseProtobufDuration(_ raw: String) -> Duration? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if trimmed.hasSuffix("ms"), let ms = Double(trimmed.dropLast(2)), ms.isFinite, ms >= 0 {
      return Duration.fromSeconds(ms / 1000.0)
    }
    if trimmed.hasSuffix("s"), let seconds = Double(trimmed.dropLast()), seconds.isFinite, seconds >= 0 {
      return Duration.fromSeconds(seconds)
    }
    return nil
  }
}
