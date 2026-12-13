public import Foundation
import Synchronization
public import RemoteFoundationModels

/// Errors thrown by `StubHTTPTransport` when its stub queue is exhausted.
public enum StubHTTPTransportError: Error, LocalizedError, Sendable {
  /// No queued stub response remained for the given request.
  case noStubbedResponse(method: String, url: URL)

  /// Localized human-readable description of the stub exhaustion error.
  public var errorDescription: String? {
    switch self {
    case .noStubbedResponse(let method, let url):
      return "StubHTTPTransport had no stubbed response for \(method) \(url.absoluteString)."
    }
  }
}

/// Deterministic step-by-step controller for a stubbed streaming HTTP response.
///
/// Supports pre-attachment chunk buffering, explicit EOF/error termination, and race-free
/// observation of stream attachment and cancellation.
public final class StubHTTPStreamController: Sendable {
  private enum PendingTermination: Sendable {
    case normal
    case failure(any Error)
    case cancelled
  }

  private struct State: Sendable {
    var continuation: AsyncThrowingStream<Data, any Error>.Continuation?
    var bufferedChunks: [Data] = []
    var termination: PendingTermination?
    var isCancelled = false
    var isAttached = false
    var attachWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    var cancelWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
  }

  private let state = Mutex<State>(State())

  /// Creates an idle controllable stream handle ready to be passed to `StubHTTPResponse.controlledStream`.
  public init() {}

  /// Whether this stream has been cancelled via `HTTPStreamResponse.cancel()` or stream termination.
  public var isCancelled: Bool {
    state.withLock { $0.isCancelled }
  }

  /// Whether `StubHTTPTransport.stream(for:)` has attached a consumer stream to this controller.
  public var isAttached: Bool {
    state.withLock { $0.isAttached }
  }

  /// Appends a raw byte chunk to the stream (buffered if called before attachment).
  public func yield(_ chunk: Data) {
    state.withLock { state in
      guard state.termination == nil, !state.isCancelled else { return }
      if let continuation = state.continuation {
        continuation.yield(chunk)
      } else {
        state.bufferedChunks.append(chunk)
      }
    }
  }

  /// Appends a UTF-8 string chunk to the stream (buffered if called before attachment).
  public func yield(_ string: String) {
    yield(Data(string.utf8))
  }

  /// Finishes the stream normally after any previously yielded chunks.
  public func finish() {
    let continuation: AsyncThrowingStream<Data, any Error>.Continuation? = state.withLock { state in
      guard state.termination == nil else { return nil }
      state.termination = .normal
      let active = state.continuation
      state.continuation = nil
      return active
    }
    continuation?.finish()
  }

  /// Terminates the stream with `error` after any previously yielded chunks.
  public func finish(throwing error: any Error) {
    let continuation: AsyncThrowingStream<Data, any Error>.Continuation? = state.withLock { state in
      guard state.termination == nil else { return nil }
      state.termination = .failure(error)
      let active = state.continuation
      state.continuation = nil
      return active
    }
    continuation?.finish(throwing: error)
  }

  private enum WaiterRegistration {
    case alreadySatisfied
    case cancelled
    case registered
  }

  private enum WaitEvent: Sendable {
    case attached
    case cancelled
  }

  /// Suspends until `StubHTTPTransport` attaches a stream to this controller.
  public func waitUntilAttached() async throws {
    try await waitUntil(.attached)
  }

  /// Suspends until this stream is cancelled.
  public func waitUntilCancelled() async throws {
    try await waitUntil(.cancelled)
  }

