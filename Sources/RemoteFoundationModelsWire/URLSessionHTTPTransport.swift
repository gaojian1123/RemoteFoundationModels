public import Foundation
import Synchronization

/// Production `HTTPTransport` backed by timeout-bucketed `.ephemeral` `URLSession` pools.
///
/// Guarantees:
/// - Zero disk caching, cookies, or shared credential storage (`URLSessionConfiguration.ephemeral`, `urlCache = nil`).
/// - Same-origin 30x redirects restore stripped authentication and custom headers.
/// - Cross-origin redirects are refused with `RemoteModelError.redirectRefused`.
/// - Frame-level `ContinuousClock` SSE idle watchdog ignores `: keep-alive` comments.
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
            completionHandler: @escaping (URLRequest?) -> Void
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
                        statusCode: response.statusCode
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
            var lastFrameActivity: ContinuousClock.Instant
            var isFinished = false
            var readerTask: Task<Void, Never>?
            var watchdogTask: Task<Void, Never>?
        }

        private let state: Mutex<State>
        private let continuation: AsyncThrowingStream<Data, any Error>.Continuation
        private let cancelURLTask: @Sendable () -> Void

        init(
            continuation: AsyncThrowingStream<Data, any Error>.Continuation,
            cancelURLTask: @escaping @Sendable () -> Void
        ) {
            self.state = Mutex(State(lastFrameActivity: ContinuousClock.now))
            self.continuation = continuation
            self.cancelURLTask = cancelURLTask
        }

        func setTasks(reader: Task<Void, Never>, watchdog: Task<Void, Never>?) {
            let alreadyFinished = state.withLock { state -> Bool in
                if state.isFinished { return true }
                state.readerTask = reader
                state.watchdogTask = watchdog
                return false
            }
            if alreadyFinished {
                reader.cancel()
                watchdog?.cancel()
            }
        }

        func recordActivity() {
            state.withLock { $0.lastFrameActivity = ContinuousClock.now }
        }

        func lastActivity() -> ContinuousClock.Instant {
            state.withLock { $0.lastFrameActivity }
        }

        func yield(_ data: Data) {
            let active = state.withLock { !$0.isFinished }
            if active {
                continuation.yield(data)
            }
        }

        func finishNormally() {
            let tasks = state.withLock { state -> (Task<Void, Never>?, Task<Void, Never>?)? in
                guard !state.isFinished else { return nil }
                state.isFinished = true
                let pair = (state.readerTask, state.watchdogTask)
                state.readerTask = nil
                state.watchdogTask = nil
                return pair
            }
            guard let (_, watchdog) = tasks else { return }
            watchdog?.cancel()
            continuation.finish()
        }

        func finishWithError(_ error: any Error) {
            let tasks = state.withLock { state -> (Task<Void, Never>?, Task<Void, Never>?)? in
                guard !state.isFinished else { return nil }
                state.isFinished = true
                let pair = (state.readerTask, state.watchdogTask)
                state.readerTask = nil
                state.watchdogTask = nil
                return pair
            }
            guard let (reader, watchdog) = tasks else { return }
            continuation.finish(throwing: error)
            watchdog?.cancel()
            reader?.cancel()
            cancelURLTask()
        }

        func cancelAll() {
            let outcome = state.withLock { state -> (shouldFinish: Bool, reader: Task<Void, Never>?, watchdog: Task<Void, Never>?) in
                let shouldFinish = !state.isFinished
                state.isFinished = true
                let reader = state.readerTask
                let watchdog = state.watchdogTask
                state.readerTask = nil
                state.watchdogTask = nil
                return (shouldFinish, reader, watchdog)
            }
            if outcome.shouldFinish {
                continuation.finish(throwing: CancellationError())
            }
            outcome.watchdog?.cancel()
            outcome.reader?.cancel()
            cancelURLTask()
        }
    }

    public static let shared = URLSessionHTTPTransport()

    public let maxErrorBodyBytes: Int
    private let sessions = Mutex<[TimeoutBucket: URLSession]>([:])

    public init(maxErrorBodyBytes: Int = 65_536) {
        self.maxErrorBodyBytes = max(1, maxErrorBodyBytes)
    }

    deinit {
        invalidateAndCancel()
    }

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
                    statusCode: refused.statusCode
                )
            }
            throw normalizeCancellation(error)
        }

        if let refused = delegate.refusedRedirect {
            asyncBytes.task.cancel()
            throw RemoteModelError.redirectRefused(
                originalURL: refused.originalURL,
                redirectedURL: refused.redirectedURL,
                statusCode: refused.statusCode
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
            finalURL: httpResponse.url ?? request.url
        )
    }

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
                    statusCode: refused.statusCode
                )
            }
            throw normalizeCancellation(error)
        }

        if let refused = delegate.refusedRedirect {
            asyncBytes.task.cancel()
            throw RemoteModelError.redirectRefused(
                originalURL: refused.originalURL,
                redirectedURL: refused.redirectedURL,
                statusCode: refused.statusCode
            )
        }

        guard let httpResponse = urlResponse as? HTTPURLResponse else {
            asyncBytes.task.cancel()
            throw RemoteModelError.networkUnavailable(message: "Received non-HTTP response.")
        }

        let headers = extractHeaders(from: httpResponse)
        let isSuccess = (200...299).contains(httpResponse.statusCode)
        let isEventStream = headers["content-type"]?.lowercased().contains("text/event-stream") ?? false
        let idleTimeout = isSuccess ? request.sseIdleTimeout : nil
        let taskBox = asyncBytes.task

        var capturedController: StreamController?
        let stream = AsyncThrowingStream<Data, any Error> { continuation in
            let controller = StreamController(
                continuation: continuation,
                cancelURLTask: { taskBox.cancel() }
            )
            capturedController = controller

            let readerTask = Task {
                var buffer: [UInt8] = []
                buffer.reserveCapacity(4096)
                var sseActivityParser = isEventStream ? SSEParser() : nil

                func flushBuffer() {
                    guard !buffer.isEmpty else { return }
                    let chunk = Data(buffer)
                    buffer.removeAll(keepingCapacity: true)
                    if sseActivityParser != nil {
                        let events = sseActivityParser!.feed(chunk)
                        if !events.isEmpty {
                            controller.recordActivity()
                        }
                    } else {
                        controller.recordActivity()
                    }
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

            let watchdogTask: Task<Void, Never>?
            if let idleTimeout, idleTimeout > .zero {
                watchdogTask = Task {
                    let clock = ContinuousClock()
                    let maxPoll = Duration.seconds(5)
                    while !Task.isCancelled {
                        let elapsed = clock.now - controller.lastActivity()
                        if elapsed >= idleTimeout {
                            controller.finishWithError(URLError(.timedOut))
                            return
                        }
                        let remaining = idleTimeout - elapsed
                        let waitStep = remaining < maxPoll ? remaining : maxPoll
                        do {
                            try await clock.sleep(for: waitStep)
                        } catch {
                            return
                        }
                    }
                }
            } else {
                watchdogTask = nil
            }

            controller.setTasks(reader: readerTask, watchdog: watchdogTask)

            continuation.onTermination = { _ in
                controller.cancelAll()
            }
        }

        let controllerRef = capturedController
        return HTTPStreamResponse(
            statusCode: httpResponse.statusCode,
            headers: headers,
            finalURL: httpResponse.url ?? request.url,
            chunks: stream,
            onCancel: {
                controllerRef?.cancelAll()
                taskBox.cancel()
            }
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
