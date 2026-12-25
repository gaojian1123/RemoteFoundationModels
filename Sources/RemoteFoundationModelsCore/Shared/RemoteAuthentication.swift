package import Foundation

/// Protocol-native authentication header convention used when resolving `.apiKey(_:)` / `.apiKey(provider:)`.
package enum ProtocolAuthHeaderStyle: Sendable, Equatable {
  /// `Authorization: Bearer <key>` (OpenAI Chat Completions & Responses).
  case bearer
  /// `x-goog-api-key: <key>` (Google Gemini Interactions & Native Models).
  case googleAPIKey
  /// `api-key: <key>` (Azure OpenAI).
  case azureAPIKey
}

/// Keeps the final headers and their sensitive names together for one lookup or inference turn.
package struct PreparedRequestHeaders: Sendable {
  package enum Purpose: Sendable {
    case modelDiscovery
    case inference
  }

  private let fields: [String: String]
  private let sensitiveHeaderNames: Set<String>

  package init(
    for purpose: Purpose,
    authentication: RemoteAuthentication,
    style: ProtocolAuthHeaderStyle,
    extraHeaders: [String: String],
  ) async throws {
    let credentials = try await authentication.resolvedHeaders(style: style, for: purpose)
    var merged = try normalizedHeaders(extraHeaders, sourceDescription: "extraHeaders")

    // Accept is a default; inference requires JSON. Credentials take precedence over both.
    if merged["accept"] == nil {
      merged["accept"] = ("Accept", purpose == .modelDiscovery ? "application/json" : "text/event-stream")
    }
    if purpose == .inference {
      merged["content-type"] = ("Content-Type", "application/json")
    }
    merged.merge(credentials) { _, credential in credential }

    fields = Dictionary(uniqueKeysWithValues: merged.values.map { ($0.name, $0.value) })
    sensitiveHeaderNames = Set(credentials.keys)
  }

  package func makeRequest(method: String, url: URL, body: Data? = nil, timeout: Duration) -> HTTPRequest {
    HTTPRequest(
      method: method, url: url, headers: fields, body: body, timeout: timeout,
      sensitiveHeaderNames: sensitiveHeaderNames,
    )
  }
}

private typealias NormalizedHeaders = [String: (name: String, value: String)]

private func normalizedHeaders(
  _ source: [String: String],
  sourceDescription: String,
  errorFactory: (String) -> RemoteModelError = { .invalidConfiguration(message: $0) },
) throws -> NormalizedHeaders {
  var normalized: NormalizedHeaders = [:]
  for (rawName, rawValue) in source.sorted(by: { $0.key < $1.key }) {
    let trimmedName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty else { continue }
    let lowered = trimmedName.lowercased()
    if let existing = normalized[lowered] {
      guard existing.value == rawValue else {
        throw errorFactory("Conflicting header values in \(sourceDescription).")
      }
      continue
    }
    normalized[lowered] = (name: trimmedName, value: rawValue)
  }
  return normalized
}

/// Credential strategy for a ``RemoteEndpoint``, kept out of executor configurations.
///
/// All authentication headers are marked sensitive. Blank credentials and conflicting
/// values for case-insensitively identical names throw ``RemoteModelError/missingCredentials(message:)``.
/// Discovery propagates credential provider errors. Inference reports missing credentials
/// without quoting the provider error. Cancellation still cancels the operation.
public struct RemoteAuthentication: Sendable {
  private enum Storage: Sendable {
    case none
    case apiKey(@Sendable () async throws -> String)
    case headers(@Sendable () async throws -> [String: String])
  }

  private let storage: Storage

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

  fileprivate func resolvedHeaders(
    style: ProtocolAuthHeaderStyle, for purpose: PreparedRequestHeaders.Purpose,
  ) async throws -> NormalizedHeaders {
    func resolve<Value: Sendable>(_ provider: @Sendable () async throws -> Value) async throws -> Value {
      do {
        return try await provider()
      } catch let error where purpose == .inference {
        if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
          throw CancellationError()
        }
        throw RemoteModelError.missingCredentials(message: "The credential provider failed.")
      }
    }

    switch storage {
    case .none:
      return [:]

    case .apiKey(let provider):
      let key = try await resolve(provider).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !key.isEmpty else {
        throw RemoteModelError.missingCredentials(message: "API key is empty.")
      }
      let field: (name: String, value: String) =
        switch style {
        case .bearer: ("Authorization", "Bearer \(key)")
        case .googleAPIKey: ("x-goog-api-key", key)
        case .azureAPIKey: ("api-key", key)
        }
      return [field.name.lowercased(): field]

    case .headers(let provider):
      let resolved = try await resolve(provider)
      guard !resolved.isEmpty,
        resolved.keys.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
      else {
        throw RemoteModelError.missingCredentials(message: "Authentication header name is empty.")
      }
      let normalized = try normalizedHeaders(
        resolved,
        sourceDescription: "authentication headers",
        errorFactory: { .missingCredentials(message: $0) },
      )
      return try normalized.mapValues { entry in
        let value = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
          throw RemoteModelError.missingCredentials(message: "Authentication header value is empty.")
        }
        return (entry.name, value)
      }
    }
  }
}