  private func waitUntil(_ event: WaitEvent) async throws {
    let alreadySatisfied = state.withLock { state -> Bool in
      switch event {
      case .attached: state.isAttached
      case .cancelled: state.isCancelled
      }
    }
    if alreadySatisfied { return }
    try Task.checkCancellation()
    let waiterID = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let registration = state.withLock { state -> WaiterRegistration in
          switch event {
          case .attached:
            if state.isAttached { return .alreadySatisfied }
            if Task.isCancelled { return .cancelled }
            state.attachWaiters[waiterID] = continuation
          case .cancelled:
            if state.isCancelled { return .alreadySatisfied }
            if Task.isCancelled { return .cancelled }
            state.cancelWaiters[waiterID] = continuation
          }
          return .registered
        }
        switch registration {
        case .alreadySatisfied:
          continuation.resume()
        case .cancelled:
          continuation.resume(throwing: CancellationError())
        case .registered:
          break
        }
      }
    } onCancel: {
      let pending: CheckedContinuation<Void, any Error>? = state.withLock { state in
        switch event {
        case .attached: state.attachWaiters.removeValue(forKey: waiterID)
        case .cancelled: state.cancelWaiters.removeValue(forKey: waiterID)
        }
      }
      pending?.resume(throwing: CancellationError())
    }
  }

  fileprivate func attach(continuation: AsyncThrowingStream<Data, any Error>.Continuation) {
    let outcome = state.withLock {
      state -> (
        termination: PendingTermination?,
        attachWaiters: [CheckedContinuation<Void, any Error>],
      ) in
      // Drain buffered chunks under the mutex before publishing `continuation` or waking waiters
      // so subsequent `yield`/`finish` calls can never overtake pre-attachment chunks.
      for chunk in state.bufferedChunks {
        continuation.yield(chunk)
      }
      state.bufferedChunks.removeAll()
      state.isAttached = true
      let termination = state.termination
      if termination == nil {
        state.continuation = continuation
      }
      let waiters = Array(state.attachWaiters.values)
      state.attachWaiters.removeAll()
      return (termination, waiters)
    }

    switch outcome.termination {
    case .normal:
      continuation.finish()
    case .failure(let error):
      continuation.finish(throwing: error)
    case .cancelled:
      continuation.finish(throwing: CancellationError())
    case nil:
      break
    }
    for waiter in outcome.attachWaiters {
      waiter.resume()
    }
  }

  fileprivate func markCancelled() {
    let outcome = state.withLock {
      state -> (
        continuation: AsyncThrowingStream<Data, any Error>.Continuation?,
        cancelWaiters: [CheckedContinuation<Void, any Error>],
      ) in
      state.isCancelled = true
      let active: AsyncThrowingStream<Data, any Error>.Continuation?
      if state.termination == nil {
        state.termination = .cancelled
        active = state.continuation
        state.continuation = nil
      } else {
        active = nil
      }
      let waiters = Array(state.cancelWaiters.values)
      state.cancelWaiters.removeAll()
      return (active, waiters)
    }
    outcome.continuation?.finish(throwing: CancellationError())
    for waiter in outcome.cancelWaiters {
      waiter.resume()
    }
  }
}

/// Scripted response emitted by `StubHTTPTransport` for a single HTTP request.
public enum StubHTTPResponse: Sendable {
  /// Returns a buffered unary `HTTPResponse`.
  case response(HTTPResponse)
  /// Streams byte chunks with optional per-chunk delay and trailing error.
  case stream(
    statusCode: Int = 200,
    headers: HTTPHeaders = HTTPHeaders(["Content-Type": "text/event-stream"]),
    chunks: [Data],
    delayPerChunk: Duration = .zero,
    trailingError: (any Error)? = nil,
  )
  /// Streams byte chunks driven deterministically by a `StubHTTPStreamController`.
  case controlledStream(
    statusCode: Int = 200,
    headers: HTTPHeaders = HTTPHeaders(["Content-Type": "text/event-stream"]),
    controller: StubHTTPStreamController,
  )
  /// Throws an error immediately when handling the request.
  case error(any Error)

  /// Convenience factory for a buffered JSON `HTTPResponse`.
  public static func json(
    statusCode: Int = 200,
    headers: [String: String] = [:],
    body: String,
  ) -> StubHTTPResponse {
    var merged = headers
    if merged["Content-Type"] == nil {
      merged["Content-Type"] = "application/json"
    }
    return .response(
      HTTPResponse(
        statusCode: statusCode,
        headers: HTTPHeaders(merged),
        body: Data(body.utf8),
      ))
  }

