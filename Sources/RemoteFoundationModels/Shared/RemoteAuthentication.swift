import Foundation

/// Protocol-native authentication header convention used when resolving `.apiKey(_:)` / `.apiKey(provider:)`.
enum ProtocolAuthHeaderStyle: Sendable, Equatable {
  /// `Authorization: Bearer <key>` (OpenAI Chat Completions & Responses).
  case bearer
  /// `x-goog-api-key: <key>` (Google Gemini Interactions & Native Models).
  case googleAPIKey
}

/// Resolved outbound authentication headers paired with the set of lowercased sensitive header names.
struct ResolvedAuthenticationHeaders: Sendable, Equatable {
  var headers: [String: String]
  var sensitiveHeaderNames: Set<String>

  init(headers: [String: String], sensitiveHeaderNames: Set<String>) {
    self.headers = headers
    self.sensitiveHeaderNames = sensitiveHeaderNames
  }

  /// Merges `defaults`, `extraHeaders`, `requiredHeaders`, and resolved authentication headers
  /// case-insensitively.
  ///
  /// Precedence from highest to lowest: resolved authentication headers, `requiredHeaders`,
  /// `extraHeaders`, then `defaults`. Rejects ambiguous differing values for the same
  /// lowercased header name within the same source dictionary.
  func mergedRequestHeaders(
    defaults: [(String, String)] = [],
    extraHeaders: [String: String] = [:],
    requiredHeaders: [(String, String)] = [],
  ) throws -> [String: String] {
    var mergedByLowercased: [String: (name: String, value: String)] = [:]

    for (rawName, value) in defaults {
      let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      mergedByLowercased[trimmed.lowercased()] = (name: trimmed, value: value)
    }

    let normalizedExtra = try Self.normalizeSingleSource(extraHeaders, sourceDescription: "extraHeaders")
    for (lowered, entry) in normalizedExtra {
      mergedByLowercased[lowered] = entry
    }

    for (rawName, value) in requiredHeaders {
      let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      mergedByLowercased[trimmed.lowercased()] = (name: trimmed, value: value)
    }

    let normalizedAuth = try Self.normalizeSingleSource(headers, sourceDescription: "authentication headers")
    for (lowered, entry) in normalizedAuth {
      mergedByLowercased[lowered] = entry
    }

    var result: [String: String] = [:]
    result.reserveCapacity(mergedByLowercased.count)
    for entry in mergedByLowercased.values {
      result[entry.name] = entry.value
    }
    return result
  }

  static func normalizeSingleSource(
    _ source: [String: String],
    sourceDescription: String,
    errorFactory: ((String) -> RemoteModelError)? = nil,
  ) throws -> [String: (name: String, value: String)] {
    var normalized: [String: (name: String, value: String)] = [:]
    for (rawName, rawValue) in source.sorted(by: { $0.key < $1.key }) {
      let trimmedName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmedName.isEmpty else { continue }
      let lowered = trimmedName.lowercased()
      if let existing = normalized[lowered] {
        guard existing.value == rawValue else {
          let message = "Conflicting values in \(sourceDescription) for header '\(trimmedName)'."
          throw errorFactory?(message) ?? RemoteModelError.incompatibleEndpoint(message: message)
        }
        continue
      }
      normalized[lowered] = (name: trimmedName, value: rawValue)
    }
    return normalized
  }
}

/// Lazy credential strategy attached to remote `LanguageModel` instances (never stored inside
/// `Hashable` executor configurations).
///
/// Every header produced by ``apiKey(_:)``, ``apiKey(provider:)``, ``header(name:value:)``,
/// ``header(name:valueProvider:)``, ``headers(_:)``, or ``headers(provider:)`` is automatically
/// marked sensitive so ``OutboundRequestObserver`` strips it from ``OutboundRequestSnapshot/headers``
/// and ``URLSessionHTTPTransport`` enforces redirect credential protection. Empty or whitespace-only
/// API keys (``apiKey(_:)``, ``apiKey(provider:)``), empty or whitespace-only single-header names or
/// values (``header(name:value:)``, ``header(name:valueProvider:)``), and conflicting values for
/// case-insensitively identical header names supplied to ``headers(_:)`` or ``headers(provider:)``
/// throw ``RemoteModelError/missingCredentials(message:)``.
public struct RemoteAuthentication: Sendable {
  private enum Storage: Sendable {
    case none
    case apiKey(@Sendable () async throws -> String)
    case header(name: String, valueProvider: @Sendable () async throws -> String)
    case headers(@Sendable () async throws -> [String: String])
  }

  private let storage: Storage

  private init(storage: Storage) {
    self.storage = storage
  }

  /// No authentication headers (such as local Ollama, vLLM, or LM Studio).
  public static let none: RemoteAuthentication = RemoteAuthentication(storage: .none)

  /// Static API key mapped automatically to the protocol's native authentication header.
  public static func apiKey(_ key: String) -> RemoteAuthentication {
    .apiKey { key }
  }

  /// Lazy async API key provider (such as a Keychain lookup) mapped to the protocol's native header.
  public static func apiKey(
    provider: @escaping @Sendable () async throws -> String
  ) -> RemoteAuthentication {
    RemoteAuthentication(storage: .apiKey(provider))
  }

  /// Static custom single-header authentication (such as Azure `api-key`).
  public static func header(name: String, value: String) -> RemoteAuthentication {
    .header(name: name) { value }
  }

  /// Lazy async custom single-header authentication (such as Azure `api-key`).
  public static func header(
    name: String,
    valueProvider: @escaping @Sendable () async throws -> String,
  ) -> RemoteAuthentication {
    RemoteAuthentication(storage: .header(name: name, valueProvider: valueProvider))
  }

  /// Static custom multi-header authentication for proxy gateways.
  public static func headers(_ headers: [String: String]) -> RemoteAuthentication {
    .headers { headers }
  }

  /// Lazy async custom multi-header authentication provider for proxy gateways.
  public static func headers(
    provider: @escaping @Sendable () async throws -> [String: String]
  ) -> RemoteAuthentication {
    RemoteAuthentication(storage: .headers(provider))
  }

  func resolvedHeaders(style: ProtocolAuthHeaderStyle) async throws -> ResolvedAuthenticationHeaders {
    switch storage {
    case .none:
      return ResolvedAuthenticationHeaders(headers: [:], sensitiveHeaderNames: [])

    case .apiKey(let provider):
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

    case .headers(let provider):
      let resolved = try await provider()
      let normalized = try ResolvedAuthenticationHeaders.normalizeSingleSource(
        resolved,
        sourceDescription: "authentication headers",
        errorFactory: { .missingCredentials(message: $0) },
      )
      var cleaned: [String: String] = [:]
      cleaned.reserveCapacity(normalized.count)
      var sensitive: Set<String> = []
      sensitive.reserveCapacity(normalized.count)
      for (lowered, entry) in normalized {
        cleaned[entry.name] = entry.value
        sensitive.insert(lowered)
      }
      return ResolvedAuthenticationHeaders(
        headers: cleaned,
        sensitiveHeaderNames: sensitive,
      )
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
    }
  }
}
