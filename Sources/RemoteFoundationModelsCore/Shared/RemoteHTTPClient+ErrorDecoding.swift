import Foundation

extension RemoteHTTPClient {
  package static func completionStatuses(in root: JSONObject, nested: JSONObject?) -> [String] {
    [nested?["status"], root["status"]].compactMap {
      $0?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
  }

  /// Decodes an embedded JSON error payload (from an SSE error frame or HTTP 200 JSON body)
  /// without fabricating HTTP status codes when neither an HTTP status nor an embedded numeric
  /// `400...599` code is present.
  static func decodeEmbeddedError(
    from payload: JSONObject,
    headers: HTTPHeaders = HTTPHeaders(),
    now: Date = Date(),
    errorFamily: WireErrorFamily = .openAI,
    redact: (String) -> String = EndpointURLResolver.redactingURLs(in:),
  ) -> RemoteHTTPFailure {
    let extracted = errorFamily.extractJSONError(from: .object(payload))
    return buildFailure(
      extracted: extracted,
      httpStatusCode: nil,
      classificationStatus: extracted.numericStatus,
      headers: headers,
      rawBody: nil,
      hadCommittedOutput: false,
      now: now,
      errorFamily: errorFamily,
      redact: redact,
    )
  }

  static func decodeHTTPFailure(
    statusCode: Int,
    headers: HTTPHeaders,
    body: Data,
    hadCommittedOutput: Bool,
    now: Date,
    errorFamily: WireErrorFamily,
    redact: (String) -> String,
  ) -> RemoteHTTPFailure {
    let extracted = extractPayload(from: body, contentType: headers["content-type"], errorFamily: errorFamily)
    return buildFailure(
      extracted: extracted,
      httpStatusCode: statusCode,
      classificationStatus: statusCode,
      headers: headers,
      rawBody: body,
      hadCommittedOutput: hadCommittedOutput,
      now: now,
      errorFamily: errorFamily,
      redact: redact,
    )
  }

  static func classifyTransportFailure(
    _ error: any Error,
    hadCommittedOutput: Bool,
    redact: (String) -> String = EndpointURLResolver.redactingURLs(in:),
  ) -> RemoteHTTPFailure {
    if var existing = error as? RemoteHTTPFailure {
      existing.hadCommittedOutput = hadCommittedOutput
      return existing
    }
    if let original = error as? RemoteModelError {
      let remote = original.redactingDetails(redact)
      return RemoteHTTPFailure(
        classification: .remote(remote),
        statusCode: remote.statusCode,
        providerCode: remote.providerCode,
        message: remote.description,
        hadCommittedOutput: hadCommittedOutput,
      )
    }
    if let original = error as? URLError {
      let urlError = EndpointURLResolver.redactedTransportError(original)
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
        return RemoteHTTPFailure(
          classification: .remote(
            .authenticationChallengeCancelled(
              authenticationMethod: nil,
              host: urlError.failingURL?.host,
            )
          ),
          message: urlError.localizedDescription,
          hadCommittedOutput: hadCommittedOutput,
          underlyingTransportError: urlError,
        )
      case .notConnectedToInternet,
        .networkConnectionLost,
        .cannotFindHost,
        .cannotConnectToHost,
        .dnsLookupFailed,
        .internationalRoamingOff,
        .callIsActive,
        .dataNotAllowed,
        .resourceUnavailable,
        .backgroundSessionWasDisconnected:
        return RemoteHTTPFailure(
          classification: .remote(.networkUnavailable(message: urlError.localizedDescription)),
          message: urlError.localizedDescription,
          hadCommittedOutput: hadCommittedOutput,
          underlyingTransportError: urlError,
        )
      default:
        return RemoteHTTPFailure(
          classification: .remote(.transportFailure(message: urlError.localizedDescription)),
          message: urlError.localizedDescription,
          hadCommittedOutput: hadCommittedOutput,
          underlyingTransportError: urlError,
        )
      }
    }
    let message = "The HTTP transport failed."
    return RemoteHTTPFailure(
      classification: .remote(.transportFailure(message: message)),
      message: message,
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
    errorFamily: WireErrorFamily,
    redact: (String) -> String,
  ) -> RemoteHTTPFailure {
    let retryAfter = extractRetryAfter(headers: headers, rpcRetryDelay: extracted.retryDelay, now: now)
    let shouldRetryHeader = parseShouldRetryHeader(headers)
    let effectiveCode =
      (extracted.reason ?? extracted.code ?? extracted.status ?? extracted.type ?? extracted.validationCode)
      .map(redact)

    let rawMessage = extracted.message?.trimmingCharacters(in: .whitespacesAndNewlines)
    let message: String
    if let rawMessage, !rawMessage.isEmpty {
      message = redact(rawMessage)
    } else if let status = classificationStatus {
      message = "HTTP \(status) error"
    } else if let effectiveCode, !effectiveCode.isEmpty {
      message = "Stream error [\(effectiveCode)]"
    } else {
      message = "Stream error"
    }

    let loweredCodes = Set(
      [extracted.code, extracted.type, extracted.status, extracted.reason]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    )
    // Redacting an echoed credential must not change whether this failure can retry.
    let loweredMessage = (rawMessage ?? "").lowercased()

    let classification = errorFamily.classify(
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
      serverWait: retryAfter,
    )
  }

  // MARK: - Payload Extraction (JSON & SSE-Framed HTTP Error Bodies)

  private static func extractPayload(
    from body: Data,
    contentType: String?,
    errorFamily: WireErrorFamily,
  ) -> ExtractedErrorPayload {
    guard !body.isEmpty else { return ExtractedErrorPayload() }

    if let json = try? JSONValue.parse(body) {
      return errorFamily.extractJSONError(from: json)
    }

    let looksLikeSSE =
      (contentType?.lowercased().contains("text/event-stream") ?? false)
      || bodyStartsLikeSSE(body)
    if looksLikeSSE {
      let events = parseSSEEvents(from: body)
      var fallback: ExtractedErrorPayload?
      for event in events.reversed() where !event.isDoneSentinel {
        guard let json = try? JSONValue.parse(event.data) else { continue }
        let payload = errorFamily.extractJSONError(from: json)
        if let obj = json.objectValue,
          errorFamily.hasExplicitEmbeddedError(in: obj)
            || errorFamily.hasFailureStatus(in: obj)
            || errorFamily.hasCancellationStatus(in: obj)
        {
          return payload
        }
        if event.isErrorEvent { return payload }
        if fallback == nil, payload != ExtractedErrorPayload() { fallback = payload }
      }
      return fallback ?? ExtractedErrorPayload()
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
}
