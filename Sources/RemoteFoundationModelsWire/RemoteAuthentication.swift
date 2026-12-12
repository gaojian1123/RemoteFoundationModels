import Foundation

/// Protocol-native authentication header convention used when resolving `.apiKey` / `.apiKeyProvider`.
package enum ProtocolAuthHeaderStyle: Sendable, Equatable {
    /// `Authorization: Bearer <key>` (OpenAI Chat Completions & Responses).
    case bearer
    /// `x-goog-api-key: <key>` (Google Gemini Interactions & Native Models).
    case googleAPIKey
}

/// Resolved outbound authentication headers paired with the set of lowercased sensitive header names.
package struct ResolvedAuthenticationHeaders: Sendable, Equatable {
    package var headers: [String: String]
    package var sensitiveHeaderNames: Set<String>

    package init(headers: [String: String], sensitiveHeaderNames: Set<String>) {
        self.headers = headers
        self.sensitiveHeaderNames = sensitiveHeaderNames
    }
}

/// Lazy credential provider attached to remote `LanguageModel` instances (never stored inside
/// `Hashable` executor configurations).
public enum RemoteAuthentication: Sendable {
    /// Static API key mapped automatically to the protocol's native authentication header.
    case apiKey(String)
    /// Lazy async API key provider (e.g. Keychain lookup) mapped to the protocol's native header.
    case apiKeyProvider(@Sendable () async throws -> String)
    /// Custom single authentication header (e.g. Azure `api-key`).
    case header(name: String, valueProvider: @Sendable () async throws -> String)
    /// Custom multi-header authentication provider for proxy gateways.
    case headersProvider(@Sendable () async throws -> [String: String])
    /// No authentication headers (e.g. local Ollama / vLLM / LM Studio).
    case none

    package func resolvedHeaders(style: ProtocolAuthHeaderStyle) async throws -> ResolvedAuthenticationHeaders {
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
                sensitiveHeaderNames: [trimmedName.lowercased()]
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
                sensitiveHeaderNames: sensitive
            )

        case .none:
            return ResolvedAuthenticationHeaders(headers: [:], sensitiveHeaderNames: [])
        }
    }

    private static func makeAPIKeyHeaders(
        _ rawKey: String,
        style: ProtocolAuthHeaderStyle
    ) throws -> ResolvedAuthenticationHeaders {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw RemoteModelError.missingCredentials(message: "API key is empty.")
        }
        switch style {
        case .bearer:
            return ResolvedAuthenticationHeaders(
                headers: ["Authorization": "Bearer \(key)"],
                sensitiveHeaderNames: ["authorization"]
            )
        case .googleAPIKey:
            return ResolvedAuthenticationHeaders(
                headers: ["x-goog-api-key": key],
                sensitiveHeaderNames: ["x-goog-api-key"]
            )
        }
    }
}
