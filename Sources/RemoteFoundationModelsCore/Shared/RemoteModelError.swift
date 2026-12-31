public import Foundation
internal import FoundationModels

/// Structured errors for remote configuration, request validation, HTTP, and provider failures.
///
/// Default descriptions report the category and HTTP status. Associated values, including
/// provider messages and codes, can contain sensitive data. Inspect them separately from logs.
///
/// Inference adapters map semantic failures (`rateLimited`, `timeout`, `contextSizeExceeded`,
/// `guardrailViolation`, `refusal`, `unsupportedCapability`, `unsupportedTranscriptContent`,
/// `unsupportedGenerationGuide`) to Apple `LanguageModelError`, model output and tool argument
/// syntax/schema failures to `GeneratedContent.ParsingError`, and surface all other local
/// validation, environment, remote, or transport failures as `RemoteModelError`. Model discovery
/// stays independent of `FoundationModels` and throws `RemoteModelError`, transport errors (such as
/// `URLError`), or `CancellationError` directly. Model discovery also propagates credential
/// provider errors, which inference maps to `missingCredentials` unless cancelled.
@nonexhaustive
public enum RemoteModelError: Error, LocalizedError, CustomStringConvertible, Sendable, Hashable {
  /// Local endpoint, model, executor, or hosted-tool configuration is invalid.
  case invalidConfiguration(message: String)
  /// Per-turn request options or turn controls are invalid or unsupported by this protocol dialect.
  case invalidRequest(message: String)
  /// The local OS version or build SDK cannot deliver a required feature or model output.
  case unsupportedEnvironment(message: String)
  /// Authentication credentials were unavailable, empty, or conflicting.
  case missingCredentials(message: String)
  /// The remote server rejected authentication credentials (typically HTTP 401).
  case unauthorized(statusCode: Int? = nil, providerCode: String? = nil, message: String)
  /// The authenticated caller lacks permission for the requested resource (typically HTTP 403).
  case forbidden(statusCode: Int? = nil, providerCode: String? = nil, message: String)
  /// Account billing, balance, or usage quota has been exhausted (non-retryable).
  case quotaExceeded(statusCode: Int? = nil, providerCode: String? = nil, message: String)
  /// The remote endpoint does not support the expected protocol or returned an incompatible payload.
  case incompatibleEndpoint(statusCode: Int? = nil, providerCode: String? = nil, message: String)
  /// A streaming or unary response terminated before producing a complete result (such as
  /// premature SSE EOF, `aborted`/`insufficient_system_resource` termination, a nonterminal
  /// completion status, length truncation with no text or with pending tool calls or unfinished
  /// media, or unfinished media generation).
  ///
  /// Structured-output truncation throws `GeneratedContent.ParsingError`, while length-limited
  /// free-text responses with emitted content complete with their accumulated text.
  case responseInterrupted(message: String)
  /// The remote server returned an unclassified error payload without an HTTP error status or
  /// embedded numeric `4xx`/`5xx` code (such as an HTTP 200 JSON or SSE error payload carrying
  /// `unsupported_parameter`, `invalid_request`, or `"api_error"`).
  case providerError(providerCode: String? = nil, message: String)
  /// An HTTP redirect was refused by the transport's redirect policy.
  case redirectRefused(originalURL: URL, redirectedURL: URL, statusCode: Int)
  /// A transport authentication challenge (such as TLS server trust, client certificate,
  /// or HTTP/proxy authentication) was cancelled.
  case authenticationChallengeCancelled(authenticationMethod: String? = nil, host: String? = nil)
  /// A transient connectivity failure prevented reaching the network or remote host.
  case networkUnavailable(message: String)
  /// A non-transient HTTP transport failure occurred (such as TLS/certificate validation,
  /// App Transport Security policy, an invalid URL, a non-HTTP response, or an unclassified
  /// custom `HTTPTransport` error).
  case transportFailure(message: String)
  /// The remote server returned a transient server failure (typically HTTP 5xx or a documented
  /// transient provider code).
  case serverError(statusCode: Int? = nil, providerCode: String? = nil, retryAfter: Duration? = nil, message: String)
  /// The remote server returned an unclassified HTTP error status.
  case httpError(statusCode: Int, providerCode: String? = nil, retryAfter: Duration? = nil, message: String)

