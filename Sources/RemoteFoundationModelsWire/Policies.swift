import Foundation

/// Controls whether a remote endpoint stores request/response state server-side.
/// Shared by OpenAI Responses and Google Gemini Interactions.
public enum ServerStoragePolicy: String, Sendable, Hashable, Codable {
    /// Stateless default: explicitly emits `"store": false` and forbids server-side state references.
    case notStored
    /// Explicitly emits `"store": true`.
    case stored
    /// Omits the `"store"` field, delegating to the provider default.
    case providerDefault

    public static let `default`: ServerStoragePolicy = .notStored
}

/// Controls implicit server-side prefix caching behavior (e.g. Gemini Interactions `cache_control`).
public enum ImplicitCacheControl: String, Sendable, Hashable, Codable {
    /// Omits `"cache_control"`, delegating to the provider default.
    case providerDefault
    /// Explicitly emits `"cache_control": "off"` to disable server-side implicit prefix caching.
    case off

    public static let `default`: ImplicitCacheControl = .providerDefault
}
