import Foundation
import Synchronization

/// Injectable time, jitter, and watchdog scheduling primitives for `RemoteHTTPClient`.
struct RemoteHTTPClientClock: Sendable {
  var sleep: @Sendable (Duration) async throws -> Void
  var now: @Sendable () -> Date
  var randomUnit: @Sendable () -> Double
  var monotonicNow: @Sendable () -> ContinuousClock.Instant
  var watchdogSleep: @Sendable (Duration) async throws -> Void
  var maxWatchdogPollInterval: Duration

  init(
    sleep: @escaping @Sendable (Duration) async throws -> Void = { duration in
      try await Task.sleep(for: duration)
    },
    now: @escaping @Sendable () -> Date = { Date() },
    randomUnit: @escaping @Sendable () -> Double = { Double.random(in: 0.0...1.0) },
    monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
    watchdogSleep: @escaping @Sendable (Duration) async throws -> Void = { duration in
      try await ContinuousClock().sleep(for: duration)
    },
    maxWatchdogPollInterval: Duration = .seconds(5),
  ) {
    self.sleep = sleep
    self.now = now
    self.randomUnit = randomUnit
    self.monotonicNow = monotonicNow
    self.watchdogSleep = watchdogSleep
    self.maxWatchdogPollInterval = maxWatchdogPollInterval
  }

  static let live = RemoteHTTPClientClock()
}

/// Payload delivered to a `RemoteHTTPClient.stream` consumer closure.
enum RemoteHTTPDelivery: Sendable {
  case sse(AsyncThrowingStream<SSEEvent, any Error>)
  case buffered(HTTPResponse)

  var isSSE: Bool {
    if case .sse = self {
      return true
    }
    return false
  }
}

/// Per-attempt state passed to a `RemoteHTTPClient.stream` consumer closure.
final class RemoteHTTPAttempt: Sendable {
  let attemptIndex: Int
  private let committedFlag: Mutex<Bool>
  private let now: @Sendable () -> Date

  init(
    attemptIndex: Int,
    initiallyCommitted: Bool,
    now: @escaping @Sendable () -> Date,
  ) {
    self.attemptIndex = attemptIndex
    self.committedFlag = Mutex(initiallyCommitted)
    self.now = now
  }

  var isCommitted: Bool {
    committedFlag.withLock { $0 }
  }

  /// Irreversibly marks that caller-visible output has been committed, disabling further retries.
  func markCommitted() {
    committedFlag.withLock { $0 = true }
  }

  /// Decodes a mid-stream embedded JSON error object into a `RemoteHTTPFailure` carrying the
  /// client's current clock timestamp and this attempt's commitment state.
  func decodeEmbeddedError(
    from payload: JSONObject,
    statusCode: Int? = nil,
  ) -> RemoteHTTPFailure {
    var failure = RemoteHTTPClient.decodeEmbeddedError(
      from: payload,
      statusCode: statusCode,
      now: now(),
    )
    failure.hadCommittedOutput = isCommitted
    return failure
  }
}

/// Structured HTTP, transport, timeout, or embedded-stream failure produced by `RemoteHTTPClient`.
struct RemoteHTTPFailure: Error, Sendable, Equatable {
  var classification: WireErrorClassification
  var statusCode: Int?
  var providerCode: String?
  var message: String
  var rawBody: Data?
  var hadCommittedOutput: Bool
  var shouldRetryHeader: Bool?

  init(
    classification: WireErrorClassification,
    statusCode: Int? = nil,
    providerCode: String? = nil,
    message: String,
    rawBody: Data? = nil,
    hadCommittedOutput: Bool = false,
    shouldRetryHeader: Bool? = nil,
  ) {
    self.classification = classification
    self.statusCode = statusCode
    self.providerCode = providerCode
    self.message = message
    self.rawBody = rawBody
    self.hadCommittedOutput = hadCommittedOutput
    self.shouldRetryHeader = shouldRetryHeader
  }

