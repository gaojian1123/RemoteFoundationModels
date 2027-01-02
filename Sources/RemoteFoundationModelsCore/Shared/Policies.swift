import Foundation

/// How a single inference turn uses an optional model setting.
public enum TurnOverride<Value: Sendable & Hashable & Codable>: Sendable, Hashable, Codable {
  /// Use the model's default value, if any.
  case inherit
  /// Ignore the model default and leave the optional setting unspecified for this turn.
  case omit
  /// Replace the entire setting for this turn, without merging it with the default.
  case set(Value)

  package func resolved(over defaultValue: Value?) -> Value? {
    switch self {
    case .inherit: defaultValue
    case .omit: nil
    case .set(let value): value
    }
  }
}

/// Request, event and pre-commit retry budgets for remote inference.
public struct ExecutionPolicy: Sendable, Hashable, Codable {
  /// Timeout passed to the transport for each HTTP request, clamped to zero or greater.
  public var requestTimeout: Duration {
    didSet { requestTimeout = max(.zero, requestTimeout) }
  }
  /// Maximum wait for a complete SSE event, ignoring comments and disabled by `nil` or nonpositive values.
  public var sseIdleTimeout: Duration? {
    didSet { sseIdleTimeout = Duration.normalizedPositiveTimeout(sseIdleTimeout) }
  }
  /// Transient failure budget before any output is committed.
  public var retryPolicy: RetryPolicy

  /// The default inference budgets: 120 seconds per request and 60 seconds between events.
  public static let `default` = ExecutionPolicy()

  /// Creates execution budgets independent of model discovery and continuation limits.
  public init(
    requestTimeout: Duration = .seconds(120),
    sseIdleTimeout: Duration? = .seconds(60),
    retryPolicy: RetryPolicy = .default,
  ) {
    self.requestTimeout = max(.zero, requestTimeout)
    self.sseIdleTimeout = Duration.normalizedPositiveTimeout(sseIdleTimeout)
    self.retryPolicy = retryPolicy
  }

  /// Decodes execution budgets, clamping decoded timeout bounds.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      requestTimeout: try container.decode(Duration.self, forKey: .requestTimeout),
      sseIdleTimeout: try container.decodeIfPresent(Duration.self, forKey: .sseIdleTimeout),
      retryPolicy: try container.decode(RetryPolicy.self, forKey: .retryPolicy),
    )
  }
}

/// Which same-origin reasoning entries and tool call signatures to replay.
public enum ReasoningReplayScope: String, Sendable, Hashable, Codable {
  /// Retain reasoning from the current user prompt through its tool rounds.
  case currentTurn
  /// Also retain reasoning from earlier user turns.
  case allTurns
}

extension Duration {
  /// Returns `timeout` when strictly positive, or `nil` when `nil` or non-positive (`<= .zero`).
  package static func normalizedPositiveTimeout(_ timeout: Duration?) -> Duration? {
    timeout.flatMap { $0 > .zero ? $0 : nil }
  }
}

extension Double {
  /// Clamps a finite value into `0.0...1.0` (canonicalizing `-0.0` to `0.0`), falling back to
  /// `defaultValue` when non-finite (`NaN` / `±Infinity`).
  func clampedUnitInterval(default defaultValue: Double) -> Double {
    guard isFinite else { return defaultValue }
    let clamped = min(max(0.0, self), 1.0)
    return clamped == 0.0 ? 0.0 : clamped
  }
}

extension RawRepresentable where RawValue == String {
  /// The wire string trimmed of surrounding whitespace and newlines.
  package var trimmedRawValue: String {
    rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Validates that ``trimmedRawValue`` is non-empty, throwing `RemoteModelError.invalidConfiguration`.
  @discardableResult
  package func requireNonBlankRawValue(message: String) throws -> String {
    let trimmed = trimmedRawValue
    guard !trimmed.isEmpty else {
      throw RemoteModelError.invalidConfiguration(message: message)
    }
    return trimmed
  }
}
