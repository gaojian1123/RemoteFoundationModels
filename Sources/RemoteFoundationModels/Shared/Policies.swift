import Foundation

/// Opts a vision model into sending original inline PDF bytes in user prompts on OS 27.2+.
///
/// PDF metadata is not stripped. The limit covers all retained prompts before Base64 encoding.
public struct PDFAttachmentOptions: Sendable, Hashable, Codable {
  /// Maximum combined PDF byte count per request (nonpositive limits reject all PDFs).
  public var maxTotalBytes: Int

  /// Enables inline PDFs with a default aggregate limit of 10 MiB.
  public init(maxTotalBytes: Int = 10 * 1024 * 1024) {
    self.maxTotalBytes = maxTotalBytes
  }
}

/// Controls whether a remote endpoint stores request/response state server-side.
///
/// Shared by OpenAI Responses and Google Gemini Interactions.
public enum ServerStoragePolicy: String, Sendable, Hashable, Codable {
  /// Stateless default: explicitly emits `"store": false` and forbids server-side state references.
  case notStored
  /// Explicitly emits `"store": true`.
  case stored
  /// Omits the `"store"` field, delegating to the provider default.
  case providerDefault

  /// Default privacy-preserving stateless policy (`.notStored`).
  public static let `default`: ServerStoragePolicy = .notStored
}

/// Controls implicit server-side prefix caching behavior such as Gemini Interactions `cache_control`.
public enum ImplicitCacheControl: String, Sendable, Hashable, Codable {
  /// Omits `"cache_control"`, delegating to the provider default.
  case providerDefault
  /// Explicitly emits `"cache_control": "off"` to disable server-side implicit prefix caching.
  case off

  /// Default policy delegating prefix caching to the provider (`.providerDefault`).
  public static let `default`: ImplicitCacheControl = .providerDefault
}
