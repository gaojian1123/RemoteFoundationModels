public import Foundation
import Synchronization

/// Production `HTTPTransport` backed by timeout-bucketed `.ephemeral` `URLSession` pools.
///
/// Guarantees:
/// - Pure byte-level HTTP transport adapter; frame-level SSE parsing and `sseIdleTimeout`
///   watchdogs are enforced above this layer by `RemoteHTTPClient`.
/// - Zero disk caching, cookies, or shared credential storage (`URLSessionConfiguration.ephemeral`, `urlCache = nil`).
/// - Same-origin 30x redirects restore stripped authentication and custom headers.
/// - Cross-origin redirects are refused with `RemoteModelError.redirectRefused`.
/// - Bounded error-body reads immediately cancel `bytes.task`.
/// - Strict `CancellationError` propagation on task cancellation.
public final class URLSessionHTTPTransport: HTTPTransport, Sendable {
  private struct TimeoutBucket: Hashable, Sendable {
    let requestSeconds: Int
    let resourceSeconds: Int
  }

  private struct RefusedRedirect: Sendable {
    let originalURL: URL
    let redirectedURL: URL
    let statusCode: Int
  }

  private struct HTTPOrigin: Equatable, Sendable {
    let scheme: String
    let host: String
    let port: Int

    init?(url: URL) {
      guard let scheme = url.scheme?.lowercased(),
        let host = url.host?.lowercased(),
        !scheme.isEmpty,
        !host.isEmpty
      else {
        return nil
      }
      let effectivePort: Int
      if let explicitPort = url.port {
        effectivePort = explicitPort
      } else if scheme == "https" {
        effectivePort = 443
      } else if scheme == "http" {
        effectivePort = 80
      } else {
        return nil
      }
      self.scheme = scheme
      self.host = host
      self.port = effectivePort
    }
  }

  /// Per-request `URLSessionTaskDelegate` enforcing same-origin redirects and restoring headers.
  ///
  /// Uses the synchronous completion-handler delegate form to avoid async ObjC delegate thunks
  /// under Swift 6 `NonisolatedNonsendingByDefault`.
  private final class SameOriginRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private static let maxRedirects = 10
    private static let hopByHopHeaders: Set<String> = [
      "host",
      "content-length",
      "transfer-encoding",
      "connection",
      "keep-alive",
      "upgrade",
    ]

    private let originalURL: URL
    private let originalOrigin: HTTPOrigin?
    private let originalHeaders: [String: String]
    private let originalBody: Data?

    private struct State: Sendable {
      var redirectCount = 0
      var refused: RefusedRedirect?
    }

    private let state = Mutex<State>(State())

    init(request: HTTPRequest) {
      self.originalURL = request.url
      self.originalOrigin = HTTPOrigin(url: request.url)
      self.originalHeaders = request.headers
      self.originalBody = request.body
    }

    var refusedRedirect: RefusedRedirect? {
      state.withLock { $0.refused }
    }