  /// Converts this failure into a `FoundationModels`-independent caller error (`RemoteModelError`,
  /// `URLError`, or `CancellationError`) suitable for utilities such as `ModelDiscoveryClient`.
  func toRemoteError() -> any Error {
    switch classification {
    case .remote(let error):
      return error
    case .cancelled:
      return CancellationError()
    case .rateLimited(_, let retryAfter, let code, let msg):
      return RemoteModelError.httpError(
        statusCode: statusCode ?? 429,
        providerCode: code ?? providerCode,
        retryAfter: retryAfter,
        message: msg,
      )
    case .timeout:
      return URLError(.timedOut)
    case .guardrailViolation(let code, let msg):
      return RemoteModelError.httpError(
        statusCode: statusCode ?? 400,
        providerCode: code ?? providerCode,
        message: msg,
      )
    case .contextSizeExceeded(_, _, let msg):
      return RemoteModelError.httpError(
        statusCode: statusCode ?? 400,
        providerCode: providerCode,
        message: msg,
      )
    }
  }
}

/// Deep shared HTTP execution module unifying sanitized outbound observation, pre-first-byte
/// retry arbitration, frame-level SSE parsing and idle watchdogs, bounded reads, and wire error
/// decoding across all remote protocols and model discovery.
struct RemoteHTTPClient: Sendable {
  enum DeliveryMode: Sendable, Equatable {
    case sseWithJSONFallback
    case buffered
  }

  static let maxErrorBodyBytes = 65_536
  static let maxJSONFallbackBodyBytes = 16 * 1024 * 1024

  let transport: any HTTPTransport
  let retryPolicy: RetryPolicy
  let outboundRequestObserver: OutboundRequestObserver?
  let clock: RemoteHTTPClientClock

  init(
    transport: any HTTPTransport = URLSessionHTTPTransport.shared,
    retryPolicy: RetryPolicy = .default,
    outboundRequestObserver: OutboundRequestObserver? = nil,
    clock: RemoteHTTPClientClock = .live,
  ) {
    self.transport = transport
    self.retryPolicy = retryPolicy
    self.outboundRequestObserver = outboundRequestObserver
    self.clock = clock
  }

  /// Executes a unary HTTP request with sanitized observation, pre-first-byte retries, and
  /// bounded non-2xx error decoding.
  func data(
    for request: HTTPRequest,
    hasImageAttachments: Bool = false,
  ) async throws -> HTTPResponse {
    var attemptIndex = 0
    while true {
      try Task.checkCancellation()
      observe(request: request, hasImageAttachments: hasImageAttachments)

      let failure: RemoteHTTPFailure
      do {
        let response = try await transport.data(for: request)
        try Task.checkCancellation()

        if (200...299).contains(response.statusCode) {
          return response
        }

        let boundedBody =
          response.body.count > Self.maxErrorBodyBytes
          ? Data(response.body.prefix(Self.maxErrorBodyBytes))
          : response.body
        failure = Self.decodeHTTPFailure(
          statusCode: response.statusCode,
          headers: response.headers,
          body: boundedBody,
          hadCommittedOutput: false,
          now: clock.now(),
        )
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        if Task.isCancelled {
          throw CancellationError()
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
          throw CancellationError()
        }
        failure = Self.classifyTransportFailure(error, hadCommittedOutput: false)
      }

      guard
        let delay = retryDelay(
          for: failure,
          attemptIndex: attemptIndex,
          isCommitted: false,
        )
      else {
        throw failure
      }

      attemptIndex += 1
      if delay > .zero {
        try await clock.sleep(delay)
      }
    }
  }

