public import Foundation
import Synchronization

/// Production `HTTPTransport` backed by timeout-bucketed `URLSession` pools.
///
/// Default privacy and security guarantees (configurable via ``Configuration``):
/// - Pure byte-level HTTP transport adapter without protocol-specific SSE framing.
/// - Zero disk caching, cookies, or shared credential storage (`URLSessionConfiguration.ephemeral`, `urlCache = nil`).
/// - Same-origin 30x redirects restore stripped authentication and custom headers.
/// - Cross-origin redirects are refused with ``RemoteModelError/redirectRefused(originalURL:redirectedURL:statusCode:)``.
/// - Bounded error-body reads immediately cancel `bytes.task`.
/// - Strict `CancellationError` propagation on task cancellation.
public final class URLSessionHTTPTransport: HTTPTransport, Sendable {
  /// Closure customizing each newly created timeout-bucketed `URLSessionConfiguration`.
  ///
  /// The configuration arrives pre-populated with hardened `.ephemeral` defaults (`urlCache = nil`,
  /// disabled cookies and credential storage, `waitsForConnectivity = false`) and the bucket's
  /// `timeoutIntervalForRequest` / `timeoutIntervalForResource`. Supply custom authentication
  /// credentials via ``RemoteAuthentication`` rather than `httpAdditionalHeaders` so both
  /// ``OutboundRequestObserver`` and redirect stripping track non-standard credential headers.
  public typealias SessionConfigurator = @Sendable (URLSessionConfiguration) -> Void

  /// Closure handling task-level `URLAuthenticationChallenge` prompts such as TLS certificate
  /// pinning / server trust, mTLS client certificates, or HTTP/proxy authentication.
  public typealias AuthenticationChallengeHandler =
    @Sendable (URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?)

  /// Details about a pending HTTP 3xx redirection passed to ``RedirectPolicy/custom(_:)``.
  public struct RedirectContext: Sendable, Equatable {
    /// Original URL of the initial outbound request.
    public var originalURL: URL
    /// URL of the request hop that received the 3xx response.
    public var currentURL: URL
    /// Target URL proposed by the server's `Location` header.
    public var redirectedURL: URL
    /// HTTP 3xx redirect status code.
    public var statusCode: Int
    /// Whether `redirectedURL` shares the exact scheme, host, and effective port of `originalURL`.
    public var isSameOrigin: Bool
    /// Whether following `redirectedURL` downgrades an `https` request or hop to plain `http`.
    public var isHTTPSDowngrade: Bool
    /// 1-based count of redirects observed so far for this request.
    public var redirectCount: Int

    /// Creates a redirect decision context.
    public init(
      originalURL: URL,
      currentURL: URL,
      redirectedURL: URL,
      statusCode: Int,
      isSameOrigin: Bool,
      isHTTPSDowngrade: Bool,
      redirectCount: Int,
    ) {
      self.originalURL = originalURL
      self.currentURL = currentURL
      self.redirectedURL = redirectedURL
      self.statusCode = statusCode
      self.isSameOrigin = isSameOrigin
      self.isHTTPSDowngrade = isHTTPSDowngrade
      self.redirectCount = redirectCount
    }
  }

  /// Outcome returned by ``RedirectPolicy/custom(_:)`` for an HTTP 3xx redirect.
  public enum RedirectDecision: Sendable, Equatable {
    /// Follow the redirect, optionally preserving authentication and sensitive headers.
    ///
    /// Once credentials have been stripped on an earlier redirect hop, subsequent hops never
    /// re-attach them even if `preservingCredentials` is `true`.
    case follow(preservingCredentials: Bool)
    /// Refuse the redirect and fail the request with ``RemoteModelError/redirectRefused(originalURL:redirectedURL:statusCode:)``.
    case refuse
    /// Stop following redirects and return the raw 3xx HTTP response to the caller.
    case stop
  }