  /// Associated HTTP status code, if the error originated from an HTTP response or embedded numeric status.
  public var statusCode: Int? {
    switch self {
    case .invalidConfiguration,
      .invalidRequest,
      .unsupportedEnvironment,
      .missingCredentials,
      .responseInterrupted,
      .providerError,
      .authenticationChallengeCancelled,
      .networkUnavailable,
      .transportFailure:
      return nil
    case .unauthorized(let status, _, _),
      .forbidden(let status, _, _),
      .quotaExceeded(let status, _, _),
      .incompatibleEndpoint(let status, _, _),
      .serverError(let status, _, _, _):
      return status
    case .httpError(let status, _, _, _):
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
      .providerError(let code, _),
      .serverError(_, let code, _, _),
      .httpError(_, let code, _, _):
      return code
    case .invalidConfiguration,
      .invalidRequest,
      .unsupportedEnvironment,
      .missingCredentials,
      .responseInterrupted,
      .redirectRefused,
      .authenticationChallengeCancelled,
      .networkUnavailable,
      .transportFailure:
      return nil
    }
  }

  /// Associated error message, or `nil` for cases that do not carry a message
  /// (``redirectRefused(originalURL:redirectedURL:statusCode:)`` and
  /// ``authenticationChallengeCancelled(authenticationMethod:host:)``).
  ///
  /// - Important: Not log-safe. Associated messages may contain provider error text. Continue
  ///   using ``description`` or ``errorDescription`` for content-free diagnostics.
  public var message: String? {
    switch self {
    case .invalidConfiguration(let message),
      .invalidRequest(let message),
      .unsupportedEnvironment(let message),
      .missingCredentials(let message),
      .unauthorized(_, _, let message),
      .forbidden(_, _, let message),
      .quotaExceeded(_, _, let message),
      .incompatibleEndpoint(_, _, let message),
      .responseInterrupted(let message),
      .providerError(_, let message),
      .networkUnavailable(let message),
      .transportFailure(let message),
      .serverError(_, _, _, let message),
      .httpError(_, _, _, let message):
      return message
    case .redirectRefused,
      .authenticationChallengeCancelled:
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
    case .invalidConfiguration,
      .invalidRequest,
      .unsupportedEnvironment,
      .missingCredentials,
      .unauthorized,
      .forbidden,
      .quotaExceeded,
      .incompatibleEndpoint,
      .responseInterrupted,
      .providerError,
      .redirectRefused,
      .authenticationChallengeCancelled,
      .transportFailure:
      return false
    }
  }

  /// Localized English diagnostic summary describing the remote failure.
  public var errorDescription: String? { description }

  /// A diagnostic summary that doesn't interpolate provider or transport details.
  public var description: String {
    let summary =
      switch self {
      case .invalidConfiguration: "Invalid configuration"
      case .invalidRequest: "Invalid request"
      case .unsupportedEnvironment: "Unsupported environment"
      case .missingCredentials: "Missing credentials"
      case .unauthorized: "Unauthorized"
      case .forbidden: "Forbidden"
      case .quotaExceeded: "Quota exceeded"
      case .incompatibleEndpoint: "Incompatible endpoint"
      case .responseInterrupted: "Response interrupted"
      case .providerError: "Provider error"
      case .redirectRefused: "Refused HTTP redirect"
      case .authenticationChallengeCancelled: "Authentication challenge cancelled"
      case .networkUnavailable: "Network unavailable"
      case .transportFailure: "HTTP transport failure"
      case .serverError: "Remote server error"
      case .httpError: "HTTP error"
      }
    if let statusCode { return "\(summary) (HTTP \(statusCode))" }
    return summary
  }