  /// Executes a streaming or buffered HTTP request with sanitized observation, frame-level SSE
  /// parsing and idle watchdog enforcement, pre-first-byte retry arbitration, and deterministic
  /// cancellation cleanup.
  func stream<Result>(
    _ request: HTTPRequest,
    mode: DeliveryMode = .sseWithJSONFallback,
    hasImageAttachments: Bool = false,
    initiallyCommitted: Bool = false,
    consume: (RemoteHTTPDelivery, RemoteHTTPAttempt) async throws -> Result,
  ) async throws -> Result {
    var hasCommittedOutput = initiallyCommitted
    let idleTimeout = request.sseIdleTimeout
    var forwardedRequest = request
    forwardedRequest.sseIdleTimeout = nil

    var attemptIndex = 0
    while true {
      try Task.checkCancellation()
      observe(request: request, hasImageAttachments: hasImageAttachments)

      let attempt = RemoteHTTPAttempt(
        attemptIndex: attemptIndex,
        initiallyCommitted: hasCommittedOutput,
        now: clock.now,
      )

      let failure: RemoteHTTPFailure
      do {
        switch mode {
        case .buffered:
          return try await performBufferedAttempt(
            forwardedRequest: forwardedRequest,
            attempt: attempt,
            consume: consume,
          )
        case .sseWithJSONFallback:
          return try await performStreamingAttempt(
            forwardedRequest: forwardedRequest,
            idleTimeout: idleTimeout,
            attempt: attempt,
            consume: consume,
          )
        }
      } catch is CancellationError {
        throw CancellationError()
      } catch var caughtFailure as RemoteHTTPFailure {
        if Task.isCancelled {
          throw CancellationError()
        }
        hasCommittedOutput = hasCommittedOutput || attempt.isCommitted
        caughtFailure.hadCommittedOutput = hasCommittedOutput
        failure = caughtFailure
      } catch {
        if Task.isCancelled {
          throw CancellationError()
        }
        throw error
      }

      guard
        let delay = retryDelay(
          for: failure,
          attemptIndex: attemptIndex,
          isCommitted: hasCommittedOutput,
        )
      else {
        throw failure
      }

      attemptIndex += 1
      if delay > .zero {
        try await clock.sleep(delay)
      }
    }
  }

  // MARK: - Attempt Execution

  private func performBufferedAttempt<Result>(
    forwardedRequest: HTTPRequest,
    attempt: RemoteHTTPAttempt,
    consume: (RemoteHTTPDelivery, RemoteHTTPAttempt) async throws -> Result,
  ) async throws -> Result {
    let response: HTTPResponse
    do {
      response = try await transport.data(for: forwardedRequest)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      if Task.isCancelled {
        throw CancellationError()
      }
      if let urlError = error as? URLError, urlError.code == .cancelled {
        throw CancellationError()
      }
      throw Self.classifyTransportFailure(error, hadCommittedOutput: attempt.isCommitted)
    }

    try Task.checkCancellation()

    guard (200...299).contains(response.statusCode) else {
      let boundedBody =
        response.body.count > Self.maxErrorBodyBytes
        ? Data(response.body.prefix(Self.maxErrorBodyBytes))
        : response.body
      throw Self.decodeHTTPFailure(
        statusCode: response.statusCode,
        headers: response.headers,
        body: boundedBody,
        hadCommittedOutput: attempt.isCommitted,
        now: clock.now(),
      )
    }

    return try await consume(.buffered(response), attempt)
  }

  private func performStreamingAttempt<Result>(
    forwardedRequest: HTTPRequest,
    idleTimeout: Duration?,
    attempt: RemoteHTTPAttempt,
    consume: (RemoteHTTPDelivery, RemoteHTTPAttempt) async throws -> Result,
  ) async throws -> Result {
    let streamResponse: HTTPStreamResponse
    do {
      streamResponse = try await transport.stream(for: forwardedRequest)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      if Task.isCancelled {
        throw CancellationError()
      }
      if let urlError = error as? URLError, urlError.code == .cancelled {
        throw CancellationError()
      }
      throw Self.classifyTransportFailure(error, hadCommittedOutput: attempt.isCommitted)
    }

    if Task.isCancelled {
      streamResponse.cancel()
      throw CancellationError()
    }

    guard (200...299).contains(streamResponse.statusCode) else {
      let errorBody = try await collectBoundedBody(
        from: streamResponse,
        maxBytes: Self.maxErrorBodyBytes,
        hadCommittedOutput: attempt.isCommitted,
      )
      throw Self.decodeHTTPFailure(
        statusCode: streamResponse.statusCode,
        headers: streamResponse.headers,
        body: errorBody,
        hadCommittedOutput: attempt.isCommitted,
        now: clock.now(),
      )
    }

    let contentType = streamResponse.headers["content-type"]?.lowercased() ?? ""
    if contentType.contains("application/json") && !contentType.contains("event-stream") {
      let body = try await collectBoundedBody(
        from: streamResponse,
        maxBytes: Self.maxJSONFallbackBodyBytes,
        hadCommittedOutput: attempt.isCommitted,
      )
      let buffered = HTTPResponse(
        statusCode: streamResponse.statusCode,
        headers: streamResponse.headers,
        body: body,
        finalURL: streamResponse.finalURL,
      )
      return try await consume(.buffered(buffered), attempt)
    }

    return try await performSSEDelivery(
      streamResponse: streamResponse,
      idleTimeout: idleTimeout,
      attempt: attempt,
      consume: consume,
    )
  }

