import Foundation

/// Pre-commit transient retry configuration shared across remote inference models and model discovery.
///
/// For streaming inference, retries apply only before the committed output barrier (the first
/// caller-visible text, reasoning, data output, or tool-call output, or side-effect-capable hosted
/// container execution). Once committed—or when a failure is `CancellationError` or
/// ``RemoteModelError/quotaExceeded(statusCode:providerCode:message:)``—no further retries are
/// attempted. Server backoff hints (`Retry-After`, `retry-after-ms`, `google.rpc.RetryInfo`) and
/// `x-should-retry` headers are honored up to ``longestServerWait``.
public struct RetryPolicy: Sendable, Hashable, Codable {
  /// Maximum number of retry attempts after the initial failure (clamped to `>= 0`).
  public var maxRetries: Int {
    didSet { maxRetries = max(0, maxRetries) }
  }
  /// Maximum server-requested `Retry-After` wait duration honored before failing fast
  /// (clamped to `>= .zero`).
  public var longestServerWait: Duration {
    didSet { longestServerWait = max(.zero, longestServerWait) }
  }

  /// Creates a retry budget with a nonnegative retry count and server-requested wait limit.
  public init(maxRetries: Int = 2, longestServerWait: Duration = .seconds(30)) {
    self.maxRetries = max(0, maxRetries)
    self.longestServerWait = max(.zero, longestServerWait)
  }

  /// Decodes a retry policy, sanitizing decoded bounds.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      maxRetries: try container.decode(Int.self, forKey: .maxRetries),
      longestServerWait: try container.decode(Duration.self, forKey: .longestServerWait),
    )
  }

  /// Default retry policy (2 retries with exponential backoff and 25% jitter).
  public static let `default` = RetryPolicy()
  /// Retry policy that performs zero retries.
  public static let disabled = RetryPolicy(maxRetries: 0)
}
