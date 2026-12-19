/// Model metadata advertised by a ``RemoteEndpoint``.
///
/// A missing capability stays `nil`;
/// discovery neither probes the model nor changes a model's declared capabilities.
public struct DiscoveredModel: Sendable, Hashable, Codable {
  /// Provider-assigned model identifier.
  public var id: String
  /// Human-readable display name, if provided by the server.
  public var displayName: String?
  /// Organization or vendor owning the model, if reported.
  public var ownedBy: String?
  /// Maximum input context window in tokens, if reported.
  public var contextWindow: Int?
  /// Maximum generated output length in tokens, if reported.
  public var maxOutputTokens: Int?
  /// Whether the model accepts image/vision inputs, if reported.
  public var supportsVision: Bool?
  /// Whether the model supports tool/function calling, if reported.
  public var supportsToolCalling: Bool?
  /// Whether the model supports structured JSON output, if reported.
  public var supportsStructuredOutput: Bool?
  /// Whether the model exposes reasoning/thinking capabilities, if reported.
  public var supportsReasoning: Bool?

  /// Creates a normalized discovered model descriptor.
  public init(
    id: String,
    displayName: String? = nil,
    ownedBy: String? = nil,
    contextWindow: Int? = nil,
    maxOutputTokens: Int? = nil,
    supportsVision: Bool? = nil,
    supportsToolCalling: Bool? = nil,
    supportsStructuredOutput: Bool? = nil,
    supportsReasoning: Bool? = nil,
  ) {
    self.id = id
    self.displayName = displayName
    self.ownedBy = ownedBy
    self.contextWindow = contextWindow
    self.maxOutputTokens = maxOutputTokens
    self.supportsVision = supportsVision
    self.supportsToolCalling = supportsToolCalling
    self.supportsStructuredOutput = supportsStructuredOutput
    self.supportsReasoning = supportsReasoning
  }
}

/// Standard remote discovery protocol family.
public enum ModelDiscoveryProtocol: Sendable, Hashable, Codable {
  /// OpenAI-compatible `GET .../models` with smart version-segment normalization and lenient envelopes.
  case openAICompatible
  /// Google Gemini native `GET .../{apiVersion}/models?pageSize=1000` with `x-goog-api-key` and `nextPageToken`.
  case geminiNative(apiVersion: GeminiAPIVersion = .v1beta)
}
