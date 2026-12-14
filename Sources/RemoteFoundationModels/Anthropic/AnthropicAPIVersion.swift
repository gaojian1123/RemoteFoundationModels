/// Messages and model discovery protocol version, independent of the `/v1` URL path.
public enum AnthropicAPIVersion: String, Sendable, Hashable, Codable {
  /// The October 2026 API, which does not accept sampling parameters.
  case v20261021 = "2026-10-21"
  /// The June 2023 API for older gateways.
  case v20230601 = "2023-06-01"

  /// The protocol version used unless explicitly overridden.
  public static let `default`: Self = .v20261021

  func headers(
    extra: [String: String], authentication: ResolvedAuthenticationHeaders, streaming: Bool,
  ) throws -> [String: String] {
    var required = [
      "anthropic-version": rawValue,
      "accept": streaming ? "text/event-stream" : "application/json",
    ]
    if streaming { required["content-type"] = "application/json" }
    return try authentication.merged(extra: extra, required: required)
  }
}
