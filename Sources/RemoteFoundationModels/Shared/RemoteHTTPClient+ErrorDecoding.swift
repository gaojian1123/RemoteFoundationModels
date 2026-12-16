import Foundation

extension RemoteHTTPClient {
  private struct ExtractedErrorPayload {
    var code: String?
    var numericStatus: Int?
    var type: String?
    var validationCode: String?
    var status: String?
    var reason: String?
    var message: String?
    var retryDelay: Duration?
  }

  /// Returns `true` when `root` carries an explicit non-null error field (`error`, `errors`,
  /// `response.error`, or `interaction.error` / `interaction.errors`).
  static func hasExplicitEmbeddedError(in root: JSONObject) -> Bool {
    isNonEmptyErrorValue(root["error"])
      || isNonEmptyErrorValue(root["errors"])
      || isNonEmptyErrorValue(root["response"]?["error"])
      || isNonEmptyErrorValue(root["interaction"]?["error"])
      || isNonEmptyErrorValue(root["interaction"]?["errors"])
  }

  static func isNonEmptyErrorValue(_ value: JSONValue?) -> Bool {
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

  /// Returns `true` when a payload-less HTTP 200 JSON object carries a flat top-level error
  /// indicator (`detail`, `message`, `type == "error"`, or `status == "error"`).
  static func hasFlatErrorEnvelope(in root: JSONObject) -> Bool {
    if let detail = root["detail"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
      return true
    }
    if extractValidationDetail(from: root["detail"], requirePydanticShape: true) != nil {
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

  /// Decodes an embedded mid-stream JSON error payload without fabricating HTTP 500 for unknown
  /// or client-side errors that carry neither an HTTP status nor a `400...599` numeric code.
  static func decodeEmbeddedError(
    from payload: JSONObject,
    statusCode: Int? = nil,
    headers: HTTPHeaders = HTTPHeaders(),
    now: Date = Date(),
  ) -> RemoteHTTPFailure {
    let extracted = extractFromJSON(.object(payload))
    let classificationStatus = statusCode ?? extracted.numericStatus
    return buildFailure(
      extracted: extracted,
      httpStatusCode: nil,
      classificationStatus: classificationStatus,
      headers: headers,
      rawBody: nil,
      hadCommittedOutput: false,
      now: now,
    )
  }

  static func decodeHTTPFailure(
    statusCode: Int,
    headers: HTTPHeaders,
    body: Data,
    hadCommittedOutput: Bool,
    now: Date = Date(),
  ) -> RemoteHTTPFailure {
    let extracted = extractPayload(from: body, contentType: headers["content-type"])
    return buildFailure(
      extracted: extracted,
      httpStatusCode: statusCode,
      classificationStatus: statusCode,
      headers: headers,
      rawBody: body,
      hadCommittedOutput: hadCommittedOutput,
      now: now,
    )
  }

  static func classifyTransportFailure(
    _ error: any Error,
    hadCommittedOutput: Bool,
  ) -> RemoteHTTPFailure {
    if var existing = error as? RemoteHTTPFailure {
      existing.hadCommittedOutput = hadCommittedOutput
      return existing
    }
    if let remote = error as? RemoteModelError {
      return RemoteHTTPFailure(
        classification: .remote(remote),
        statusCode: remote.statusCode,
        providerCode: remote.providerCode,
        message: remote.errorDescription ?? String(describing: remote),
        hadCommittedOutput: hadCommittedOutput,
      )
    }
    if let urlError = error as? URLError {
      switch urlError.code {
      case .cancelled:
        return RemoteHTTPFailure(
          classification: .cancelled,
          message: urlError.localizedDescription,
          hadCommittedOutput: hadCommittedOutput,
        )
      case .timedOut:
        return RemoteHTTPFailure(
          classification: .timeout(message: urlError.localizedDescription),
          message: urlError.localizedDescription,
          hadCommittedOutput: hadCommittedOutput,
          underlyingTransportError: urlError,
        )
      case .userCancelledAuthentication:
        let host = urlError.failingURL?.host ?? "<unknown>"
        return RemoteHTTPFailure(
          classification: .remote(
            .authenticationChallengeCancelled(
              authenticationMethod: "unknown",
              host: host,
            )
          ),
          message: urlError.localizedDescription,
          hadCommittedOutput: hadCommittedOutput,
          underlyingTransportError: urlError,
        )
      default:
        return RemoteHTTPFailure(
          classification: .remote(.networkUnavailable(message: urlError.localizedDescription)),
          message: urlError.localizedDescription,
          hadCommittedOutput: hadCommittedOutput,
          underlyingTransportError: urlError,
        )
      }
    }
    return RemoteHTTPFailure(
      classification: .remote(.networkUnavailable(message: error.localizedDescription)),
      message: error.localizedDescription,
      hadCommittedOutput: hadCommittedOutput,
      underlyingTransportError: error,
    )
  }

  static func parseShouldRetryHeader(_ headers: HTTPHeaders) -> Bool? {
    guard let raw = headers["x-should-retry"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
      return nil
    }
    switch raw {
    case "true", "1":
      return true
    case "false", "0":
      return false
    default:
      return nil
    }
  }

  // MARK: - Classification Core

  private static func buildFailure(
    extracted: ExtractedErrorPayload,
    httpStatusCode: Int?,
    classificationStatus: Int?,
    headers: HTTPHeaders,
    rawBody: Data?,
    hadCommittedOutput: Bool,
    now: Date,
  ) -> RemoteHTTPFailure {
    let retryAfter = extractRetryAfter(headers: headers, rpcRetryDelay: extracted.retryDelay, now: now)
    let shouldRetryHeader = parseShouldRetryHeader(headers)
    let effectiveCode =
      extracted.reason ?? extracted.code ?? extracted.status ?? extracted.type ?? extracted.validationCode

    let rawMessage = extracted.message?.trimmingCharacters(in: .whitespacesAndNewlines)
    let message: String
    if let rawMessage, !rawMessage.isEmpty {
      message = rawMessage
    } else if let status = classificationStatus {
      message = rawBody.flatMap(fallbackSnippet) ?? "HTTP \(status) error"
    } else if let effectiveCode, !effectiveCode.isEmpty {
      message = "Stream error [\(effectiveCode)]"
    } else {
      message = rawBody.flatMap(fallbackSnippet) ?? "Stream error"
    }

    let loweredCodes = Set(
      [extracted.code, extracted.type, extracted.status, extracted.reason]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    )
    let loweredMessage = message.lowercased()

    let classification = classify(
      resolvedStatus: classificationStatus,
      effectiveCode: effectiveCode,
      loweredCodes: loweredCodes,
      loweredMessage: loweredMessage,
      message: message,
      retryAfter: retryAfter,
      now: now,
    )

    return RemoteHTTPFailure(
      classification: classification,
      statusCode: httpStatusCode,
      providerCode: effectiveCode,
      message: message,
      rawBody: rawBody,
      hadCommittedOutput: hadCommittedOutput,
      shouldRetryHeader: shouldRetryHeader,
    )
  }

  private static func classify(
    resolvedStatus: Int?,
    effectiveCode: String?,
    loweredCodes: Set<String>,
    loweredMessage: String,
    message: String,
    retryAfter: Duration?,
    now: Date,
  ) -> WireErrorClassification {
    // 1. Cancellation (HTTP 499 / cancelled)
    if resolvedStatus == 499 || loweredCodes.contains("cancelled") || loweredCodes.contains("canceled") {
      return .cancelled
    }

    // 2. Quota exhaustion MUST precede HTTP 429 rate-limit classification.
    if isQuotaExhausted(statusCode: resolvedStatus, loweredCodes: loweredCodes, loweredMessage: loweredMessage) {
      let quotaStatus = resolvedStatus ?? (loweredCodes.contains("payment_required") ? 402 : 429)
      return .remote(
        .quotaExceeded(
          statusCode: quotaStatus,
          providerCode: effectiveCode,
          message: message,
        ))
    }

    // 3. Authentication & authorization (Google RPC ErrorInfo API_KEY_INVALID overrides HTTP 400).
    if isUnauthorized(statusCode: resolvedStatus, loweredCodes: loweredCodes, loweredMessage: loweredMessage) {
      return .remote(
        .unauthorized(
          statusCode: resolvedStatus ?? 401,
          providerCode: effectiveCode,
          message: message,
        ))
    }
    if resolvedStatus == 403 || loweredCodes.contains("permission_denied") || loweredCodes.contains("forbidden") {
      return .remote(
        .forbidden(
          statusCode: resolvedStatus ?? 403,
          providerCode: effectiveCode,
          message: message,
        ))
    }

    // 4. Rate limit (HTTP 429 or explicit rate_limit_exceeded / too_many_requests)
    if resolvedStatus == 429
      || loweredCodes.contains("rate_limit_exceeded")
      || loweredCodes.contains("too_many_requests")
    {
      let resetDate = retryAfter.map { now.addingTimeInterval($0.secondsDouble) }
      return .rateLimited(
        resetDate: resetDate,
        retryAfter: retryAfter,
        providerCode: effectiveCode,
        message: message,
      )
    }

    // 5. Context window exceeded
    if isContextLengthExceeded(loweredCodes: loweredCodes, loweredMessage: loweredMessage) {
      let (contextSize, tokenCount) = parseContextTokens(from: message)
      return .contextSizeExceeded(
        contextSize: contextSize,
        tokenCount: tokenCount,
        message: message,
      )
    }

    // 6. Guardrail / safety blocks
    if isGuardrailViolation(loweredCodes: loweredCodes) {
      return .guardrailViolation(providerCode: effectiveCode, message: message)
    }

    // 7. Timeouts (HTTP 408 / 504 / deadline_exceeded / timeout)
    if resolvedStatus == 408
      || resolvedStatus == 504
      || loweredCodes.contains("deadline_exceeded")
      || loweredCodes.contains("timeout")
    {
      return .timeout(retryAfter: retryAfter, message: message)
    }

    // 8. Incompatible endpoint / missing model / unsupported method
    if resolvedStatus == 404
      || resolvedStatus == 405
      || resolvedStatus == 501
      || loweredCodes.contains("not_found")
      || loweredCodes.contains("model_not_found")
      || loweredCodes.contains("unsupported_endpoint")
    {
      return .remote(
        .incompatibleEndpoint(
          statusCode: resolvedStatus,
          providerCode: effectiveCode,
          message: message,
        ))
    }

    // 9. Remote 5xx server failures and explicit transient embedded server error codes
    if let status = resolvedStatus, (500...599).contains(status) {
      return .remote(
        .serverError(
          statusCode: status,
          providerCode: effectiveCode,
          retryAfter: retryAfter,
          message: message,
        ))
    }
    if resolvedStatus == nil {
      if !loweredCodes.isDisjoint(with: ["service_unavailable", "unavailable", "overloaded"]) {
        return .remote(
          .serverError(
            statusCode: 503,
            providerCode: effectiveCode,
            retryAfter: retryAfter,
            message: message,
          ))
      }
      if !loweredCodes.isDisjoint(with: ["internal", "internal_error", "api_error", "server_error"]) {
        return .remote(
          .serverError(
            statusCode: 500,
            providerCode: effectiveCode,
            retryAfter: retryAfter,
            message: message,
          ))
      }
    }

    // 10. Remaining HTTP status errors (real HTTP status or 4xx numeric status inside payload)
    if let status = resolvedStatus {
      return .remote(
        .httpError(
          statusCode: status,
          providerCode: effectiveCode,
          retryAfter: retryAfter,
          message: message,
        ))
    }

    // 11. Statusless unknown/client mid-stream errors never fabricate HTTP 500; preserve providerCode in message.
    if let code = effectiveCode, !code.isEmpty, !message.contains("[\(code)]") {
      return .remote(.streamInterrupted(message: "[\(code)] \(message)"))
    }
    return .remote(.streamInterrupted(message: message))
  }

  // MARK: - Payload Extraction (OpenAI, Google Interactions, Google RPC, SSE)

  private static func extractPayload(from body: Data, contentType: String?) -> ExtractedErrorPayload {
    guard !body.isEmpty else { return ExtractedErrorPayload() }

    if let json = try? JSONValue.parse(body) {
      return extractFromJSON(json)
    }

    let looksLikeSSE =
      (contentType?.lowercased().contains("text/event-stream") ?? false)
      || bodyStartsLikeSSE(body)
    if looksLikeSSE {
      let events = parseSSEEvents(from: body)
      for event in events.reversed() where !event.isDoneSentinel {
        if let json = try? JSONValue.parse(event.data) {
          let payload = extractFromJSON(json)
          if payload.message != nil || payload.code != nil || payload.status != nil {
            return payload
          }
        }
      }
    }

    return ExtractedErrorPayload()
  }

  private static func bodyStartsLikeSSE(_ body: Data) -> Bool {
    guard
      let prefix = String(data: body.prefix(64), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    else {
      return false
    }
    return prefix.hasPrefix("event:") || prefix.hasPrefix("data:") || prefix.hasPrefix(":")
  }

  private static func extractFromJSON(_ json: JSONValue) -> ExtractedErrorPayload {
    if case .array(let items) = json, let first = items.first {
      return extractFromJSON(first)
    }

    guard case .object(let root) = json else {
      return ExtractedErrorPayload()
    }

    let firstErrorItem = root["errors"]?.arrayValue?.first(where: { !$0.isNull })
    let firstInteractionErrorItem = root["interaction"]?["errors"]?.arrayValue?.first(where: { !$0.isNull })

    let errorObj: JSONObject
    let hasNestedErrorObject: Bool
    if let nested = root["error"]?.objectValue {
      errorObj = nested
      hasNestedErrorObject = true
    } else if let responseError = root["response"]?["error"]?.objectValue {
      errorObj = responseError
      hasNestedErrorObject = true
    } else if let interactionError = root["interaction"]?["error"]?.objectValue {
      errorObj = interactionError
      hasNestedErrorObject = true
    } else if let firstError = firstErrorItem?.objectValue {
      errorObj = firstError
      hasNestedErrorObject = true
    } else if let firstInteractionError = firstInteractionErrorItem?.objectValue {
      errorObj = firstInteractionError
      hasNestedErrorObject = true
    } else {
      errorObj = root
      hasNestedErrorObject = false
    }

    var payload = ExtractedErrorPayload()
    let objectMessage = errorObj["message"]?.stringValue ?? errorObj["detail"]?.stringValue
    let rootMessage = root["message"]?.stringValue ?? root["detail"]?.stringValue
    let inlineErrorString =
      root["error"]?.stringValue
      ?? root["response"]?["error"]?.stringValue
      ?? root["interaction"]?["error"]?.stringValue
      ?? firstErrorItem?.stringValue
      ?? firstInteractionErrorItem?.stringValue
    let directMessage = objectMessage ?? rootMessage ?? inlineErrorString
    let directType = errorObj["type"]?.stringValue
    let validationDetail: (code: String?, message: String)? =
      (directMessage == nil || directType == nil)
      ? (extractValidationDetail(from: errorObj["detail"])
        ?? (hasNestedErrorObject ? extractValidationDetail(from: root["detail"]) : nil))
      : nil
    payload.message = directMessage ?? validationDetail?.message
    payload.type = directType
    payload.validationCode = validationDetail?.code
    let envelopeStatus =
      (root["status"]?.stringValue
      ?? root["response"]?["status"]?.stringValue
      ?? root["interaction"]?["status"]?.stringValue)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    if envelopeStatus == "cancelled" || envelopeStatus == "canceled" {
      payload.status = envelopeStatus
    } else {
      payload.status = errorObj["status"]?.stringValue
    }

    if let codeInt = errorObj["code"]?.intValue, (400...599).contains(codeInt) {
      payload.numericStatus = codeInt
    } else if let statusInt = errorObj["status"]?.intValue, (400...599).contains(statusInt) {
      payload.numericStatus = statusInt
    } else if let statusCodeInt = errorObj["status_code"]?.intValue, (400...599).contains(statusCodeInt) {
      payload.numericStatus = statusCodeInt
    } else if let rootStatus = root["status"]?.intValue, (400...599).contains(rootStatus) {
      payload.numericStatus = rootStatus
    } else if let rootStatusCode = root["status_code"]?.intValue, (400...599).contains(rootStatusCode) {
      payload.numericStatus = rootStatusCode
    }

    if let codeString = errorObj["code"]?.stringValue {
      payload.code = codeString
    } else if let codeInt = errorObj["code"]?.intValue, payload.status == nil {
      payload.code = String(codeInt)
    }

    if let details = errorObj["details"]?.arrayValue {
      for detail in details {
        guard let obj = detail.objectValue else { continue }
        let typeURL = obj["@type"]?.stringValue ?? ""
        if typeURL.hasSuffix("google.rpc.ErrorInfo") {
          if let reason = obj["reason"]?.stringValue, !reason.isEmpty {
            payload.reason = reason
          }
        } else if typeURL.hasSuffix("google.rpc.RetryInfo") {
          if let retryDelayRaw = obj["retryDelay"]?.stringValue,
            let parsed = parseProtobufDuration(retryDelayRaw)
          {
            payload.retryDelay = parsed
          }
        }
      }
    }

    return payload
  }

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
        if firstCode == nil {
          firstCode = nonEmptyType
        }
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

      if firstCode == nil, let nonEmptyType {
        firstCode = nonEmptyType
      }
    }

    guard !parts.isEmpty else { return nil }
    return (firstCode, parts.joined(separator: "; "))
  }

  /// Parses a Pydantic `loc` array into a dotted path.
  ///
  /// Returns `""` for a valid root-level empty `loc: []`, and `nil` when `value` is missing,
  /// not an array, or contains unsupported segment types.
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

  // MARK: - Classification Rules

  private static func isQuotaExhausted(
    statusCode: Int?,
    loweredCodes: Set<String>,
    loweredMessage: String,
  ) -> Bool {
    if statusCode == 402 {
      return true
    }
    let quotaExactCodes: Set<String> = [
      "insufficient_quota",
      "quota_exceeded",
      "credit_balance_exhausted",
      "billing_hard_limit_reached",
      "payment_required",
      "resource_exhausted",
      "billing_not_active",
    ]
    if !loweredCodes.isDisjoint(with: quotaExactCodes) {
      if loweredCodes.contains("rate_limit_exceeded") && statusCode != 402 {
        return false
      }
      return true
    }
    for code in loweredCodes
    where code.hasSuffix("_spend_limit_exceeded")
      || code.contains("quota_exhausted")
      || code.contains("billing_disabled")
    {
      return true
    }
    let quotaPhrases = [
      "exceeded your current quota",
      "insufficient_quota",
      "credit balance is too low",
      "billing hard limit",
      "check your plan and billing details",
    ]
    return quotaPhrases.contains(where: { loweredMessage.contains($0) })
  }

  private static func isUnauthorized(
    statusCode: Int?,
    loweredCodes: Set<String>,
    loweredMessage: String,
  ) -> Bool {
    let authCodes: Set<String> = [
      "api_key_invalid",
      "api_key_expired",
      "api_key_not_found",
      "invalid_api_key",
      "authentication",
      "authentication_error",
      "unauthenticated",
    ]
    if !loweredCodes.isDisjoint(with: authCodes) {
      return true
    }
    if statusCode == 401 {
      return true
    }
    if (statusCode == 400 || statusCode == nil) && loweredMessage.contains("api key not valid") {
      return true
    }
    return false
  }

  private static func isContextLengthExceeded(
    loweredCodes: Set<String>,
    loweredMessage: String,
  ) -> Bool {
    let contextCodes: Set<String> = [
      "context_length_exceeded",
      "string_above_max_length",
      "max_tokens_exceeded",
    ]
    if !loweredCodes.isDisjoint(with: contextCodes) {
      return true
    }
    return loweredMessage.contains("maximum context length")
      || loweredMessage.contains("context window exceeds")
      || loweredMessage.contains("input token count exceeds")
      || loweredMessage.contains("exceeds the maximum number of tokens")
  }

  private static func isGuardrailViolation(loweredCodes: Set<String>) -> Bool {
    let safetyCodes: Set<String> = [
      "content_filter",
      "content_policy_violation",
      "safety",
      "recitation",
      "prohibited_content",
      "spii",
      "blocklist",
      "image_safety",
      "image_prohibited_content",
      "content_blocked",
    ]
    return !loweredCodes.isDisjoint(with: safetyCodes)
  }

  private static func parseContextTokens(from message: String) -> (contextSize: Int, tokenCount: Int) {
    let numbers = extractPositiveIntegers(from: message)
    if numbers.count >= 2 {
      return (numbers[0], numbers[1])
    }
    if numbers.count == 1 {
      return (numbers[0], 0)
    }
    return (0, 0)
  }

  private static func extractPositiveIntegers(from text: String) -> [Int] {
    var result: [Int] = []
    var digits = ""
    for ch in text {
      if ch.isASCII && ch.isNumber {
        digits.append(ch)
      } else if !digits.isEmpty {
        if let value = Int(digits) {
          result.append(value)
        }
        digits.removeAll(keepingCapacity: true)
      }
    }
    if !digits.isEmpty, let value = Int(digits) {
      result.append(value)
    }
    return result
  }

  // MARK: - Retry Delay Parsing

  static func extractRetryAfter(
    headers: HTTPHeaders,
    rpcRetryDelay: Duration?,
    now: Date,
  ) -> Duration? {
    if let rawMs = headers["retry-after-ms"]?.trimmingCharacters(in: .whitespacesAndNewlines),
      let ms = Double(rawMs), ms.isFinite, ms >= 0
    {
      return Duration.fromSeconds(ms / 1000.0)
    }

    if let rawRetryAfter = headers["retry-after"]?.trimmingCharacters(in: .whitespacesAndNewlines),
      !rawRetryAfter.isEmpty
    {
      if let seconds = Double(rawRetryAfter), seconds.isFinite, seconds >= 0 {
        return Duration.fromSeconds(seconds)
      }
      if let date = parseHTTPDate(rawRetryAfter) {
        let delta = max(0, date.timeIntervalSince(now))
        return Duration.fromSeconds(delta)
      }
    }

    return rpcRetryDelay
  }

  static func parseProtobufDuration(_ raw: String) -> Duration? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if trimmed.hasSuffix("ms"),
      let ms = Double(trimmed.dropLast(2)), ms.isFinite, ms >= 0
    {
      return Duration.fromSeconds(ms / 1000.0)
    }
    if trimmed.hasSuffix("s"),
      let seconds = Double(trimmed.dropLast()), seconds.isFinite, seconds >= 0
    {
      return Duration.fromSeconds(seconds)
    }
    return nil
  }

  private static func parseHTTPDate(_ string: String) -> Date? {
    let formats = [
      "EEE, dd MMM yyyy HH:mm:ss zzz",
      "EEEE, dd-MMM-yy HH:mm:ss zzz",
      "EEE MMM d HH:mm:ss yyyy",
    ]
    for format in formats {
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.timeZone = TimeZone(secondsFromGMT: 0)
      formatter.dateFormat = format
      if let parsed = formatter.date(from: string) {
        return parsed
      }
    }
    return nil
  }

  private static func fallbackSnippet(from body: Data) -> String? {
    guard !body.isEmpty else { return nil }
    let snippet = String(decoding: body.prefix(512), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return snippet.isEmpty ? nil : snippet
  }
}
