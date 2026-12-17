import Foundation

/// Pre-commit transient retry configuration shared across remote inference models and model discovery.
///
/// For streaming inference, retries apply only before the committed output barrier (the first
/// caller-visible text, reasoning, or tool-call output). Once output begins—or when a failure is
/// `CancellationError` or ``RemoteModelError/quotaExceeded(statusCode:providerCode:message:)``—no
/// further retries are attempted. Server backoff hints (`Retry-After`, `retry-after-ms`,
/// `google.rpc.RetryInfo`) and `x-should-retry` headers are honored up to ``longestServerWait``.
public struct RetryPolicy: Sendable, Hashable, Codable {
  /// Maximum number of retry attempts after the initial failure (clamped to `>= 0`).
  public var maxRetries: Int {
    didSet { maxRetries = max(0, maxRetries) }
  }
  /// Base delay before the first retry attempt (clamped to `>= .zero`).
  public var initialDelay: Duration {
    didSet { initialDelay = max(.zero, initialDelay) }
  }
  /// Upper bound for exponential backoff delays (clamped to `>= .zero`).
  public var maxDelay: Duration {
    didSet { maxDelay = max(.zero, maxDelay) }
  }
  /// Maximum server-requested `Retry-After` wait duration honored before failing fast
  /// (clamped to `>= .zero`).
  public var longestServerWait: Duration {
    didSet { longestServerWait = max(.zero, longestServerWait) }
  }
  /// Fractional symmetric jitter around computed backoff (clamped to `0.0...1.0`; non-finite
  /// values fall back to `0.25`; for example, `0.25` yields `0.75...1.25`).
  public var jitterFactor: Double {
    didSet { jitterFactor = jitterFactor.clampedUnitInterval(default: 0.25) }
  }

  /// Creates a retry policy with clamped retry count, durations, and jitter factor.
  public init(
    maxRetries: Int = 2,
    initialDelay: Duration = .milliseconds(500),
    maxDelay: Duration = .seconds(8),
    longestServerWait: Duration = .seconds(30),
    jitterFactor: Double = 0.25,
  ) {
    self.maxRetries = max(0, maxRetries)
    self.initialDelay = max(.zero, initialDelay)
    self.maxDelay = max(.zero, maxDelay)
    self.longestServerWait = max(.zero, longestServerWait)
    self.jitterFactor = jitterFactor.clampedUnitInterval(default: 0.25)
  }

  /// Decodes a retry policy, sanitizing decoded bounds.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      maxRetries: try container.decode(Int.self, forKey: .maxRetries),
      initialDelay: try container.decode(Duration.self, forKey: .initialDelay),
      maxDelay: try container.decode(Duration.self, forKey: .maxDelay),
      longestServerWait: try container.decode(Duration.self, forKey: .longestServerWait),
      jitterFactor: try container.decode(Double.self, forKey: .jitterFactor),
    )
  }

  /// Default retry policy (2 retries with exponential backoff and 25% jitter).
  public static let `default` = RetryPolicy()
  /// Retry policy that performs zero retries.
  public static let disabled = RetryPolicy(maxRetries: 0)
}
