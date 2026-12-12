public import Foundation

/// Sanitized snapshot of an outbound HTTP request delivered to `OutboundRequestObserver`.
/// All authentication headers are unconditionally stripped prior to observation.
public struct OutboundRequestSnapshot: Sendable, Equatable {
    public var url: URL
    public var method: String
    public var headers: [String: String]
    public var hasImageAttachments: Bool
    public var bodyData: Data?

    public init(
        url: URL,
        method: String,
        headers: [String: String] = [:],
        hasImageAttachments: Bool = false,
        bodyData: Data? = nil
    ) {
        self.url = url
        self.method = method
        self.headers = headers
        self.hasImageAttachments = hasImageAttachments
        self.bodyData = bodyData
    }

    /// Standard authentication and session header names always stripped before observation.
    package static let standardSensitiveHeaderNames: Set<String> = [
        "authorization",
        "proxy-authorization",
        "x-goog-api-key",
        "x-api-key",
        "api-key",
        "x-auth-token",
        "cookie",
    ]

    package static func sanitized(
        from request: HTTPRequest,
        hasImageAttachments: Bool = false
    ) -> OutboundRequestSnapshot {
        let blocked = standardSensitiveHeaderNames.union(request.sensitiveHeaderNames)
        var sanitizedHeaders: [String: String] = [:]
        sanitizedHeaders.reserveCapacity(request.headers.count)
        for (name, value) in request.headers {
            if !blocked.contains(name.lowercased()) {
                sanitizedHeaders[name] = value
            }
        }
        return OutboundRequestSnapshot(
            url: request.url,
            method: request.method,
            headers: sanitizedHeaders,
            hasImageAttachments: hasImageAttachments,
            bodyData: request.body
        )
    }
}

/// Optional sanitized callback notified immediately before an outbound remote request is dispatched.
public typealias OutboundRequestObserver = @Sendable (OutboundRequestSnapshot) -> Void
