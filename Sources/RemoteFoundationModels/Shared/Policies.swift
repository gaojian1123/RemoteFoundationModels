import Foundation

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

/// REST API version path segment used by Google Gemini endpoints (such as
/// ``GeminiInteractionsModel`` and ``ModelDiscoveryProtocol/geminiNative(apiVersion:)``).
public enum GeminiAPIVersion: Sendable, Hashable, Codable {
  /// Default REST path segment (`v1beta`) used by Google Gemini endpoints.
  ///
  /// The `v1beta` segment identifies Google's REST URL routing path rather than API maturity;
  /// the Gemini Interactions API is generally available (GA) while remaining served under
  /// `/v1beta/interactions`.
  case v1beta
  /// Stable Gemini REST API segment (`v1`).
  case v1
  /// Alpha Gemini REST API segment (`v1alpha`).
  case v1alpha
  /// Custom version segment supplied by the caller.
  case custom(String)

  /// Default API version segment (`.v1beta`).
  public static let `default`: GeminiAPIVersion = .v1beta

  /// Normalized path segment string without leading or trailing slashes (falling back to
  /// `"v1beta"` when a custom segment is empty or whitespace/slash-only).
  public var pathSegment: String {
    switch self {
    case .v1beta:
      return "v1beta"
    case .v1:
      return "v1"
    case .v1alpha:
      return "v1alpha"
    case .custom(let raw):
      let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\r\n"))
      return trimmed.isEmpty ? "v1beta" : trimmed
    }
  }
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
