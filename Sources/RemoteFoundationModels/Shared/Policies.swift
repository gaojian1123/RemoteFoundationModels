import Foundation

/// Request, event and pre-commit retry budgets for remote inference.
public struct ExecutionPolicy: Sendable, Hashable {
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
}

/// Local image encoding and permission to send unmodified PDF attachments.
public struct AttachmentPolicy: Sendable, Hashable {
  /// How to normalize and encode images before sending them.
  public var imageEncoding: ImageEncoding
  /// Aggregate PDF budget, or `nil` to disable PDF input.
  public var pdfAttachments: PDFAttachmentOptions?

  /// Uses the default image encoder and disables PDF attachments.
  public static let `default` = AttachmentPolicy()

  /// Configures image encoding and optional inline PDF input.
  public init(imageEncoding: ImageEncoding = .default, pdfAttachments: PDFAttachmentOptions? = nil) {
    self.imageEncoding = imageEncoding
    self.pdfAttachments = pdfAttachments
  }
}

/// Which same-origin reasoning entries and tool call signatures to replay.
public enum ReasoningReplayScope: String, Sendable, Hashable, Codable {
  /// Retain reasoning from the current user prompt through its tool rounds.
  case currentTurn
  /// Also retain reasoning from earlier user turns.
  case allTurns
}

/// REST path version selected once for a native Gemini endpoint.
public enum GeminiAPIVersion: String, Sendable, Hashable, Codable {
  /// Default Gemini REST version, including preview features.
  case v1beta
  /// Stable Gemini REST API segment (`v1`).
  case v1

  /// Default API version segment (`.v1beta`).
  public static let `default`: GeminiAPIVersion = .v1beta
}

extension Duration {
  /// Returns `timeout` when strictly positive, or `nil` when `nil` or non-positive (`<= .zero`).
  static func normalizedPositiveTimeout(_ timeout: Duration?) -> Duration? {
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
