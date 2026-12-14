public import Foundation

/// Sanitized snapshot of an outbound HTTP request delivered to `OutboundRequestObserver`.
///
/// All authentication headers are unconditionally stripped prior to observation.
public struct OutboundRequestSnapshot: Sendable, Equatable {
  /// Destination URL of the outbound request.
  public var url: URL
  /// HTTP method verb for the outbound request.
  public var method: String
  /// Sanitized HTTP headers with all authentication and session credentials removed.
  public var headers: [String: String]
  /// Whether the serialized request payload contains encoded image attachments.
  public var hasImageAttachments: Bool
  /// Whether the payload includes inline PDFs, independently of image attachments.
  public var hasPDFAttachments: Bool
  /// Raw request body bytes, including potentially sensitive inline documents.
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
