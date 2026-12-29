import Foundation
import Synchronization

/// Built-in ephemeral transports.
///
/// They disable persistent caches, cookies, and credential
/// storage, restore headers on same-origin redirects, and refuse cross-origin redirects.
public enum HTTPTransports {
  /// A shared transport that callers can borrow but cannot close.
  public static let shared: any HTTPTransport = URLSessionHTTPTransport()

  /// Creates an independent transport and a separate, idempotent shutdown operation.
  ///
  /// Pass `transport` to one or more endpoints. Keep `close` with the owner: calling it
  /// cancels in-flight requests and response streams. Future sends throw `CancellationError`.
  public static func makeDedicated() -> (transport: any HTTPTransport, close: @Sendable () -> Void) {
    let instance = URLSessionHTTPTransport()
    return (instance, { instance.close() })
  }
}

private final class URLSessionHTTPTransport: HTTPTransport {
  private let sessions = Mutex<[Int: URLSession]?>([:])
  private let delegate = TransferDelegate()

  deinit {
    for session in takeSessions() {
      session.finishTasksAndInvalidate()
    }
  }

  func close() {
    let active = takeSessions()
    delegate.close()
    for session in active {
      session.invalidateAndCancel()
    }
  }

  private func takeSessions() -> [URLSession] {
    sessions.withLock { pool in
      defer { pool = nil }
      return pool.map { Array($0.values) } ?? []
    }
  }

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    try Task.checkCancellation()
    var urlRequest = URLRequest(url: request.url)
    urlRequest.httpMethod = request.method
    urlRequest.httpBody = request.body
    urlRequest.timeoutInterval = max(1, request.timeout.secondsDouble)
    urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
    for (name, value) in request.headers {
      urlRequest.setValue(value, forHTTPHeaderField: name)
    }

    // Create the task before releasing the pool lock. A closed pool must never create a
    // session or hand a new task to an already invalidated session.
    let bucket = timeoutBucket(for: request.timeout)
    let task = try sessions.withLock { pool -> URLSessionDataTask in
      guard pool != nil else { throw CancellationError() }
      if let session = pool?[bucket] {
        return session.dataTask(with: urlRequest)
      }
      let configuration = URLSessionConfiguration.ephemeral
      configuration.urlCache = nil
      configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
      configuration.httpCookieStorage = nil
      configuration.httpShouldSetCookies = false
      configuration.urlCredentialStorage = nil
      configuration.waitsForConnectivity = false
      configuration.timeoutIntervalForRequest = TimeInterval(bucket)
      configuration.timeoutIntervalForResource = max(TimeInterval(bucket) * 4, 300)
      let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
      pool?[bucket] = session
      return session.dataTask(with: urlRequest)
    }
    return try await delegate.start(task, request: request)
  }

  private func timeoutBucket(for timeout: Duration) -> Int {
    let seconds = Int(min(max(1, ceil(timeout.secondsDouble)), Double(Int.max / 4)))
    if seconds <= 30 { return seconds }
    let step = seconds <= 120 ? 15 : 60
    return ((seconds + step - 1) / step) * step
  }
}

// The sessions retain this delegate, not the transport that owns the session pool.
private final class TransferDelegate: NSObject, URLSessionDataDelegate, Sendable {
  private typealias Chunks = AsyncThrowingStream<Data, any Error>
  private enum Transfer: Sendable {
    case waiting(HTTPRequest, CheckedContinuation<HTTPResponse, any Error>, redirects: Int)
    case streaming(Chunks.Continuation, remaining: Int)

    func finish(throwing error: (any Error)?) {
      switch self {
      case .waiting(_, let continuation, _):
        continuation.resume(throwing: error ?? RemoteModelError.networkUnavailable(message: "Missing HTTP response."))
      case .streaming(let continuation, _):
        continuation.finish(throwing: error)
      }
    }
  }

  private let transfers = Mutex<[URLSessionTask: Transfer]?>([:])

