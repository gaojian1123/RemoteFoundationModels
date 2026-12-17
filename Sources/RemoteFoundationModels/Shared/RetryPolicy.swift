import Foundation

/// Pre-commit transient retry configuration shared across remote inference models and model discovery.
///
/// For streaming inference, retries apply only before the committed output barrier (the first
/// caller-visible text, reasoning, or tool-call output). Once output begins—or when a failure is
/// `CancellationError` or ``RemoteModelError/quotaExceeded(statusCode:providerCode:message:)``—no
/// further retries are attempted. Server backoff hints (`Retry-After`, `retry-after-ms`,
/// `google.rpc.RetryInfo`) and `x-should-retry` headers are honored up to ``longestServerWait``.
public struct RetryPolicy: Sendable, Hashable, Codable {
  /// Maximum number of retry attempts after the initial failure.
  public var maxRetries: Int
  /// Base delay before the first retry attempt.
  public var initialDelay: Duration
  /// Upper bound for exponential backoff delays.
  public var maxDelay: Duration
  /// Maximum server-requested `Retry-After` wait duration honored before failing fast.
  public var longestServerWait: Duration
  /// Fractional symmetric jitter around computed backoff (for example, `0.25` yields `0.75...1.25`).
  public var jitterFactor: Double

  /// Creates a retry policy with clamped retry count and jitter factor.
  public init(
    maxRetries: Int = 2,
    initialDelay: Duration = .milliseconds(500),
    maxDelay: Duration = .seconds(8),
    longestServerWait: Duration = .seconds(30),
    jitterFactor: Double = 0.25,
  ) {
    self.maxRetries = max(0, maxRetries)
    self.initialDelay = initialDelay
    self.maxDelay = maxDelay
    self.longestServerWait = longestServerWait
    self.jitterFactor = min(max(0, jitterFactor), 1.0)
  }

  /// Default retry policy (2 retries with exponential backoff and 25% jitter).
  public static let `default` = RetryPolicy()
  /// Retry policy that performs zero retries.
  public static let disabled = RetryPolicy(maxRetries: 0)
}
