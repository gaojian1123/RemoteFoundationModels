public import Foundation
internal import FoundationModels

/// Structured English developer diagnostics for remote HTTP and provider failures.
///
/// Inference adapters map semantic failures (`rateLimited`, `timeout`, `contextSizeExceeded`,
/// `guardrailViolation`, `refusal`, `unsupportedTranscriptContent`) to Apple `LanguageModelError`
/// and surface all other remote or transport failures as `RemoteModelError`. Model discovery
/// stays independent of `FoundationModels` and throws `RemoteModelError`, transport errors (such as
/// `URLError`), or `CancellationError` directly. Both operations propagate errors thrown
/// by credential providers unchanged.
public enum RemoteModelError: Error, LocalizedError, CustomStringConvertible, Sendable, Hashable {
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
  /// An active streaming response terminated unexpectedly before completion.
  case streamInterrupted(message: String)
  /// An HTTP redirect was refused by the transport's redirect policy.
  case redirectRefused(originalURL: URL, redirectedURL: URL, statusCode: Int)
  /// A transport authentication challenge (such as TLS server trust, client certificate,
  /// or HTTP/proxy authentication) was cancelled.
  case authenticationChallengeCancelled(authenticationMethod: String, host: String)
  /// The network or remote host could not be reached.
  case networkUnavailable(message: String)
  /// The remote server returned a 5xx transient server failure.
  case serverError(statusCode: Int, providerCode: String? = nil, retryAfter: Duration? = nil, message: String)
  /// The remote server returned an unclassified HTTP error status.
  case httpError(statusCode: Int, providerCode: String? = nil, retryAfter: Duration? = nil, message: String)

  /// Associated HTTP status code, if the error originated from an HTTP response.
  public var statusCode: Int? {
    switch self {
    case .missingCredentials, .streamInterrupted, .authenticationChallengeCancelled, .networkUnavailable:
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
    case .missingCredentials,
      .streamInterrupted,
      .redirectRefused,
      .authenticationChallengeCancelled,
      .networkUnavailable:
      return nil
    }
  }

  /// Server-suggested backoff delay parsed from `Retry-After`, `retry-after-ms`, or
  /// `google.rpc.RetryInfo`, if any.
  public var retryAfter: Duration? {
    switch self {
    case .serverError(_, _, let retryAfter, _),
      .httpError(_, _, let retryAfter, _):
      return retryAfter
    default:
      return nil
    }
  }

  /// Whether this error represents a transient failure eligible for pre-commit retries.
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
      .redirectRefused,
      .authenticationChallengeCancelled:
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
  public var errorDescription: String? { description }

  /// Diagnostic summary with user information, query, and fragment removed from redirect URLs.
  public var description: String {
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
      let redactedOriginal = EndpointURLResolver.redactedURLDescription(originalURL)
      let redactedRedirected = EndpointURLResolver.redactedURLDescription(redirectedURL)
      return "Refused HTTP redirect (HTTP \(status)) from \(redactedOriginal) to \(redactedRedirected)."
    case .authenticationChallengeCancelled(let authenticationMethod, let host):
      return "Authentication challenge (\(authenticationMethod)) cancelled for host \(host)."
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

  static func redactedRedirect(from source: URL, to target: URL, statusCode: Int) -> Self {
    guard let original = EndpointURLResolver.credentialFreeComponents(source)?.url,
      let destination = EndpointURLResolver.credentialFreeComponents(target)?.url
    else {
      return .incompatibleEndpoint(statusCode: statusCode, message: "Refused HTTP redirect with an invalid URL.")
    }
    return .redirectRefused(originalURL: original, redirectedURL: destination, statusCode: statusCode)
  }

  func redactingDiagnostics(_ redact: (String) -> String) -> Self {
    switch self {
    case .missingCredentials(let message):
      .missingCredentials(message: redact(message))
    case .unauthorized(let status, let code, let message):
      .unauthorized(statusCode: status, providerCode: code.map(redact), message: redact(message))
    case .forbidden(let status, let code, let message):
      .forbidden(statusCode: status, providerCode: code.map(redact), message: redact(message))
    case .quotaExceeded(let status, let code, let message):
      .quotaExceeded(statusCode: status, providerCode: code.map(redact), message: redact(message))
    case .incompatibleEndpoint(let status, let code, let message):
      .incompatibleEndpoint(statusCode: status, providerCode: code.map(redact), message: redact(message))
    case .streamInterrupted(let message):
      .streamInterrupted(message: redact(message))
    case .redirectRefused(let source, let target, let status):
      .redactedRedirect(from: source, to: target, statusCode: status)
    case .authenticationChallengeCancelled(let method, let host):
      .authenticationChallengeCancelled(authenticationMethod: redact(method), host: redact(host))
    case .networkUnavailable(let message):
      .networkUnavailable(message: redact(message))
    case .serverError(let status, let code, let delay, let message):
      .serverError(statusCode: status, providerCode: code.map(redact), retryAfter: delay, message: redact(message))
    case .httpError(let status, let code, let delay, let message):
      .httpError(statusCode: status, providerCode: code.map(redact), retryAfter: delay, message: redact(message))
    }
  }
}

/// Internal dual error classification shared by model discovery (`RemoteModelError`/
/// `URLError`) and `LanguageModelExecutor` adapters (`LanguageModelError`).
enum WireErrorClassification: Sendable, Equatable {
  case remote(RemoteModelError)
  case rateLimited(resetDate: Date?, retryAfter: Duration?, providerCode: String?, message: String)
  case timeout(retryAfter: Duration? = nil, message: String)
  case contextSizeExceeded(contextSize: Int, tokenCount: Int, message: String)
  case guardrailViolation(providerCode: String?, message: String)
  case cancelled

  var isRetryable: Bool {
    switch self {
    case .rateLimited, .timeout:
      return true
    case .remote(let error):
      return error.isRetryable
    case .contextSizeExceeded,
      .guardrailViolation,
      .cancelled:
      return false
    }
  }

  var retryAfter: Duration? {
    switch self {
    case .rateLimited(_, let delay, _, _),
      .timeout(let delay, _):
      return delay
    case .remote(let error):
      return error.retryAfter
    default:
      return nil
    }
  }
}

extension WireErrorClassification {
  /// Converts a wire-layer classification into Apple `LanguageModelError`,
  /// `CancellationError`, or `RemoteModelError`.
  func toFoundationModelsError() -> any Error {
    switch self {
    case .remote(let error):
      return error
    case .rateLimited(let resetDate, _, _, let message):
      return LanguageModelError.rateLimited(
        .init(resetDate: resetDate, debugDescription: message)
      )
    case .timeout(_, let message):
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
    case .cancelled:
      return CancellationError()
    }
  }
}

extension RemoteHTTPFailure {
  /// Converts this HTTP failure's classification into Apple `LanguageModelError`,
  /// `CancellationError`, or `RemoteModelError`.
  func toFoundationModelsError() -> any Error {
    classification.toFoundationModelsError()
  }
}