  /// Convenience factory loading and chunking a bundled SSE fixture file.
  public static func sseFixture(
    named name: String,
    subdirectory: String? = nil,
    chunking: FixtureChunkingMode = .splitUTF8AndCRLF,
    statusCode: Int = 200,
    headers: [String: String] = [:],
    delayPerChunk: Duration = .zero,
  ) throws -> StubHTTPResponse {
    let chunks = try Fixtures.loadChunks(named: name, subdirectory: subdirectory, chunking: chunking)
    var merged = headers
    if merged["Content-Type"] == nil {
      merged["Content-Type"] = "text/event-stream"
    }
    return .stream(
      statusCode: statusCode,
      headers: HTTPHeaders(merged),
      chunks: chunks,
      delayPerChunk: delayPerChunk,
    )
  }
}

/// Parallel-safe, Mutex-backed stub `HTTPTransport` for deterministic offline unit tests.
public final class StubHTTPTransport: HTTPTransport, Sendable {
  /// Dynamic handler producing a `StubHTTPResponse` for an inbound `HTTPRequest`.
  public typealias Handler = @Sendable (HTTPRequest) async throws -> StubHTTPResponse

  private struct State: Sendable {
    var queue: [Handler] = []
    var recordedRequests: [HTTPRequest] = []
    var streamCancelCount: Int = 0
  }

  private final class StreamProducerHandle: Sendable {
    private struct ProducerState: Sendable {
      var isFinished = false
      var producer: Task<Void, Never>?
    }

    private let state = Mutex<ProducerState>(ProducerState())
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation

    init(continuation: AsyncThrowingStream<Data, any Error>.Continuation) {
      self.continuation = continuation
    }

    var isFinished: Bool {
      state.withLock { $0.isFinished }
    }

    func setProducer(_ producer: Task<Void, Never>) {
      let alreadyFinished = state.withLock { state -> Bool in
        if state.isFinished { return true }
        state.producer = producer
        return false
      }
      if alreadyFinished {
        producer.cancel()
      }
    }

    func yield(_ chunk: Data) {
      if state.withLock({ !$0.isFinished }) {
        continuation.yield(chunk)
      }
    }

    func finish() {
      let shouldFinish = state.withLock { state -> Bool in
        guard !state.isFinished else { return false }
        state.isFinished = true
        state.producer = nil
        return true
      }
      if shouldFinish {
        continuation.finish()
      }
    }

    func finish(throwing error: any Error) {
      let producer = state.withLock { state -> Task<Void, Never>?? in
        guard !state.isFinished else { return nil }
        state.isFinished = true
        let task = state.producer
        state.producer = nil
        return .some(task)
      }
      guard let producer else { return }
      continuation.finish(throwing: error)
      producer?.cancel()
    }

    func cancel() {
      let outcome = state.withLock { state -> (shouldFinish: Bool, producer: Task<Void, Never>?) in
        let shouldFinish = !state.isFinished
        state.isFinished = true
        let task = state.producer
        state.producer = nil
        return (shouldFinish, task)
      }
      if outcome.shouldFinish {
        continuation.finish(throwing: CancellationError())
      }
      outcome.producer?.cancel()
    }
  }

  private let state = Mutex<State>(State())

  /// Creates an empty `StubHTTPTransport`.
  public init() {}

  /// Creates a `StubHTTPTransport` preloaded with an ordered queue of stub responses.
  public convenience init(_ responses: [StubHTTPResponse]) {
    self.init()
    for response in responses {
      enqueue(response)
    }
  }

  /// Appends a static stub response to the FIFO response queue.
  public func enqueue(_ response: StubHTTPResponse) {
    state.withLock { $0.queue.append { _ in response } }
  }

  /// Appends a dynamic request handler to the FIFO response queue.
  public func enqueue(_ handler: @escaping Handler) {
    state.withLock { $0.queue.append(handler) }
  }

  /// All HTTP requests recorded by this transport in arrival order.
  public var recordedRequests: [HTTPRequest] {
    state.withLock { $0.recordedRequests }
  }

  /// Number of streams served by this transport whose `HTTPStreamResponse.cancel()` was invoked.
  public var streamCancelCount: Int {
    state.withLock { $0.streamCancelCount }
  }

