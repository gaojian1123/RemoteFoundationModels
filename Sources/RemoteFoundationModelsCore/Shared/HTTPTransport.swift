public import Foundation
import Synchronization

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
  /// Per-request timeout, clamped to zero or greater (at least one second for built-in transports).
  public var timeout: Duration {
    didSet { timeout = max(.zero, timeout) }
  }
  /// Lowercased names of credential headers that must not be forwarded across origins.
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

/// HTTP response whose body is a single stream of byte chunks.
///
/// Consume ``chunks`` once, or call ``cancel()`` when leaving the response unread.
public struct HTTPResponse: Sendable {
  /// HTTP status code returned by the server.
  public var statusCode: Int
  /// Response HTTP headers.
  public var headers: HTTPHeaders
  /// Final URL after any allowed redirects, if available.
  public var finalURL: URL?
  /// Asynchronous byte chunks, including only those read before cancellation.
  public var chunks: AsyncThrowingStream<Data, any Error> {
    get { lifetime.checked(source) }
    set { source = newValue }
  }
  private var source: AsyncThrowingStream<Data, any Error>
  let lifetime: Lifetime

  /// Creates a response.
  ///
  /// The cancellation callback should stop the producer and unblock
  /// pending reads with `CancellationError`, even if called more than once.
  public init(
    statusCode: Int,
    headers: HTTPHeaders = HTTPHeaders(),
    finalURL: URL? = nil,
    chunks: AsyncThrowingStream<Data, any Error>,
    onCancel: @escaping @Sendable () -> Void = {},
  ) {
    self.init(
      statusCode: statusCode,
      headers: headers,
      finalURL: finalURL,
      chunks: chunks,
      lifetime: Lifetime(onCancel: onCancel),
    )
  }

  init(
    statusCode: Int,
    headers: HTTPHeaders,
    finalURL: URL?,
    chunks: AsyncThrowingStream<Data, any Error>,
    lifetime: Lifetime,
  ) {
    self.statusCode = statusCode
    self.headers = headers
    self.finalURL = finalURL
    self.source = chunks
    self.lifetime = lifetime
  }

  /// Cancels the transfer and prevents further reads, including already queued bytes.
  public func cancel() {
    lifetime.stop(cancelled: true)
  }

  // Finishing a producer doesn't discard AsyncThrowingStream's buffer. Both byte and
  // event consumers check the same lifetime, even after the network task has finished.
  final class Lifetime: Sendable {
    private struct State {
      var cancelled = false
      var onCancel: (@Sendable () -> Void)?
    }

    private let state: Mutex<State>
    private let isClosed: @Sendable () -> Bool

    init(isClosed: @escaping @Sendable () -> Bool = { false }, onCancel: @escaping @Sendable () -> Void) {
      self.isClosed = isClosed
      self.state = Mutex(State(onCancel: onCancel))
    }

    // Normal EOF and watchdog teardown stop the producer without masking queued events
    // or replacing the original error with CancellationError.
    func stop(cancelled: Bool = false) {
      let action = state.withLock { state in
        if cancelled { state.cancelled = true }
        defer { state.onCancel = nil }
        return state.onCancel
      }
      action?()
    }

    func checkCancellation() throws {
      if Task.isCancelled || state.withLock({ $0.cancelled }) || isClosed() {
        throw CancellationError()
      }
    }

    func checked<Element: Sendable>(
      _ stream: AsyncThrowingStream<Element, any Error>
    ) -> AsyncThrowingStream<Element, any Error> {
      AsyncThrowingStream(unfolding: { [self] in
        try checkCancellation()
        var iterator = stream.makeAsyncIterator()
        let element = try await iterator.next()
        try checkCancellation()
        return element
      })
    }
  }
}

/// Sends requests for both model discovery and inference.
///
/// A transport handles credentials and unredacted content. Return response headers and
/// chunks even for HTTP error statuses; the caller selects how to consume the body.
public protocol HTTPTransport: Sendable {
  /// Sends a request and returns as soon as the response headers are available.
  func send(_ request: HTTPRequest) async throws -> HTTPResponse
}