  /// Controls how ``URLSessionHTTPTransport`` responds to HTTP 3xx redirects.
  public enum RedirectPolicy: Sendable {
    /// Privacy-first default: follows same-origin redirects while restoring authentication headers,
    /// and refuses any cross-origin redirect with ``RemoteModelError/redirectRefused(originalURL:redirectedURL:statusCode:)``.
    case sameOrigin
    /// Follows same-origin redirects with credentials (until a cross-origin hop strips them) and
    /// follows cross-origin HTTP(S) redirects while stripping all standard and custom sensitive
    /// headers, still refusing `https` to `http` downgrades and non-HTTP(S) schemes.
    case followCrossOriginStrippingCredentials
    /// Refuses every HTTP 3xx redirect (including same-origin) with ``RemoteModelError/redirectRefused(originalURL:redirectedURL:statusCode:)``.
    case refuseAll
    /// Delegates each HTTP 3xx redirect decision to a caller-supplied closure.
    case custom(@Sendable (RedirectContext) -> RedirectDecision)

    /// Default privacy-first redirect policy (`.sameOrigin`).
    public static let `default`: RedirectPolicy = .sameOrigin
  }

  /// Configuration for ``URLSessionHTTPTransport``.
  public struct Configuration: Sendable {
    /// Maximum error response body size in bytes read before canceling the transfer (clamped to `>= 1`).
    public var maxErrorBodyBytes: Int {
      didSet { maxErrorBodyBytes = max(1, maxErrorBodyBytes) }
    }
    /// Policy governing HTTP 3xx redirects (default: ``RedirectPolicy/sameOrigin``).
    public var redirectPolicy: RedirectPolicy
    /// Maximum number of redirect hops followed per request before stopping (clamped to `>= 0`; default: `10`).
    public var maxRedirects: Int {
      didSet { maxRedirects = max(0, maxRedirects) }
    }
    /// Optional hook to customize each timeout-bucketed `URLSessionConfiguration` after applying
    /// hardened `.ephemeral` defaults and bucket timeouts.
    public var configureSession: SessionConfigurator?
    /// Optional handler for `URLAuthenticationChallenge` prompts (TLS pinning, mTLS, proxy/HTTP auth).
    public var authenticationChallengeHandler: AuthenticationChallengeHandler?

    /// Default privacy-first transport configuration.
    public static let `default` = Configuration()

    /// Creates a transport configuration with clamped error-body and redirect limits.
    public init(
      maxErrorBodyBytes: Int = 65_536,
      redirectPolicy: RedirectPolicy = .sameOrigin,
      maxRedirects: Int = 10,
      configureSession: SessionConfigurator? = nil,
      authenticationChallengeHandler: AuthenticationChallengeHandler? = nil,
    ) {
      self.maxErrorBodyBytes = max(1, maxErrorBodyBytes)
      self.redirectPolicy = redirectPolicy
      self.maxRedirects = max(0, maxRedirects)
      self.configureSession = configureSession
      self.authenticationChallengeHandler = authenticationChallengeHandler
    }
  }

  private struct TimeoutBucket: Hashable, Sendable {
    let requestSeconds: Int
    let resourceSeconds: Int
  }

  private struct PooledSession: Sendable {
    let session: URLSession
    let requestCachePolicy: URLRequest.CachePolicy
    let additionalHeaders: [String: String]
  }

  private struct RefusedRedirect: Sendable {
    let originalURL: URL
    let redirectedURL: URL
    let statusCode: Int
  }

  private struct CancelledChallenge: Sendable {
    let authenticationMethod: String
    let host: String
  }

  private struct HTTPOrigin: Equatable, Sendable {
    let scheme: String
    let host: String
    let port: Int

    init?(url: URL) {
      guard let scheme = url.scheme?.lowercased(),
        scheme == "https" || scheme == "http",
        let host = url.host?.lowercased(),
        !host.isEmpty
      else {
        return nil
      }
      self.scheme = scheme
      self.host = host
      self.port = url.port ?? (scheme == "https" ? 443 : 80)
    }
  }

  /// Per-request `URLSessionTaskDelegate` enforcing ``RedirectPolicy`` and forwarding
  /// optional authentication challenges without session-level retain cycles.
  ///
  /// Uses the synchronous completion-handler delegate forms to avoid async ObjC delegate thunks
  /// under Swift 6 `NonisolatedNonsendingByDefault`.
  private final class RequestTaskDelegate: NSObject, URLSessionTaskDelegate, Sendable {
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
    private let originalSensitiveHeaders: Set<String>
    private let originalBody: Data?
    private let redirectPolicy: RedirectPolicy
    private let maxRedirects: Int
    private let authenticationChallengeHandler: AuthenticationChallengeHandler?

