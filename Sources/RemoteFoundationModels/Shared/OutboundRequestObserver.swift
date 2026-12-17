public import Foundation

/// Sanitized snapshot of an outbound HTTP request delivered to ``OutboundRequestObserver``.
///
/// Standard sensitive headers (`Authorization`, `Proxy-Authorization`, `x-goog-api-key`, `x-api-key`,
/// `api-key`, `x-auth-token`, `Cookie`) and any custom headers supplied through ``RemoteAuthentication``
/// (recorded in ``HTTPRequest/sensitiveHeaderNames``) are stripped from ``headers`` before
/// observation. Non-standard headers in `extraHeaders`, along with ``url`` and ``bodyData``, remain
/// intact for request inspection—always supply custom credentials via ``RemoteAuthentication`` rather
/// than `extraHeaders`.
public struct OutboundRequestSnapshot: Sendable, Equatable {
  /// Destination URL of the outbound request.
  public var url: URL
  /// HTTP method verb for the outbound request.
  public var method: String
  /// Sanitized HTTP headers with standard sensitive headers and ``RemoteAuthentication`` credentials removed.
  public var headers: [String: String]
  /// Whether the serialized request payload contains encoded image attachments.
  public var hasImageAttachments: Bool
  /// Whether the serialized request payload contains inline PDF attachments.
  public var hasPDFAttachments: Bool
  /// Raw serialized request body bytes, if any.
  public var bodyData: Data?

  /// Creates a sanitized outbound request snapshot.
  public init(
    url: URL,
    method: String,
    headers: [String: String] = [:],
    hasImageAttachments: Bool = false,
    hasPDFAttachments: Bool = false,
    bodyData: Data? = nil,
  ) {
    self.url = url
    self.method = method
    self.headers = headers
    self.hasImageAttachments = hasImageAttachments
    self.hasPDFAttachments = hasPDFAttachments
    self.bodyData = bodyData
  }

  /// Standard authentication and session header names always stripped before observation.
  static let standardSensitiveHeaderNames: Set<String> = [
    "authorization",
    "proxy-authorization",
    "x-goog-api-key",
    "x-api-key",
    "api-key",
    "x-auth-token",
    "cookie",
  ]

  static func sanitized(
    from request: HTTPRequest,
    hasImageAttachments: Bool = false,
    hasPDFAttachments: Bool = false,
  ) -> OutboundRequestSnapshot {
    let blocked = standardSensitiveHeaderNames.union(request.sensitiveHeaderNames.map { $0.lowercased() })
    var sanitizedHeaders: [String: String] = [:]
    sanitizedHeaders.reserveCapacity(request.headers.count)
    for (name, value) in request.headers where !blocked.contains(name.lowercased()) {
      sanitizedHeaders[name] = value
    }
    return OutboundRequestSnapshot(
      url: request.url,
      method: request.method,
      headers: sanitizedHeaders,
      hasImageAttachments: hasImageAttachments,
      hasPDFAttachments: hasPDFAttachments,
      bodyData: request.body,
    )
  }
}

/// Optional sanitized callback notified immediately before an outbound remote request is dispatched.
public typealias OutboundRequestObserver = @Sendable (OutboundRequestSnapshot) -> Void
