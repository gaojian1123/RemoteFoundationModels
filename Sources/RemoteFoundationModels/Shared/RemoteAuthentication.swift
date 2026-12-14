import Foundation

/// Protocol-native authentication header convention used when resolving `.apiKey` / `.apiKeyProvider`.
enum ProtocolAuthHeaderStyle: Sendable, Equatable {
  /// `Authorization: Bearer <key>` (OpenAI Chat Completions & Responses).
  case bearer
  /// `x-goog-api-key: <key>` (Google Gemini Interactions & Native Models).
  case googleAPIKey
  case anthropicAPIKey
}

/// Resolved outbound authentication headers paired with the set of lowercased sensitive header names.
struct ResolvedAuthenticationHeaders: Sendable, Equatable {
  var headers: [String: String]
  var sensitiveHeaderNames: Set<String>

  init(headers: [String: String], sensitiveHeaderNames: Set<String>) {
    self.headers = headers
    self.sensitiveHeaderNames = sensitiveHeaderNames
  }

  /// Protocol fields take precedence over credentials, then extras, independent of casing.
  func merged(extra: [String: String], required: [String: String] = [:]) throws -> [String: String] {
    var result = required
    var reserved = Set(required.keys.map { $0.lowercased() })
    for source in [headers, extra] {
      var names: [String: String] = [:]
      for (name, value) in source {
        let key = name.lowercased()
        guard !reserved.contains(key) else { continue }
        if let previous = names[key] {
          guard result[previous] == value else {
            throw RemoteModelError.incompatibleEndpoint(message: "Ambiguous HTTP header '\(name)'.")
          }
        } else {
          names[key] = name
          result[name] = value
        }
      }
      reserved.formUnion(names.keys)
    }
    return result
  }
}

/// Lazy credential provider attached to remote `LanguageModel` instances (never stored inside
/// `Hashable` executor configurations).
public enum RemoteAuthentication: Sendable {
  /// Static API key mapped automatically to the protocol's native authentication header.
  case apiKey(String)
  /// Lazy async API key provider (such as a Keychain lookup) mapped to the protocol's native header.
  case apiKeyProvider(@Sendable () async throws -> String)
  /// Custom single authentication header (such as Azure `api-key`).
  case header(name: String, valueProvider: @Sendable () async throws -> String)
  /// Custom multi-header authentication provider for proxy gateways.
  case headersProvider(@Sendable () async throws -> [String: String])
  /// No authentication headers (such as local Ollama, vLLM, or LM Studio).
  case none

  func resolvedHeaders(style: ProtocolAuthHeaderStyle) async throws -> ResolvedAuthenticationHeaders {
    switch self {
    case .apiKey(let rawKey):
      return try Self.makeAPIKeyHeaders(rawKey, style: style)

    case .apiKeyProvider(let provider):
      let rawKey = try await provider()
      return try Self.makeAPIKeyHeaders(rawKey, style: style)

    case .header(let name, let valueProvider):
      let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmedName.isEmpty else {
        throw RemoteModelError.missingCredentials(message: "Authentication header name is empty.")
      }
      let rawValue = try await valueProvider()
      let trimmedValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmedValue.isEmpty else {
        throw RemoteModelError.missingCredentials(message: "Authentication header '\(trimmedName)' value is empty.")
      }
      return ResolvedAuthenticationHeaders(
        headers: [trimmedName: trimmedValue],
        sensitiveHeaderNames: [trimmedName.lowercased()],
      )

    case .headersProvider(let provider):
      let resolved = try await provider()
      var cleaned: [String: String] = [:]
      var sensitive: Set<String> = []
      for (rawName, rawValue) in resolved {
        let trimmedName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { continue }
        cleaned[trimmedName] = rawValue
        sensitive.insert(trimmedName.lowercased())
      }
      return ResolvedAuthenticationHeaders(
        headers: cleaned,
        sensitiveHeaderNames: sensitive,
      )

    case .none:
      return ResolvedAuthenticationHeaders(headers: [:], sensitiveHeaderNames: [])
    }
  }

  private static func makeAPIKeyHeaders(
    _ rawKey: String,
    style: ProtocolAuthHeaderStyle,
  ) throws -> ResolvedAuthenticationHeaders {
    let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty else {
      throw RemoteModelError.missingCredentials(message: "API key is empty.")
    }
    switch style {
    case .bearer:
      return ResolvedAuthenticationHeaders(
        headers: ["Authorization": "Bearer \(key)"],
        sensitiveHeaderNames: ["authorization"],
      )
    case .googleAPIKey:
      return ResolvedAuthenticationHeaders(
        headers: ["x-goog-api-key": key],
        sensitiveHeaderNames: ["x-goog-api-key"],
      )
    case .anthropicAPIKey:
      return ResolvedAuthenticationHeaders(headers: ["x-api-key": key], sensitiveHeaderNames: ["x-api-key"])
    }
  }
}