    private struct State: Sendable {
      var currentURL: URL
      var redirectCount = 0
      var strippedCredentials = false
      var refused: RefusedRedirect?
      var cancelledChallenge: CancelledChallenge?
    }

    private let state: Mutex<State>

    init(request: HTTPRequest, configuration: Configuration) {
      self.originalURL = request.url
      self.originalOrigin = HTTPOrigin(url: request.url)
      self.originalHeaders = request.headers
      self.originalSensitiveHeaders = OutboundRequestSnapshot.standardSensitiveHeaderNames.union(
        request.sensitiveHeaderNames.map { $0.lowercased() }
      )
      self.originalBody = request.body
      self.redirectPolicy = configuration.redirectPolicy
      self.maxRedirects = configuration.maxRedirects
      self.authenticationChallengeHandler = configuration.authenticationChallengeHandler
      self.state = Mutex(State(currentURL: request.url))
    }

    var refusedRedirect: RefusedRedirect? {
      state.withLock { $0.refused }
    }

    var cancelledChallenge: CancelledChallenge? {
      state.withLock { $0.cancelledChallenge }
    }

    nonisolated func urlSession(
      _ session: URLSession,
      task: URLSessionTask,
      didReceive challenge: URLAuthenticationChallenge,
      completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void,
    ) {
      let space = challenge.protectionSpace
      let isOriginCredentialChallenge =
        !space.isProxy() && space.authenticationMethod != NSURLAuthenticationMethodServerTrust
      if isOriginCredentialChallenge, state.withLock({ $0.strippedCredentials }) {
        completionHandler(.useCredential, nil)
        return
      }
      guard let authenticationChallengeHandler else {
        completionHandler(.performDefaultHandling, nil)
        return
      }
      let (disposition, credential) = authenticationChallengeHandler(challenge)
      if disposition == .cancelAuthenticationChallenge {
        let info = CancelledChallenge(
          authenticationMethod: space.authenticationMethod,
          host: space.host,
        )
        state.withLock { $0.cancelledChallenge = info }
      }
      completionHandler(disposition, credential)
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

      let snapshot = state.withLock { state -> (currentURL: URL, redirectCount: Int, strippedCredentials: Bool) in
        state.redirectCount += 1
        return (state.currentURL, state.redirectCount, state.strippedCredentials)
      }

      let targetOrigin = HTTPOrigin(url: targetURL)
      let isSameOrigin =
        if let originalOrigin, let targetOrigin {
          originalOrigin == targetOrigin
        } else {
          false
        }
      let targetScheme = targetURL.scheme?.lowercased()
      let isHTTPSDowngrade =
        targetScheme == "http"
        && (originalURL.scheme?.lowercased() == "https"
          || snapshot.currentURL.scheme?.lowercased() == "https")

      let context = RedirectContext(
        originalURL: originalURL,
        currentURL: snapshot.currentURL,
        redirectedURL: targetURL,
        statusCode: response.statusCode,
        isSameOrigin: isSameOrigin,
        isHTTPSDowngrade: isHTTPSDowngrade,
        redirectCount: snapshot.redirectCount,
      )

      let decision: RedirectDecision
      switch redirectPolicy {
      case .sameOrigin:
        decision = isSameOrigin ? .follow(preservingCredentials: true) : .refuse
      case .followCrossOriginStrippingCredentials:
        if targetOrigin == nil || isHTTPSDowngrade {
          decision = .refuse
        } else if isSameOrigin && !snapshot.strippedCredentials {
          decision = .follow(preservingCredentials: true)
        } else {
          decision = .follow(preservingCredentials: false)
        }
      case .refuseAll:
        decision = .refuse
      case .custom(let handler):
        decision = handler(context)
      }

      switch decision {
      case .refuse:
        state.withLock { state in
          state.refused = RefusedRedirect(
            originalURL: originalURL,
            redirectedURL: targetURL,
            statusCode: response.statusCode,
          )
        }
        completionHandler(nil)

      case .stop:
        completionHandler(nil)

      case .follow(let requestedPreservingCredentials):
        guard snapshot.redirectCount <= maxRedirects else {
          completionHandler(nil)
          return
        }

        // One-way credential-stripping latch: once credentials have been stripped on an earlier
        // hop, later hops (e.g. A -> B -> A) must not re-attach them.
        let preservingCredentials = requestedPreservingCredentials && !snapshot.strippedCredentials

        state.withLock { state in
          state.currentURL = targetURL
          if !preservingCredentials {
            state.strippedCredentials = true
          }
        }

        var adjusted = request
        let newMethod = adjusted.httpMethod?.uppercased() ?? "GET"
        let switchedToBodyless = newMethod == "GET" || newMethod == "HEAD"

        if !preservingCredentials {
          adjusted.httpShouldHandleCookies = false
          if let existingHeaders = adjusted.allHTTPHeaderFields {
            for name in existingHeaders.keys where originalSensitiveHeaders.contains(name.lowercased()) {
              adjusted.setValue(nil, forHTTPHeaderField: name)
            }
          }
        }

        for (name, value) in originalHeaders {
          let lower = name.lowercased()
          if Self.hopByHopHeaders.contains(lower) {
            continue
          }
          if switchedToBodyless && lower == "content-type" {
            continue
          }
          if !preservingCredentials && originalSensitiveHeaders.contains(lower) {
            adjusted.setValue(nil, forHTTPHeaderField: name)
            continue
          }
          adjusted.setValue(value, forHTTPHeaderField: name)
        }

        if !switchedToBodyless,
          (response.statusCode == 307 || response.statusCode == 308),
          adjusted.httpBody == nil,
          let originalBody
        {
          adjusted.httpBody = originalBody
        }

        completionHandler(adjusted)
      }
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

  /// Shared singleton transport backed by default privacy-first ephemeral `URLSession` pools.
  public static let shared = URLSessionHTTPTransport()

  /// Active configuration applied to pooled sessions and request delegates.
  public let configuration: Configuration

  /// Maximum error response body size in bytes read before canceling the transfer.
  public var maxErrorBodyBytes: Int {
    configuration.maxErrorBodyBytes
  }

  private let sessions = Mutex<[TimeoutBucket: PooledSession]>([:])

  /// Creates a `URLSession`-backed HTTP transport with the specified configuration.
  public init(configuration: Configuration = .default) {
    self.configuration = configuration
  }

  deinit {
    invalidateAndCancel()
  }

  /// Invalidates and cancels all pooled `URLSession` instances held by this transport.
  public func invalidateAndCancel() {
    let activeSessions = sessions.withLock { map -> [URLSession] in
      let values = map.values.map(\.session)
      map.removeAll()
      return values
    }
    for session in activeSessions {
      session.invalidateAndCancel()
    }
  }

  /// Executes an HTTP request and buffers the response body (bounded on error statuses).
  public func data(for request: HTTPRequest) async throws -> HTTPResponse {
    let (asyncBytes, httpResponse) = try await openResponse(for: request)

    let headers = extractHeaders(from: httpResponse)
    let isNonSuccessStatus = !(200...299).contains(httpResponse.statusCode)
    let limit = isNonSuccessStatus ? maxErrorBodyBytes : Int.max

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
  public func stream(for request: HTTPRequest) async throws -> HTTPStreamResponse {
    let (asyncBytes, httpResponse) = try await openResponse(for: request)

    let headers = extractHeaders(from: httpResponse)
    let taskBox = asyncBytes.task
    let byteLimit = (200...299).contains(httpResponse.statusCode) ? Int.max : maxErrorBodyBytes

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
      var totalBytesRead = 0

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
          totalBytesRead += 1
          if totalBytesRead >= byteLimit {
            flushBuffer()
            taskBox.cancel()
            break
          }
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

  private func openResponse(for request: HTTPRequest) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
    try Task.checkCancellation()
    let pooled = pooledSession(for: request.timeout)
    let effectiveRequest = mergingAdditionalHeaders(pooled.additionalHeaders, into: request)
    let urlRequest = buildURLRequest(from: effectiveRequest, cachePolicy: pooled.requestCachePolicy)
    let delegate = RequestTaskDelegate(request: effectiveRequest, configuration: configuration)

    let asyncBytes: URLSession.AsyncBytes
    let urlResponse: URLResponse
    do {
      (asyncBytes, urlResponse) = try await pooled.session.bytes(for: urlRequest, delegate: delegate)
    } catch {
      if let refused = delegate.refusedRedirect {
        throw RemoteModelError.redirectRefused(
          originalURL: refused.originalURL,
          redirectedURL: refused.redirectedURL,
          statusCode: refused.statusCode,
        )
      }
      if !Task.isCancelled, let cancelled = delegate.cancelledChallenge {
        throw RemoteModelError.authenticationChallengeCancelled(
          authenticationMethod: cancelled.authenticationMethod,
          host: cancelled.host,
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

    if !Task.isCancelled, let cancelled = delegate.cancelledChallenge {
      asyncBytes.task.cancel()
      throw RemoteModelError.authenticationChallengeCancelled(
        authenticationMethod: cancelled.authenticationMethod,
        host: cancelled.host,
      )
    }

    guard let httpResponse = urlResponse as? HTTPURLResponse else {
      asyncBytes.task.cancel()
      throw RemoteModelError.networkUnavailable(message: "Received non-HTTP response.")
    }

    return (asyncBytes, httpResponse)
  }

  private func pooledSession(for timeout: Duration) -> PooledSession {
    let bucket = timeoutBucket(for: timeout)
    if let existing = sessions.withLock({ $0[bucket] }) {
      return existing
    }

    let sessionConfiguration = URLSessionConfiguration.ephemeral
    sessionConfiguration.urlCache = nil
    sessionConfiguration.requestCachePolicy = .reloadIgnoringLocalCacheData
    sessionConfiguration.httpCookieStorage = nil
    sessionConfiguration.httpShouldSetCookies = false
    sessionConfiguration.urlCredentialStorage = nil
    sessionConfiguration.waitsForConnectivity = false
    sessionConfiguration.timeoutIntervalForRequest = TimeInterval(bucket.requestSeconds)
    sessionConfiguration.timeoutIntervalForResource = TimeInterval(bucket.resourceSeconds)
    configuration.configureSession?(sessionConfiguration)

    // Move session-wide `httpAdditionalHeaders` onto each initial `HTTPRequest` instead of
    // leaving them on `URLSessionConfiguration`, so credential-stripping cross-origin redirects
    // cannot be undone by `URLSession` re-injecting default session headers.
    var additionalHeaders: [String: String] = [:]
    if let configuredHeaders = sessionConfiguration.httpAdditionalHeaders {
      additionalHeaders.reserveCapacity(configuredHeaders.count)
      for (rawKey, rawValue) in configuredHeaders {
        additionalHeaders[String(describing: rawKey)] = String(describing: rawValue)
      }
      sessionConfiguration.httpAdditionalHeaders = nil
    }

    let candidate = PooledSession(
      session: URLSession(configuration: sessionConfiguration),
      requestCachePolicy: sessionConfiguration.requestCachePolicy,
      additionalHeaders: additionalHeaders,
    )

    let (winner, loser) = sessions.withLock { pool -> (PooledSession, URLSession?) in
      if let existing = pool[bucket] {
        return (existing, candidate.session)
      }
      pool[bucket] = candidate
      return (candidate, nil)
    }
    loser?.invalidateAndCancel()
    return winner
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

  private func mergingAdditionalHeaders(
    _ additionalHeaders: [String: String],
    into request: HTTPRequest,
  ) -> HTTPRequest {
    guard !additionalHeaders.isEmpty else { return request }
    var merged = request
    let existingLowercased = Set(request.headers.keys.map { $0.lowercased() })
    for (name, value) in additionalHeaders where !existingLowercased.contains(name.lowercased()) {
      merged.headers[name] = value
    }
    return merged
  }

  private func buildURLRequest(
    from request: HTTPRequest,
    cachePolicy: URLRequest.CachePolicy,
  ) -> URLRequest {
    var urlRequest = URLRequest(url: request.url)
    urlRequest.httpMethod = request.method
    urlRequest.httpBody = request.body
    urlRequest.timeoutInterval = max(1, request.timeout.secondsDouble)
    urlRequest.cachePolicy = cachePolicy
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