  func start(_ task: URLSessionDataTask, request: HTTPRequest) async throws -> HTTPResponse {
    try await withTaskCancellationHandler {
      let response = try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<HTTPResponse, any Error>) in
        let registered = transfers.withLock { active in
          guard active != nil, !Task.isCancelled else { return false }
          active?[task] = .waiting(request, continuation, redirects: 0)
          return true
        }
        if registered {
          task.resume()
        } else {
          task.cancel()
          continuation.resume(throwing: CancellationError())
        }
      }
      try response.lifetime.checkCancellation()
      return response
    } onCancel: {
      self.cancel(task)
    }
  }

  private func cancel(_ task: URLSessionTask) {
    let transfer = transfers.withLock { $0?.removeValue(forKey: task) }
    transfer?.finish(throwing: CancellationError())
    task.cancel()
  }

  func close() {
    let pending = transfers.withLock { active in
      defer { active = nil }
      return active
    }
    guard let pending else { return }
    for transfer in pending.values {
      transfer.finish(throwing: CancellationError())
    }
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void,
  ) {
    guard let http = response as? HTTPURLResponse else {
      let transfer = transfers.withLock { $0?.removeValue(forKey: dataTask) }
      transfer?.finish(throwing: RemoteModelError.networkUnavailable(message: "Received non-HTTP response."))
      completionHandler(.cancel)
      return
    }

    let (stream, body) = Chunks.makeStream()
    body.onTermination = { termination in
      if case .cancelled = termination { dataTask.cancel() }
    }
    let limit = (200...299).contains(http.statusCode) ? Int.max : RemoteHTTPClient.maxErrorBodyBytes
    let waiting = transfers.withLock { active -> Transfer? in
      guard case .waiting = active?[dataTask] else { return nil }
      return active?.updateValue(.streaming(body, remaining: limit), forKey: dataTask)
    }
    guard case .waiting(let request, let continuation, _) = waiting else {
      completionHandler(.cancel)
      return
    }
    let headers = HTTPHeaders(
      pairs: http.allHeaderFields.map { (String(describing: $0.key), String(describing: $0.value)) })
    continuation.resume(
      returning: HTTPResponse(
        statusCode: http.statusCode,
        headers: headers,
        finalURL: http.url ?? request.url,
        chunks: stream,
        lifetime: .init(
          isClosed: { self.transfers.withLock { $0 == nil } },
          onCancel: { self.cancel(dataTask) },
        ),
      ))
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let transfer = transfers.withLock { active -> Transfer? in
      guard case .streaming(let body, let remaining) = active?[dataTask] else { return nil }
      if data.count >= remaining {
        active?[dataTask] = nil
      } else if remaining != Int.max {
        active?[dataTask] = .streaming(body, remaining: remaining - data.count)
      }
      return .streaming(body, remaining: remaining)
    }
    guard case .streaming(let body, let remaining) = transfer else { return }
    if data.count >= remaining {
      body.yield(data.prefix(remaining))
      body.finish()
      dataTask.cancel()
    } else {
      body.yield(data)
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    let transfer = transfers.withLock { $0?.removeValue(forKey: task) }
    if let urlError = error as? URLError {
      if urlError.code == .cancelled {
        transfer?.finish(throwing: CancellationError())
      } else {
        transfer?.finish(throwing: EndpointURLResolver.redactedTransportError(urlError))
      }
    } else {
      transfer?.finish(throwing: error)
    }
  }

  private static let hopByHopHeaders: Set<String> = [
    "host", "content-length", "transfer-encoding", "connection", "keep-alive", "upgrade",
  ]

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void,
  ) {
    guard let target = request.url,
      case .waiting(let original, _, _) = transfers.withLock({ $0?[task] })
    else {
      completionHandler(nil)
      return
    }
    guard EndpointURLResolver.isSameOrigin(original.url, target) else {
      let transfer = transfers.withLock { $0?.removeValue(forKey: task) }
      transfer?.finish(
        throwing: RemoteModelError.redactedRedirect(from: original.url, to: target, statusCode: response.statusCode)
      )
      completionHandler(nil)
      return
    }

    let canFollow = transfers.withLock { active in
      guard case .waiting(_, let continuation, let count) = active?[task], count < 10 else { return false }
      active?[task] = .waiting(original, continuation, redirects: count + 1)
      return true
    }
    guard canFollow else {
      completionHandler(nil)
      return
    }

    var adjusted = request
    let method = request.httpMethod?.uppercased() ?? "GET"
    let bodyless = method == "GET" || method == "HEAD"
    for (name, value) in original.headers {
      let lower = name.lowercased()
      if Self.hopByHopHeaders.contains(lower) || (bodyless && lower == "content-type") { continue }
      adjusted.setValue(value, forHTTPHeaderField: name)
    }
    if !bodyless, response.statusCode == 307 || response.statusCode == 308, adjusted.httpBody == nil {
      adjusted.httpBody = original.body
    }
    completionHandler(adjusted)
  }
}