  private func collectBoundedBody(
    from streamResponse: HTTPStreamResponse,
    maxBytes: Int,
    hadCommittedOutput: Bool,
  ) async throws -> Data {
    do {
      let body = try await withTaskCancellationHandler {
        try await streamResponse.collectBoundedBody(maxBytes: maxBytes)
      } onCancel: {
        streamResponse.cancel()
      }
      try Task.checkCancellation()
      return body
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      if Task.isCancelled {
        throw CancellationError()
      }
      if let urlError = error as? URLError, urlError.code == .cancelled {
        throw CancellationError()
      }
      throw Self.classifyTransportFailure(error, hadCommittedOutput: hadCommittedOutput)
    }
  }

  // MARK: - Observation & Retry Arbitration

  private func observe(request: HTTPRequest, hasImageAttachments: Bool) {
    guard let observer = outboundRequestObserver else { return }
    observer(OutboundRequestSnapshot.sanitized(from: request, hasImageAttachments: hasImageAttachments))
  }

  private func retryDelay(
    for failure: RemoteHTTPFailure,
    attemptIndex: Int,
    isCommitted: Bool,
  ) -> Duration? {
    guard !isCommitted, attemptIndex < retryPolicy.maxRetries else {
      return nil
    }

    if case .cancelled = failure.classification {
      return nil
    }
    if case .remote(.quotaExceeded) = failure.classification {
      return nil
    }
    if failure.shouldRetryHeader == false {
      return nil
    }

    let allowed = failure.shouldRetryHeader ?? failure.classification.isRetryable
    guard allowed else {
      return nil
    }

    if let serverWait = failure.classification.retryAfter {
      if serverWait > retryPolicy.longestServerWait {
        return nil
      }
      return serverWait
    }

    return computedBackoff(attempt: attemptIndex)
  }

  private func computedBackoff(attempt: Int) -> Duration {
    guard retryPolicy.initialDelay > .zero, retryPolicy.maxDelay > .zero else {
      return .zero
    }
    let baseSeconds = retryPolicy.initialDelay.secondsDouble * pow(2.0, Double(attempt))
    let cappedSeconds = min(baseSeconds, retryPolicy.maxDelay.secondsDouble)
    let jitterMultiplier: Double
    if retryPolicy.jitterFactor > 0 {
      let unit = min(max(0.0, clock.randomUnit()), 1.0)
      jitterMultiplier = (1.0 - retryPolicy.jitterFactor) + (2.0 * retryPolicy.jitterFactor * unit)
    } else {
      jitterMultiplier = 1.0
    }
    return Duration.fromSeconds(max(0.0, cappedSeconds * jitterMultiplier))
  }
}

extension Duration {
  var secondsDouble: Double {
    let (seconds, attoseconds) = components
    return Double(seconds) + (Double(attoseconds) / 1e18)
  }

  static func fromSeconds(_ seconds: Double) -> Duration {
    guard seconds.isFinite, seconds > 0 else { return .zero }
    // Bound well below Int64.max (~9.22e18, where Double(Int64.max) rounds up to 2^63 and traps)
    // while staying far above any practical retry cap (~31.7 million years).
    let maxSafeSeconds = 1e15
    if seconds >= maxSafeSeconds {
      return Duration(secondsComponent: Int64(maxSafeSeconds), attosecondsComponent: 0)
    }
    let wholeSeconds = Int64(seconds.rounded(.towardZero))
    let fractional = max(0.0, seconds - Double(wholeSeconds))
    let attoseconds = Int64((fractional * 1e18).rounded())
    if attoseconds >= 1_000_000_000_000_000_000 {
      return Duration(secondsComponent: wholeSeconds + 1, attosecondsComponent: 0)
    }
    return Duration(secondsComponent: wholeSeconds, attosecondsComponent: attoseconds)
  }
}
