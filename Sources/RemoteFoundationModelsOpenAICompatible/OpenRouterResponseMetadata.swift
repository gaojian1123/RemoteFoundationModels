import Foundation

extension OpenRouter {
  /// Response metadata reported by OpenRouter during a single SSE or unary decode pass,
  /// including attempts whose output later fails client-side schema or tool-argument validation.
  ///
  /// Failed and cancelled attempts are excluded from observation.
  public struct ResponseMetadata: Sendable, Hashable, Codable {
    /// Billed cost reported by OpenRouter (`usage.cost`, in USD/credits), if present.
    public var billedCost: Double?
    /// Actual upstream provider that served the response (`provider` or selected
    /// `openrouter_metadata` endpoint), if present.
    public var provider: String?
    /// Actual served model identifier reported by OpenRouter (`model` or `response.model`), if present.
    public var servedModelID: String?

    /// Creates an OpenRouter response metadata snapshot.
    public init(
      billedCost: Double? = nil,
      provider: String? = nil,
      servedModelID: String? = nil,
    ) {
      self.billedCost = billedCost
      self.provider = provider
      self.servedModelID = servedModelID
    }

    /// Whether all metadata fields are `nil`.
    public var isEmpty: Bool {
      billedCost == nil && provider == nil && servedModelID == nil
    }
  }

  /// Optional observer invoked by OpenRouter-configured models when an inference attempt reports
  /// response metadata (even if downstream client-side validation throws `GeneratedContent.ParsingError`).
  public typealias ResponseMetadataObserver = @Sendable (ResponseMetadata) -> Void
}