  /// Returns the next stubbed unary response or collects a stubbed stream into an `HTTPResponse`.
  public func data(for request: HTTPRequest) async throws -> HTTPResponse {
    try Task.checkCancellation()
    let response = try await nextStub(for: request)
    switch response {
    case .response(let httpResponse):
      var result = httpResponse
      if result.finalURL == nil {
        result.finalURL = request.url
      }
      return result
    case .stream(let statusCode, let headers, let chunks, let delayPerChunk, let trailingError):
      var combined = Data()
      for chunk in chunks {
        try Task.checkCancellation()
        if delayPerChunk > .zero {
          try await Task.sleep(for: delayPerChunk)
        }
        combined.append(chunk)
      }
      if let trailingError {
        throw trailingError
      }
      return HTTPResponse(statusCode: statusCode, headers: headers, body: combined, finalURL: request.url)
    case .controlledStream(let statusCode, let headers, let controller):
      let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
      continuation.onTermination = { termination in
        if case .cancelled = termination {
          controller.markCancelled()
        }
      }
      controller.attach(continuation: continuation)
      var combined = Data()
      for try await chunk in stream {
        try Task.checkCancellation()
        combined.append(chunk)
      }
      try Task.checkCancellation()
      return HTTPResponse(statusCode: statusCode, headers: headers, body: combined, finalURL: request.url)
    case .error(let error):
      throw error
    }
  }

  /// Returns the next stubbed response as an `HTTPStreamResponse`.
  public func stream(for request: HTTPRequest) async throws -> HTTPStreamResponse {
    try Task.checkCancellation()
    let response = try await nextStub(for: request)
    switch response {
    case .response(let httpResponse):
      let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
      if !httpResponse.body.isEmpty {
        continuation.yield(httpResponse.body)
      }
      continuation.finish()
      return HTTPStreamResponse(
        statusCode: httpResponse.statusCode,
        headers: httpResponse.headers,
        finalURL: httpResponse.finalURL ?? request.url,
        chunks: stream,
        onCancel: makeStreamCancelHandler {
          continuation.finish(throwing: CancellationError())
        },
      )
    case .stream(let statusCode, let headers, let chunks, let delayPerChunk, let trailingError):
      let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
      let handle = StreamProducerHandle(continuation: continuation)
      continuation.onTermination = { _ in
        handle.cancel()
      }
      let producer = Task {
        for chunk in chunks {
          if Task.isCancelled || handle.isFinished {
            handle.cancel()
            return
          }
          if delayPerChunk > .zero {
            do {
              try await Task.sleep(for: delayPerChunk)
            } catch {
              handle.cancel()
              return
            }
          }
          handle.yield(chunk)
        }
        if let trailingError {
          handle.finish(throwing: trailingError)
        } else {
          handle.finish()
        }
      }
      handle.setProducer(producer)
      return HTTPStreamResponse(
        statusCode: statusCode,
        headers: headers,
        finalURL: request.url,
        chunks: stream,
        onCancel: makeStreamCancelHandler {
          handle.cancel()
        },
      )
    case .controlledStream(let statusCode, let headers, let controller):
      let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
      continuation.onTermination = { termination in
        if case .cancelled = termination {
          controller.markCancelled()
        }
      }
      controller.attach(continuation: continuation)
      return HTTPStreamResponse(
        statusCode: statusCode,
        headers: headers,
        finalURL: request.url,
        chunks: stream,
        onCancel: makeStreamCancelHandler {
          controller.markCancelled()
        },
      )
    case .error(let error):
      throw error
    }
  }

  private func makeStreamCancelHandler(_ action: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
    let cancelRecorded = Mutex<Bool>(false)
    return { [weak self] in
      if cancelRecorded.withLock({ flag in
        guard !flag else { return false }
        flag = true
        return true
      }) {
        self?.recordStreamCancellation()
      }
      action()
    }
  }

  private func recordStreamCancellation() {
    state.withLock { $0.streamCancelCount += 1 }
  }

  private func nextStub(for request: HTTPRequest) async throws -> StubHTTPResponse {
    let handler: Handler? = state.withLock { state in
      state.recordedRequests.append(request)
      guard !state.queue.isEmpty else { return nil }
      return state.queue.removeFirst()
    }
    guard let handler else {
      throw StubHTTPTransportError.noStubbedResponse(method: request.method, url: request.url)
    }
    return try await handler(request)
  }
}
