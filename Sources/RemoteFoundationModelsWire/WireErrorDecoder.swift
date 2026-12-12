package import Foundation

/// Decodes OpenAI, Google Interactions, Google RPC (object or 1-element array),
/// and SSE-framed error payloads into `WireErrorClassification`.
///
/// Classification invariant: quota exhaustion (`402`, `insufficient_quota`, `RESOURCE_EXHAUSTED`,
/// spend limits) is ALWAYS classified BEFORE HTTP `429` rate limiting so depleted accounts are
/// never retried as transient throttling.
package enum WireErrorDecoder {
    private struct ExtractedPayload {
        var code: String?
        var type: String?
        var status: String?
        var reason: String?
        var message: String?
        var retryDelay: Duration?
    }

    package static func parseShouldRetryHeader(_ headers: HTTPHeaders) -> Bool? {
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

    package static func decode(
        statusCode: Int,
        headers: HTTPHeaders,
        body: Data,
        now: Date = Date()
    ) -> WireErrorClassification {
        let extracted = extractPayload(from: body, contentType: headers["content-type"])
        let retryAfter = extractRetryAfter(headers: headers, rpcRetryDelay: extracted.retryDelay, now: now)

        let rawMessage = extracted.message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let message: String
        if let rawMessage, !rawMessage.isEmpty {
            message = rawMessage
        } else {
            message = fallbackSnippet(from: body) ?? "HTTP \(statusCode) error"
        }

        let effectiveCode = extracted.reason ?? extracted.code ?? extracted.status ?? extracted.type
        let loweredCodes = Set(
            [extracted.code, extracted.type, extracted.status, extracted.reason]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )
        let loweredMessage = message.lowercased()

        // 1. Cancellation (HTTP 499 / cancelled)
        if statusCode == 499 || loweredCodes.contains("cancelled") || loweredCodes.contains("canceled") {
            return .cancelled
        }

        // 2. Quota exhaustion MUST precede HTTP 429 rate-limit classification.
        if isQuotaExhausted(statusCode: statusCode, loweredCodes: loweredCodes, loweredMessage: loweredMessage) {
            return .remote(.quotaExceeded(
                statusCode: statusCode,
                providerCode: effectiveCode,
                message: message
            ))
        }

        // 3. Authentication & authorization (Google RPC ErrorInfo API_KEY_INVALID overrides HTTP 400).
        if isUnauthorized(statusCode: statusCode, loweredCodes: loweredCodes, loweredMessage: loweredMessage) {
            return .remote(.unauthorized(
                statusCode: statusCode,
                providerCode: effectiveCode,
                message: message
            ))
        }
        if statusCode == 403 || loweredCodes.contains("permission_denied") || loweredCodes.contains("forbidden") {
            return .remote(.forbidden(
                statusCode: statusCode,
                providerCode: effectiveCode,
                message: message
            ))
        }

        // 4. Rate limit (HTTP 429 or explicit rate_limit_exceeded)
        if statusCode == 429
            || loweredCodes.contains("rate_limit_exceeded")
            || loweredCodes.contains("too_many_requests")
        {
            let resetDate = retryAfter.map { now.addingTimeInterval($0.secondsDouble) }
            return .rateLimited(
                resetDate: resetDate,
                retryAfter: retryAfter,
                providerCode: effectiveCode,
                message: message
            )
        }

        // 5. Context window exceeded
        if isContextLengthExceeded(loweredCodes: loweredCodes, loweredMessage: loweredMessage) {
            let (contextSize, tokenCount) = parseContextTokens(from: message)
            return .contextSizeExceeded(
                contextSize: contextSize,
                tokenCount: tokenCount,
                message: message
            )
        }

        // 6. Guardrail / safety blocks
        if isGuardrailViolation(loweredCodes: loweredCodes) {
            return .guardrailViolation(providerCode: effectiveCode, message: message)
        }

        // 7. Timeouts (HTTP 408 / 504 / deadline_exceeded)
        if statusCode == 408
            || statusCode == 504
            || loweredCodes.contains("deadline_exceeded")
            || loweredCodes.contains("timeout")
        {
            return .timeout(message: message)
        }

        // 8. Incompatible endpoint / missing model / unsupported method
        if statusCode == 404
            || statusCode == 405
            || statusCode == 501
            || loweredCodes.contains("not_found")
            || loweredCodes.contains("model_not_found")
            || loweredCodes.contains("unsupported_endpoint")
        {
            return .remote(.incompatibleEndpoint(
                statusCode: statusCode,
                providerCode: effectiveCode,
                message: message
            ))
        }

        // 9. Remote 5xx server failures
        if (500...599).contains(statusCode) {
            return .remote(.serverError(
                statusCode: statusCode,
                providerCode: effectiveCode,
                retryAfter: retryAfter,
                message: message
            ))
        }

        // 10. Remaining HTTP errors
        return .remote(.httpError(
            statusCode: statusCode,
            providerCode: effectiveCode,
            retryAfter: retryAfter,
            message: message
        ))
    }

    package static func classify(transportError error: any Error) -> WireErrorClassification {
        if error is CancellationError {
            return .cancelled
        }
        if let remote = error as? RemoteModelError {
            return .remote(remote)
        }
        if let retryable = error as? WireRetryableError {
            return retryable.classification
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return .cancelled
            case .timedOut:
                return .timeout(message: urlError.localizedDescription)
            default:
                return .remote(.networkUnavailable(message: urlError.localizedDescription))
            }
        }
        return .remote(.networkUnavailable(message: error.localizedDescription))
    }

    // MARK: - Payload Extraction (OpenAI, Google Interactions, Google RPC, SSE)

    private static func extractPayload(from body: Data, contentType: String?) -> ExtractedPayload {
        guard !body.isEmpty else { return ExtractedPayload() }

        // Direct JSON object or 1-element Google RPC array
        if let json = try? JSONValue.parse(body) {
            return extractFromJSON(json)
        }

        // SSE-framed error body (e.g., `event: error\ndata: {...}\n\n`)
        let looksLikeSSE = (contentType?.lowercased().contains("text/event-stream") ?? false)
            || bodyStartsLikeSSE(body)
        if looksLikeSSE {
            var parser = SSEParser()
            var events = parser.feed(body)
            if let tail = parser.finish() {
                events.append(tail)
            }
            for event in events.reversed() where !event.isDoneSentinel {
                if let json = try? JSONValue.parse(event.data) {
                    let payload = extractFromJSON(json)
                    if payload.message != nil || payload.code != nil || payload.status != nil {
                        return payload
                    }
                }
            }
        }

        return ExtractedPayload()
    }

    private static func bodyStartsLikeSSE(_ body: Data) -> Bool {
        guard let prefix = String(data: body.prefix(64), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            return false
        }
        return prefix.hasPrefix("event:") || prefix.hasPrefix("data:") || prefix.hasPrefix(":")
    }

    private static func extractFromJSON(_ json: JSONValue) -> ExtractedPayload {
        // Unwrap 1-element Google RPC array: [{"error": {...}}]
        if case .array(let items) = json, let first = items.first {
            return extractFromJSON(first)
        }

        guard case .object(let root) = json else {
            return ExtractedPayload()
        }

        let errorObj: JSONObject
        if let nested = root["error"]?.objectValue {
            errorObj = nested
        } else {
            errorObj = root
        }

        var payload = ExtractedPayload()
        payload.message = errorObj["message"]?.stringValue
            ?? root["message"]?.stringValue
            ?? root["detail"]?.stringValue
        payload.type = errorObj["type"]?.stringValue
        payload.status = errorObj["status"]?.stringValue

        if let codeString = errorObj["code"]?.stringValue {
            payload.code = codeString
        } else if let codeInt = errorObj["code"]?.intValue {
            // Numeric RPC code — prefer string `status` when present, keep stringified only if needed.
            if payload.status == nil {
                payload.code = String(codeInt)
            }
        }

        // Inspect Google RPC `details[]` for ErrorInfo and RetryInfo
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

    // MARK: - Classification Rules

    private static func isQuotaExhausted(
        statusCode: Int,
        loweredCodes: Set<String>,
        loweredMessage: String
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
            // If Google explicitly tags ErrorInfo reason as RATE_LIMIT_EXCEEDED, treat as rate-limit instead.
            if loweredCodes.contains("rate_limit_exceeded") && statusCode != 402 {
                return false
            }
            return true
        }
        for code in loweredCodes {
            if code.hasSuffix("_spend_limit_exceeded")
                || code.contains("quota_exhausted")
                || code.contains("billing_disabled")
            {
                return true
            }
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
        statusCode: Int,
        loweredCodes: Set<String>,
        loweredMessage: String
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
        if statusCode == 400 && loweredMessage.contains("api key not valid") {
            return true
        }
        return false
    }

    private static func isContextLengthExceeded(
        loweredCodes: Set<String>,
        loweredMessage: String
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

    private static func extractRetryAfter(
        headers: HTTPHeaders,
        rpcRetryDelay: Duration?,
        now: Date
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

    package static func parseProtobufDuration(_ raw: String) -> Duration? {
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
