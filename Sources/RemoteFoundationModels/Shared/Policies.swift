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

/// A per-request byte budget for one file attachment category.
///
/// ``AttachmentPolicy/pdf``, ``AttachmentPolicy/text``, and ``AttachmentPolicy/document``
/// have independent limits that include retained history.
public struct FileAttachmentOptions: Sendable, Hashable, Codable {
  /// Maximum aggregate raw size across retained files in this category, clamped to at least one byte.
  public var maxTotalBytes: Int {
    didSet { maxTotalBytes = max(1, maxTotalBytes) }
  }

  /// Allows up to 10 MiB of files in this category per request.
  public static let `default` = FileAttachmentOptions()

  /// Sets the raw byte limit before decoding or Base64 encoding.
  public init(maxTotalBytes: Int = 10 * 1024 * 1024) {
    self.maxTotalBytes = max(1, maxTotalBytes)
  }

  /// Decodes the budget, clamping the limit to at least one byte.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(maxTotalBytes: try container.decode(Int.self, forKey: .maxTotalBytes))
  }
}

/// Independent policies for sending images and prompt files.
public struct AttachmentPolicy: Sendable, Hashable {
  /// How to encode images, or `nil` to disable image input and remove `.vision` from the model's capabilities.
  public var image: ImageEncoding?
  /// Aggregate PDF budget independent of `.vision`, or `nil` to disable PDF input.
  public var pdf: FileAttachmentOptions?
  /// Budget for UTF-8 files sent as prompt text, or `nil` to disable text attachments.
  public var text: FileAttachmentOptions?
  /// Budget for unmodified Office and OpenDocument files, or `nil` to disable document input.
  public var document: FileAttachmentOptions?

  /// Uses the default image encoder and disables file attachments.
  public static let `default` = AttachmentPolicy()
  /// Disables all attachment input, including images returned by tools.
  public static let disabled = AttachmentPolicy(image: nil, pdf: nil, text: nil, document: nil)

  /// Configures each attachment type independently, with `nil` disabling that type.
  public init(
    image: ImageEncoding? = .default,
    pdf: FileAttachmentOptions? = nil,
    text: FileAttachmentOptions? = nil,
    document: FileAttachmentOptions? = nil,
  ) {
    self.image = image
    self.pdf = pdf
    self.text = text
    self.document = document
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