    nonisolated func urlSession(
      _ session: URLSession,
      task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest,
      completionHandler: @escaping (URLRequest?) -> Void,
    ) {
      guard let targetURL = request.url else {
        completionHandler(nil)
        return
      }

      let targetOrigin = HTTPOrigin(url: targetURL)
      guard let originalOrigin, let targetOrigin, originalOrigin == targetOrigin else {
        state.withLock { state in
          state.refused = RefusedRedirect(
            originalURL: originalURL,
            redirectedURL: targetURL,
            statusCode: response.statusCode,
          )
        }
        completionHandler(nil)
        return
      }

      let exceeded = state.withLock { state -> Bool in
        state.redirectCount += 1
        return state.redirectCount > Self.maxRedirects
      }
      if exceeded {
        completionHandler(nil)
        return
      }

      var adjusted = request
      let newMethod = adjusted.httpMethod?.uppercased() ?? "GET"
      let switchedToBodyless = newMethod == "GET" || newMethod == "HEAD"

      for (name, value) in originalHeaders {
        let lower = name.lowercased()
        if Self.hopByHopHeaders.contains(lower) {
          continue
        }
        if switchedToBodyless && lower == "content-type" {
          continue
        }
        adjusted.setValue(value, forHTTPHeaderField: name)
      }

      if (response.statusCode == 307 || response.statusCode == 308),
        adjusted.httpBody == nil,
        let originalBody
      {
        adjusted.httpBody = originalBody
      }

      completionHandler(adjusted)
    }
  }

  private final class StreamController: Sendable {
    private struct State: Sendable {
      var isFinished = false
      var readerTask: Task<Void, Never>?
    }

    private let state = Mutex<State>(State())
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation
    private let cancelURLTask: @Sendable () -> Void

    init(
      continuation: AsyncThrowingStream<Data, any Error>.Continuation,
      cancelURLTask: @escaping @Sendable () -> Void,
    ) {
      self.continuation = continuation
      self.cancelURLTask = cancelURLTask
    }

    func setReaderTask(_ reader: Task<Void, Never>) {
      let alreadyFinished = state.withLock { state -> Bool in
        if state.isFinished { return true }
        state.readerTask = reader
        return false
      }
      if alreadyFinished {
        reader.cancel()
      }
    }

    func yield(_ data: Data) {
      let active = state.withLock { !$0.isFinished }
      if active {
        continuation.yield(data)
      }
    }

    func finishNormally() {
      let shouldFinish = state.withLock { state -> Bool in
        guard !state.isFinished else { return false }
        state.isFinished = true
        state.readerTask = nil
        return true
      }
      if shouldFinish {
        continuation.finish()
      }
    }

    func finishWithError(_ error: any Error) {
      let reader = state.withLock { state -> Task<Void, Never>?? in
        guard !state.isFinished else { return nil }
        state.isFinished = true
        let task = state.readerTask
        state.readerTask = nil
        return .some(task)
      }
      guard let reader else { return }
      continuation.finish(throwing: error)
      reader?.cancel()
      cancelURLTask()
    }

    func cancelAll() {
      let outcome = state.withLock { state -> (shouldFinish: Bool, reader: Task<Void, Never>?) in
        let shouldFinish = !state.isFinished
        state.isFinished = true
        let reader = state.readerTask
        state.readerTask = nil
        return (shouldFinish, reader)
      }
      if outcome.shouldFinish {
        continuation.finish(throwing: CancellationError())
      }
      outcome.reader?.cancel()
      cancelURLTask()
    }
  }

  /// Shared singleton transport backed by ephemeral `URLSession` pools.
  public static let shared = URLSessionHTTPTransport()

  /// Maximum error response body size in bytes read before canceling the transfer.
  public let maxErrorBodyBytes: Int
  private let sessions = Mutex<[TimeoutBucket: URLSession]>([:])

  /// Creates an ephemeral `URLSession`-backed HTTP transport.
  public init(maxErrorBodyBytes: Int = 65_536) {
    self.maxErrorBodyBytes = max(1, maxErrorBodyBytes)
  }

  deinit {
    invalidateAndCancel()
  }

  /// Invalidates and cancels all pooled `URLSession` instances held by this transport.
  public func invalidateAndCancel() {
    let activeSessions = sessions.withLock { map -> [URLSession] in
      let values = Array(map.values)
      map.removeAll()
      return values
    }
    for session in activeSessions {
      session.invalidateAndCancel()
    }
  }

  /// Executes an HTTP request and buffers the response body (bounded on error statuses).
  public func data(for request: HTTPRequest) async throws -> HTTPResponse {
    try Task.checkCancellation()
    let session = session(for: request.timeout)
    let urlRequest = buildURLRequest(from: request)
    let delegate = SameOriginRedirectDelegate(request: request)

    let asyncBytes: URLSession.AsyncBytes
    let urlResponse: URLResponse
    do {
      (asyncBytes, urlResponse) = try await session.bytes(for: urlRequest, delegate: delegate)
    } catch {
      if let refused = delegate.refusedRedirect {
        throw RemoteModelError.redirectRefused(
          originalURL: refused.originalURL,
          redirectedURL: refused.redirectedURL,
          statusCode: refused.statusCode,
        )
      }
      throw normalizeCancellation(error)
    }

    if let refused = delegate.refusedRedirect {
      asyncBytes.task.cancel()
      throw RemoteModelError.redirectRefused(
        originalURL: refused.originalURL,
        redirectedURL: refused.redirectedURL,
        statusCode: refused.statusCode,
      )
    }

    guard let httpResponse = urlResponse as? HTTPURLResponse else {
      asyncBytes.task.cancel()
      throw RemoteModelError.networkUnavailable(message: "Received non-HTTP response.")
    }

    let headers = extractHeaders(from: httpResponse)
    let isErrorStatus = httpResponse.statusCode >= 400
    let limit = isErrorStatus ? maxErrorBodyBytes : Int.max

    var body = Data()
    do {
      for try await byte in asyncBytes {
        if Task.isCancelled {
          asyncBytes.task.cancel()
          throw CancellationError()
        }
        body.append(byte)
        if body.count >= limit {
          asyncBytes.task.cancel()
          break
        }
      }
    } catch {
      asyncBytes.task.cancel()
      throw normalizeCancellation(error)
    }

    try Task.checkCancellation()
    return HTTPResponse(
      statusCode: httpResponse.statusCode,
      headers: headers,
      body: body,
      finalURL: httpResponse.url ?? request.url,
    )
  }

  /// Executes an HTTP request and returns a raw byte-chunk `HTTPStreamResponse`.
  ///
  /// Frame-level SSE parsing and `request.sseIdleTimeout` enforcement are handled by
  /// `RemoteHTTPClient`, not by this byte transport.
  public func stream(for request: HTTPRequest) async throws -> HTTPStreamResponse {
    try Task.checkCancellation()
    let session = session(for: request.timeout)
    let urlRequest = buildURLRequest(from: request)
    let delegate = SameOriginRedirectDelegate(request: request)

    let asyncBytes: URLSession.AsyncBytes
    let urlResponse: URLResponse
    do {
      (asyncBytes, urlResponse) = try await session.bytes(for: urlRequest, delegate: delegate)
    } catch {
      if let refused = delegate.refusedRedirect {
        throw RemoteModelError.redirectRefused(
          originalURL: refused.originalURL,
          redirectedURL: refused.redirectedURL,
          statusCode: refused.statusCode,
        )
      }
      throw normalizeCancellation(error)
    }

    if let refused = delegate.refusedRedirect {
      asyncBytes.task.cancel()
      throw RemoteModelError.redirectRefused(
        originalURL: refused.originalURL,
        redirectedURL: refused.redirectedURL,
        statusCode: refused.statusCode,
      )
    }

    guard let httpResponse = urlResponse as? HTTPURLResponse else {
      asyncBytes.task.cancel()
      throw RemoteModelError.networkUnavailable(message: "Received non-HTTP response.")
    }

    let headers = extractHeaders(from: httpResponse)
    let taskBox = asyncBytes.task

    let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
    let controller = StreamController(
      continuation: continuation,
      cancelURLTask: { taskBox.cancel() },
    )
    continuation.onTermination = { _ in
      controller.cancelAll()
    }

    let readerTask = Task {
      var buffer: [UInt8] = []
      buffer.reserveCapacity(4096)

      func flushBuffer() {
        guard !buffer.isEmpty else { return }
        let chunk = Data(buffer)
        buffer.removeAll(keepingCapacity: true)
        controller.yield(chunk)
      }

      do {
        for try await byte in asyncBytes {
          if Task.isCancelled {
            taskBox.cancel()
            controller.finishWithError(CancellationError())
            return
          }
          buffer.append(byte)
          if byte == 0x0A || buffer.count >= 4096 {
            flushBuffer()
          }
        }
        flushBuffer()
        if Task.isCancelled {
          controller.finishWithError(CancellationError())
        } else {
          controller.finishNormally()
        }
      } catch {
        if Task.isCancelled || error is CancellationError {
          controller.finishWithError(CancellationError())
        } else if let urlError = error as? URLError, urlError.code == .cancelled {
          controller.finishWithError(CancellationError())
        } else {
          controller.finishWithError(error)
        }
      }
    }

    controller.setReaderTask(readerTask)

    return HTTPStreamResponse(
      statusCode: httpResponse.statusCode,
      headers: headers,
      finalURL: httpResponse.url ?? request.url,
      chunks: stream,
      onCancel: {
        controller.cancelAll()
        taskBox.cancel()
      },
    )
  }

  // MARK: - Session Pooling & Request Construction

  private func session(for timeout: Duration) -> URLSession {
    let bucket = timeoutBucket(for: timeout)
    return sessions.withLock { pool in
      if let existing = pool[bucket] {
        return existing
      }
      let configuration = URLSessionConfiguration.ephemeral
      configuration.urlCache = nil
      configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
      configuration.httpCookieStorage = nil
      configuration.httpShouldSetCookies = false
      configuration.urlCredentialStorage = nil
      configuration.waitsForConnectivity = false
      configuration.timeoutIntervalForRequest = TimeInterval(bucket.requestSeconds)
      configuration.timeoutIntervalForResource = TimeInterval(bucket.resourceSeconds)

      let created = URLSession(configuration: configuration)
      pool[bucket] = created
      return created
    }
  }

  private func timeoutBucket(for timeout: Duration) -> TimeoutBucket {
    let rawSeconds = max(1, Int(ceil(timeout.secondsDouble)))
    let bucketedRequest: Int
    if rawSeconds <= 30 {
      bucketedRequest = rawSeconds
    } else if rawSeconds <= 120 {
      bucketedRequest = ((rawSeconds + 14) / 15) * 15
    } else {
      bucketedRequest = ((rawSeconds + 59) / 60) * 60
    }
    let resourceSeconds = max(bucketedRequest * 4, 300)
    return TimeoutBucket(requestSeconds: bucketedRequest, resourceSeconds: resourceSeconds)
  }

  private func buildURLRequest(from request: HTTPRequest) -> URLRequest {
    var urlRequest = URLRequest(url: request.url)
    urlRequest.httpMethod = request.method
    urlRequest.httpBody = request.body
    urlRequest.timeoutInterval = max(1, request.timeout.secondsDouble)
    urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
    for (name, value) in request.headers {
      urlRequest.setValue(value, forHTTPHeaderField: name)
    }
    return urlRequest
  }

  private func extractHeaders(from response: HTTPURLResponse) -> HTTPHeaders {
    var entries: [HTTPHeaders.Entry] = []
    entries.reserveCapacity(response.allHeaderFields.count)
    for (rawKey, rawValue) in response.allHeaderFields {
      let name = String(describing: rawKey)
      let value = String(describing: rawValue)
      entries.append(HTTPHeaders.Entry(name: name, value: value))
    }
    return HTTPHeaders(entries: entries)
  }

  private func normalizeCancellation(_ error: any Error) -> any Error {
    if error is CancellationError {
      return CancellationError()
    }
    if Task.isCancelled, let urlError = error as? URLError, urlError.code == .cancelled {
      return CancellationError()
    }
    return error
  }
}
