public import Foundation
internal import FoundationModels

/// Structured English developer diagnostics for remote HTTP/provider failures
/// that do not map directly to Apple `LanguageModelError`.
public enum RemoteModelError: Error, LocalizedError, Sendable, Equatable {
  /// Authentication credentials were missing or empty when constructing the request.
  case missingCredentials(message: String)
  /// The remote server rejected authentication credentials (typically HTTP 401).
  case unauthorized(statusCode: Int = 401, providerCode: String? = nil, message: String)
  /// The authenticated caller lacks permission for the requested resource (typically HTTP 403).
  case forbidden(statusCode: Int = 403, providerCode: String? = nil, message: String)
  /// Account billing, balance, or usage quota has been exhausted (non-retryable).
  case quotaExceeded(statusCode: Int, providerCode: String? = nil, message: String)
  /// The remote endpoint does not support the expected protocol or payload shape.
  case incompatibleEndpoint(statusCode: Int? = nil, providerCode: String? = nil, message: String)
  /// An active streaming response terminated unexpectedly or timed out while idle.
  case streamInterrupted(message: String)
  /// A cross-origin HTTP redirect was refused to protect credentials.
  case redirectRefused(originalURL: URL, redirectedURL: URL, statusCode: Int)
  /// The network or remote host could not be reached.
  case networkUnavailable(message: String)
  /// The remote server returned a 5xx transient server failure.
  case serverError(statusCode: Int, providerCode: String? = nil, retryAfter: Duration? = nil, message: String)
  /// The remote server returned an unclassified HTTP error status.
  case httpError(statusCode: Int, providerCode: String? = nil, retryAfter: Duration? = nil, message: String)

  /// Associated HTTP status code, if the error originated from an HTTP response.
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

  /// Provider-specific machine-readable error code, if present in the response body.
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

  /// Server-suggested backoff delay parsed from `Retry-After` or `retry-after-ms`, if any.
  public var retryAfter: Duration? {
    switch self {
    case .serverError(_, _, let retryAfter, _),
      .httpError(_, _, let retryAfter, _):
      return retryAfter
    default:
      return nil
    }
  }

  /// Whether this error represents a transient failure eligible for pre-first-byte retries.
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

  /// Whether this error indicates exhausted account quota or billing balance.
  public var isQuotaExhausted: Bool {
    if case .quotaExceeded = self {
      return true
    }
    return false
  }

  /// Localized English diagnostic summary describing the remote failure.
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
      return
        "Refused cross-origin redirect (HTTP \(status)) from \(originalURL.absoluteString) to \(redirectedURL.absoluteString)."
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

extension WireCapability {
  var foundationModelsCapability: LanguageModelCapabilities.Capability {
    switch self {
    case .vision:
      return .vision
    case .guidedGeneration:
      return .guidedGeneration
    case .reasoning:
      return .reasoning
    case .toolCalling:
      return .toolCalling
    }
  }
}

package extension WireErrorClassification {
  /// Converts a wire-layer classification into Apple `LanguageModelError`,
  /// `GeneratedContent.ParsingError`, `CancellationError`, or `RemoteModelError`.
  func toFoundationModelsError() -> any Error {
    switch self {
    case .remote(let error):
      return error
    case .rateLimited(let resetDate, _, _, let message):
      return LanguageModelError.rateLimited(
        .init(resetDate: resetDate, debugDescription: message)
      )
    case .timeout(let message):
      return LanguageModelError.timeout(
        .init(debugDescription: message)
      )
    case .contextSizeExceeded(let contextSize, let tokenCount, let message):
      return LanguageModelError.contextSizeExceeded(
        .init(contextSize: contextSize, tokenCount: tokenCount, debugDescription: message)
      )
    case .guardrailViolation(_, let message):
      return LanguageModelError.guardrailViolation(
        .init(debugDescription: message)
      )
    case .refusal(let explanation, let message):
      return LanguageModelError.refusal(
        .init(explanation: explanation, debugDescription: message)
      )
    case .unsupportedCapability(let capability, let message):
      return LanguageModelError.unsupportedCapability(
        .init(capability: capability.foundationModelsCapability, debugDescription: message)
      )
    case .unsupportedGenerationGuide(let schemaName, let message):
      return LanguageModelError.unsupportedGenerationGuide(
        .init(schemaName: schemaName, debugDescription: message)
      )
    case .parsingFailed(let rawContent, let message):
      return GeneratedContent.ParsingError(
        rawContent: rawContent,
        debugDescription: message,
      )
    case .cancelled:
      return CancellationError()
    }
  }
}

extension RemoteHTTPFailure {
  /// Converts this HTTP failure's classification into Apple `LanguageModelError`,
  /// `GeneratedContent.ParsingError`, `CancellationError`, or `RemoteModelError`.
  func toFoundationModelsError() -> any Error {
    classification.toFoundationModelsError()
  }
}
