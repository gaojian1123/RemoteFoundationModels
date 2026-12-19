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

/// Credential strategy for a ``RemoteEndpoint``, kept out of executor configurations.
///
/// All authentication headers are marked sensitive. Blank credentials and conflicting
/// values for case-insensitively identical names throw ``RemoteModelError/missingCredentials(message:)``.
public struct RemoteAuthentication: Sendable {
  private enum Storage: Sendable {
    case none
    case apiKey(@Sendable () async throws -> String)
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

  /// One or more custom credentials, such as `.headers(["api-key": key])`.
  public static func headers(_ headers: [String: String]) -> RemoteAuthentication {
    .headers { headers }
  }

  /// Lazy async provider of one or more custom authentication headers.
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

    case .headers(let provider):
      let resolved = try await provider()
      guard !resolved.isEmpty,
        resolved.keys.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
      else {
        throw RemoteModelError.missingCredentials(message: "Authentication header name is empty.")
      }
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
        let value = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
          throw RemoteModelError.missingCredentials(message: "Authentication header '\(entry.name)' value is empty.")
        }
        cleaned[entry.name] = value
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