  static func redactedRedirect(from source: URL, to target: URL, statusCode: Int) -> Self {
    guard let original = EndpointURLResolver.credentialFreeComponents(source)?.url,
      let destination = EndpointURLResolver.credentialFreeComponents(target)?.url
    else {
      return .incompatibleEndpoint(statusCode: statusCode, message: "Refused HTTP redirect with an invalid URL.")
    }
    return .redirectRefused(originalURL: original, redirectedURL: destination, statusCode: statusCode)
  }

  func redactingDetails(_ redact: (String) -> String) -> Self {
    switch self {
    case .invalidConfiguration(let message):
      .invalidConfiguration(message: redact(message))
    case .invalidRequest(let message):
      .invalidRequest(message: redact(message))
    case .unsupportedEnvironment(let message):
      .unsupportedEnvironment(message: redact(message))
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
    case .responseInterrupted(let message):
      .responseInterrupted(message: redact(message))
    case .providerError(let code, let message):
      .providerError(providerCode: code.map(redact), message: redact(message))
    case .redirectRefused(let source, let target, let status):
      .redactedRedirect(from: source, to: target, statusCode: status)
    case .authenticationChallengeCancelled(let method, let host):
      .authenticationChallengeCancelled(authenticationMethod: method.map(redact), host: host.map(redact))
    case .networkUnavailable(let message):
      .networkUnavailable(message: redact(message))
    case .transportFailure(let message):
      .transportFailure(message: redact(message))
    case .serverError(let status, let code, let delay, let message):
      .serverError(statusCode: status, providerCode: code.map(redact), retryAfter: delay, message: redact(message))
    case .httpError(let status, let code, let delay, let message):
      .httpError(statusCode: status, providerCode: code.map(redact), retryAfter: delay, message: redact(message))
    }
  }
}

/// Internal dual error classification shared by model discovery (`RemoteModelError`/
/// `URLError`) and `LanguageModelExecutor` adapters (`LanguageModelError`).
package enum WireErrorClassification: Sendable, Equatable {
  case remote(RemoteModelError)
  case rateLimited(
    statusCode: Int? = nil, resetDate: Date?, retryAfter: Duration?, providerCode: String?, message: String,
  )
  case timeout(statusCode: Int? = nil, retryAfter: Duration? = nil, providerCode: String? = nil, message: String)
  case contextSizeExceeded(statusCode: Int? = nil, contextSize: Int, tokenCount: Int, message: String)
  case guardrailViolation(statusCode: Int? = nil, providerCode: String?, message: String)
  case cancelled

  package var isRetryable: Bool {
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

  package var retryAfter: Duration? {
    switch self {
    case .rateLimited(_, _, let delay, _, _),
      .timeout(_, let delay, _, _):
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
  package func toFoundationModelsError() -> any Error {
    switch self {
    case .remote(let error):
      return error
    case .rateLimited(_, let resetDate, _, _, _):
      return LanguageModelError.rateLimited(
        .init(resetDate: resetDate, debugDescription: "The request exceeded the provider's rate limit.")
      )
    case .timeout:
      return LanguageModelError.timeout(.init(debugDescription: "The remote request timed out."))
    case .contextSizeExceeded(_, let contextSize, let tokenCount, _):
      return LanguageModelError.contextSizeExceeded(
        .init(
          contextSize: contextSize, tokenCount: tokenCount,
          debugDescription: "The request exceeded the model's context window.",
        )
      )
    case .guardrailViolation:
      return LanguageModelError.guardrailViolation(.init(debugDescription: "The provider blocked the request."))
    case .cancelled:
      return CancellationError()
    }
  }
}

extension RemoteHTTPFailure {
  /// Converts this HTTP failure's classification into Apple `LanguageModelError`,
  /// `CancellationError`, or `RemoteModelError`.
  package func toFoundationModelsError() -> any Error {
    classification.toFoundationModelsError()
  }
}
