public import Foundation

/// Case-insensitive HTTP header collection preserving original casing and multi-value headers.
public struct HTTPHeaders: Sendable, Equatable, Hashable {
  /// A single HTTP header name/value pair.
  public struct Entry: Sendable, Equatable, Hashable {
    /// Original header field name.
    public var name: String
    /// Header field value.
    public var value: String

    /// Creates a header entry with the given name and value.
    public init(name: String, value: String) {
      self.name = name
      self.value = value
    }
  }

  /// Ordered list of raw header entries.
  public var entries: [Entry]

  /// Creates an `HTTPHeaders` collection from a dictionary, sorted case-insensitively by name.
  public init(_ dictionary: [String: String] = [:]) {
    self.entries =
      dictionary
      .sorted { $0.key.lowercased() < $1.key.lowercased() }
      .map { Entry(name: $0.key, value: $0.value) }
  }

  /// Creates an `HTTPHeaders` collection from ordered `(name, value)` tuples.
  public init(pairs: [(String, String)]) {
    self.entries = pairs.map { Entry(name: $0.0, value: $0.1) }
  }

  /// Creates an `HTTPHeaders` collection from pre-built header entries.
  public init(entries: [Entry]) {
    self.entries = entries
  }

  /// Case-insensitive lookup returning the first matching header value.
  public subscript(name: String) -> String? {
    let needle = name.lowercased()
    return entries.first(where: { $0.name.lowercased() == needle })?.value
  }

  /// Case-insensitive lookup returning all matching header values in order.
  public func allValues(for name: String) -> [String] {
    let needle = name.lowercased()
    return entries.compactMap { entry in
      entry.name.lowercased() == needle ? entry.value : nil
    }
  }

  /// Dictionary representation mapping each header name to its last value in `entries`.
  public var dictionary: [String: String] {
    var result: [String: String] = [:]
    for entry in entries {
      result[entry.name] = entry.value
    }
    return result
  }
}

/// Outbound HTTP request descriptor used by `HTTPTransport`.
public struct HTTPRequest: Sendable, Hashable {
  /// HTTP method verb (for example `"GET"` or `"POST"`).
  public var method: String
  /// Destination request URL.
  public var url: URL
  /// Outbound HTTP request headers.
  public var headers: [String: String]
  /// Optional request payload body.
  public var body: Data?
  /// Per-request HTTP timeout duration (clamped to `>= .zero`;
  /// ``URLSessionHTTPTransport`` buckets timeouts to at least `1` second).
  public var timeout: Duration {
    didSet { timeout = max(.zero, timeout) }
  }
  /// Lowercased header names holding credentials that must be restored on same-origin redirects
  /// and stripped before outbound request observation.
  public var sensitiveHeaderNames: Set<String> {
    didSet {
      sensitiveHeaderNames = Set(sensitiveHeaderNames.map { $0.lowercased() })
    }
  }

  /// Creates an outbound HTTP request descriptor.
  public init(
    method: String = "GET",
    url: URL,
    headers: [String: String] = [:],
    body: Data? = nil,
    timeout: Duration = .seconds(60),
    sensitiveHeaderNames: Set<String> = [],
  ) {
    self.method = method
    self.url = url
    self.headers = headers
    self.body = body
    self.timeout = max(.zero, timeout)
    self.sensitiveHeaderNames = Set(sensitiveHeaderNames.map { $0.lowercased() })
  }
}

/// Buffered unary HTTP response.
public struct HTTPResponse: Sendable, Hashable {
  /// HTTP status code returned by the server.
  public var statusCode: Int
  /// Response HTTP headers.
  public var headers: HTTPHeaders
  /// Complete response payload bytes.
  public var body: Data
  /// Final URL after any allowed redirects, if available.
  public var finalURL: URL?

  /// Creates a buffered HTTP response.
  public init(
    statusCode: Int,
    headers: HTTPHeaders = HTTPHeaders(),
    body: Data = Data(),
    finalURL: URL? = nil,
  ) {
    self.statusCode = statusCode
    self.headers = headers
    self.body = body
    self.finalURL = finalURL
  }
}

/// Streaming HTTP response with explicit cancellation support for bounded error reads.
public struct HTTPStreamResponse: Sendable {
  /// HTTP status code returned by the server.
  public var statusCode: Int
  /// Response HTTP headers.
  public var headers: HTTPHeaders
  /// Final URL after any allowed redirects, if available.
  public var finalURL: URL?
  /// Asynchronous byte-chunk stream for the response body.
  public var chunks: AsyncThrowingStream<Data, any Error>
  private let cancelHandler: @Sendable () -> Void

  /// Creates a streaming HTTP response with an optional cancellation callback.
  public init(
    statusCode: Int,
    headers: HTTPHeaders = HTTPHeaders(),
    finalURL: URL? = nil,
    chunks: AsyncThrowingStream<Data, any Error>,
    onCancel: @escaping @Sendable () -> Void = {},
  ) {
    self.statusCode = statusCode
    self.headers = headers
    self.finalURL = finalURL
    self.chunks = chunks
    self.cancelHandler = onCancel
  }

  /// Cancels the underlying network transfer and stops reading additional response bytes.
  public func cancel() {
    cancelHandler()
  }

  /// Reads at most `maxBytes` from `chunks` and immediately invokes `cancel()` to stop
  /// downloading remaining response body bytes such as large HTML error pages.
  public func collectBoundedBody(maxBytes: Int = 65_536) async throws -> Data {
    let limit = max(0, maxBytes)
    defer { cancel() }
    guard limit > 0 else { return Data() }

    var collected = Data()
    collected.reserveCapacity(min(limit, 8192))

    for try await chunk in chunks {
      try Task.checkCancellation()
      let remaining = limit - collected.count
      if chunk.count >= remaining {
        collected.append(chunk.prefix(remaining))
        break
      } else {
        collected.append(chunk)
      }
    }
    return collected
  }
}

/// Concurrency-safe HTTP transport abstraction used by all remote models and ``ModelDiscoveryClient``.
///
/// Defaults to ``URLSessionHTTPTransport/shared``; conform to this protocol to integrate a custom
/// networking stack or inject deterministic stub transports in tests.
public protocol HTTPTransport: Sendable {
  /// Maximum response body size in bytes read for non-2xx responses (default: `65_536`).
  var maxErrorBodyBytes: Int { get }
  /// Executes an HTTP request and buffers the full response body.
  func data(for request: HTTPRequest) async throws -> HTTPResponse
  /// Executes an HTTP request and returns a streaming response body.
  func stream(for request: HTTPRequest) async throws -> HTTPStreamResponse
}

extension HTTPTransport {
  /// Default non-2xx response body read cap (`65_536` bytes).
  public var maxErrorBodyBytes: Int {
    65_536
  }
}
