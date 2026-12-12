public import Foundation

/// Structured English developer diagnostics for remote HTTP/provider failures
/// that do not map directly to Apple `LanguageModelError`.
public enum RemoteModelError: Error, LocalizedError, Sendable, Equatable {
    case missingCredentials(message: String)
    case unauthorized(statusCode: Int = 401, providerCode: String? = nil, message: String)
    case forbidden(statusCode: Int = 403, providerCode: String? = nil, message: String)
    case quotaExceeded(statusCode: Int, providerCode: String? = nil, message: String)
    case incompatibleEndpoint(statusCode: Int? = nil, providerCode: String? = nil, message: String)
    case streamInterrupted(message: String)
    case redirectRefused(originalURL: URL, redirectedURL: URL, statusCode: Int)
    case networkUnavailable(message: String)
    case serverError(statusCode: Int, providerCode: String? = nil, retryAfter: Duration? = nil, message: String)
    case httpError(statusCode: Int, providerCode: String? = nil, retryAfter: Duration? = nil, message: String)

    public var statusCode: Int? {
        switch self {
        case .missingCredentials, .streamInterrupted, .networkUnavailable:
            return nil
        case .unauthorized(let status, _, _),
             .forbidden(let status, _, _),
             .quotaExceeded(let status, _, _),
             .serverError(let status, _, _, _),
             .httpError(let status, _, _, _):
            return status
        case .incompatibleEndpoint(let status, _, _):
            return status
        case .redirectRefused(_, _, let status):
            return status
        }
    }

    public var providerCode: String? {
        switch self {
        case .unauthorized(_, let code, _),
             .forbidden(_, let code, _),
             .quotaExceeded(_, let code, _),
             .incompatibleEndpoint(_, let code, _),
             .serverError(_, let code, _, _),
             .httpError(_, let code, _, _):
            return code
        case .missingCredentials, .streamInterrupted, .redirectRefused, .networkUnavailable:
            return nil
        }
    }

    public var retryAfter: Duration? {
        switch self {
        case .serverError(_, _, let retryAfter, _),
             .httpError(_, _, let retryAfter, _):
            return retryAfter
        default:
            return nil
        }
    }

    public var isRetryable: Bool {
        switch self {
        case .networkUnavailable, .serverError:
            return true
        case .httpError(let status, _, _, _):
            return status == 408 || status == 429 || (500...599).contains(status)
        case .missingCredentials,
             .unauthorized,
             .forbidden,
             .quotaExceeded,
             .incompatibleEndpoint,
             .streamInterrupted,
             .redirectRefused:
            return false
        }
    }

    public var isQuotaExhausted: Bool {
        if case .quotaExceeded = self {
            return true
        }
        return false
    }

    public var errorDescription: String? {
        switch self {
        case .missingCredentials(let message):
            return "Missing credentials: \(message)"
        case .unauthorized(let status, let code, let message):
            return formatError("Unauthorized", status: status, code: code, message: message)
        case .forbidden(let status, let code, let message):
            return formatError("Forbidden", status: status, code: code, message: message)
        case .quotaExceeded(let status, let code, let message):
            return formatError("Quota exceeded", status: status, code: code, message: message)
        case .incompatibleEndpoint(let status, let code, let message):
            return formatError("Incompatible endpoint", status: status, code: code, message: message)
        case .streamInterrupted(let message):
            return "Stream interrupted: \(message)"
        case .redirectRefused(let originalURL, let redirectedURL, let status):
            return "Refused cross-origin redirect (HTTP \(status)) from \(originalURL.absoluteString) to \(redirectedURL.absoluteString)."
        case .networkUnavailable(let message):
            return "Network unavailable: \(message)"
        case .serverError(let status, let code, _, let message):
            return formatError("Remote server error", status: status, code: code, message: message)
        case .httpError(let status, let code, _, let message):
            return formatError("HTTP error", status: status, code: code, message: message)
        }
    }

    private func formatError(_ prefix: String, status: Int?, code: String?, message: String) -> String {
        var parts = [prefix]
        if let status {
            parts.append("(HTTP \(status))")
        }
        if let code, !code.isEmpty {
            parts.append("[\(code)]")
        }
        let header = parts.joined(separator: " ")
        return message.isEmpty ? header : "\(header): \(message)"
    }
}

package enum WireCapability: Sendable, Equatable {
    case vision
    case guidedGeneration
    case reasoning
    case toolCalling
}

/// Wire-layer dual error classification decoupled from `FoundationModels`.
package enum WireErrorClassification: Sendable, Equatable {
    case remote(RemoteModelError)
    case rateLimited(resetDate: Date?, retryAfter: Duration?, providerCode: String?, message: String)
    case timeout(message: String)
    case contextSizeExceeded(contextSize: Int, tokenCount: Int, message: String)
    case guardrailViolation(providerCode: String?, message: String)
    case refusal(explanation: String, message: String)
    case unsupportedCapability(WireCapability, message: String)
    case unsupportedGenerationGuide(schemaName: String?, message: String)
    case parsingFailed(rawContent: String, message: String)
    case cancelled

    package var isRetryable: Bool {
        switch self {
        case .rateLimited, .timeout:
            return true
        case .remote(let error):
            return error.isRetryable
        case .contextSizeExceeded,
             .guardrailViolation,
             .refusal,
             .unsupportedCapability,
             .unsupportedGenerationGuide,
             .parsingFailed,
             .cancelled:
            return false
        }
    }

    package var retryAfter: Duration? {
        switch self {
        case .rateLimited(_, let delay, _, _):
            return delay
        case .remote(let error):
            return error.retryAfter
        default:
            return nil
        }
    }
}

/// Internal carrier thrown by wire operations so `RetryExecutor` can inspect classification
/// and `x-should-retry` hints before converting to final caller-facing errors.
package struct WireRetryableError: Error, Sendable, Equatable {
    package var classification: WireErrorClassification
    package var shouldRetryHeader: Bool?

    package init(classification: WireErrorClassification, shouldRetryHeader: Bool? = nil) {
        self.classification = classification
        self.shouldRetryHeader = shouldRetryHeader
    }
}
