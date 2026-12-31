package import Foundation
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

package struct BufferedHTTPResponse: Sendable {
  package let statusCode: Int
  package let body: Data
  package let finalURL: URL

  package init(statusCode: Int, body: Data, finalURL: URL) {
    self.statusCode = statusCode
    self.body = body
    self.finalURL = finalURL
  }
}

/// Payload delivered to a `RemoteHTTPClient.stream` consumer closure.
package enum RemoteHTTPDelivery: Sendable {
  case sse(AsyncThrowingStream<SSEEvent, any Error>)
  case buffered(BufferedHTTPResponse)

  package var isSSE: Bool {
    if case .sse = self {
      return true
    }
    return false
  }
}

/// Per-attempt state passed to a `RemoteHTTPClient.stream` consumer closure.
package final class RemoteHTTPAttempt: Sendable {
  private struct State: Sendable {
    var isCommitted: Bool
    var responseStatusCode: Int?
    var responseHeaders: HTTPHeaders
    var lifetime: HTTPResponse.Lifetime?
  }

  package let attemptIndex: Int
  private let errorFamily: WireErrorFamily
  private let state: Mutex<State>
  private let now: @Sendable () -> Date
  private let sensitiveValues: [String]

  init(
    request: HTTPRequest,
    attemptIndex: Int,
    errorFamily: WireErrorFamily,
    initiallyCommitted: Bool,
    now: @escaping @Sendable () -> Date,
  ) {
    self.attemptIndex = attemptIndex
    self.errorFamily = errorFamily
    self.state = Mutex(State(isCommitted: initiallyCommitted, responseHeaders: HTTPHeaders()))
    self.now = now
    var values: [String] = []
    for (name, value) in request.headers where request.sensitiveHeaderNames.contains(name.lowercased()) {
      guard !value.isEmpty else { continue }
      values.append(value)
      // Services often echo just the token, without the Authorization scheme.
      if name.lowercased() == "authorization", let space = value.firstIndex(of: " ") {
        let token = value[value.index(after: space)...].trimmingCharacters(in: .whitespaces)
        if !token.isEmpty { values.append(token) }
      }
    }
    sensitiveValues = values.sorted { $0.utf8.count > $1.utf8.count }
  }

  package func redact(_ diagnostic: String) -> String {
    var safe = EndpointURLResolver.redactingURLs(in: diagnostic)
    for value in sensitiveValues {
      safe = safe.replacingOccurrences(of: value, with: "<redacted>", options: .literal)
    }
    return safe
  }

  func transportError(_ error: any Error) -> any Error {
    if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
      return CancellationError()
    }
    return RemoteHTTPClient.classifyTransportFailure(error, hadCommittedOutput: isCommitted, redact: redact)
  }

  package var isCommitted: Bool {
    state.withLock(\.isCommitted)
  }

  package var responseStatusCode: Int? {
    state.withLock(\.responseStatusCode)
  }

  /// Irreversibly marks that caller-visible output has been committed, disabling further retries.
  package func markCommitted() {
    state.withLock { $0.isCommitted = true }
  }

  /// Keep the cancellation signal through decoding and delivery, not the response body.
  func recordResponse(_ response: HTTPResponse) {
    state.withLock {
      $0.responseStatusCode = response.statusCode
      $0.responseHeaders = response.headers
      $0.lifetime = response.lifetime
    }
  }

  package func checkCancellation() throws {
    if let lifetime = state.withLock(\.lifetime) {
      try lifetime.checkCancellation()
    } else {
      try Task.checkCancellation()
    }
  }

  func applyRetryHints(to failure: inout RemoteHTTPFailure) {
    let headers = state.withLock { $0.responseHeaders }
    failure.shouldRetryHeader = failure.shouldRetryHeader ?? RemoteHTTPClient.parseShouldRetryHeader(headers)
    failure.serverWait =
      failure.serverWait ?? failure.classification.retryAfter
      ?? RemoteHTTPClient.extractRetryAfter(headers: headers, rpcRetryDelay: nil, now: now())
  }

  /// Decodes an embedded JSON error object into a `RemoteHTTPFailure` carrying the client's
  /// protocol family, current clock timestamp, 2xx response headers, and commitment state.
  package func decodeEmbeddedError(from payload: JSONObject) -> RemoteHTTPFailure {
    let snapshot = state.withLock { $0 }
    var failure = RemoteHTTPClient.decodeEmbeddedError(
      from: payload,
      headers: snapshot.responseHeaders,
      now: now(),
      errorFamily: errorFamily,
      redact: redact,
    )
    failure.hadCommittedOutput = snapshot.isCommitted
    return failure
  }
}

/// Structured HTTP, transport, timeout, or embedded-stream failure produced by `RemoteHTTPClient`.
package struct RemoteHTTPFailure: Error, Sendable, Equatable {
  package var classification: WireErrorClassification
  package var statusCode: Int?
  package var providerCode: String?
  package var message: String
  package var rawBody: Data?
  package var hadCommittedOutput: Bool
  package var shouldRetryHeader: Bool?
  // A server override can permit retries even for classifications without a retryAfter field.
  package var serverWait: Duration?
  /// Original non-`RemoteModelError` transport failure (for example, `URLError` or a custom
  /// `HTTPTransport` error) preserved for model discovery.
  package var underlyingTransportError: (any Error)?

  package init(
    classification: WireErrorClassification,
    statusCode: Int? = nil,
    providerCode: String? = nil,
    message: String,
    rawBody: Data? = nil,
    hadCommittedOutput: Bool = false,
    shouldRetryHeader: Bool? = nil,
    serverWait: Duration? = nil,
    underlyingTransportError: (any Error)? = nil,
  ) {
    self.classification = classification
    self.statusCode = statusCode
    self.providerCode = providerCode
    self.message = message
    self.rawBody = rawBody
    self.hadCommittedOutput = hadCommittedOutput
    self.shouldRetryHeader = shouldRetryHeader
    self.serverWait = serverWait
    self.underlyingTransportError = underlyingTransportError
  }

  package static func == (lhs: RemoteHTTPFailure, rhs: RemoteHTTPFailure) -> Bool {
    lhs.classification == rhs.classification
      && lhs.statusCode == rhs.statusCode
      && lhs.providerCode == rhs.providerCode
      && lhs.message == rhs.message
      && lhs.rawBody == rhs.rawBody
      && lhs.hadCommittedOutput == rhs.hadCommittedOutput
      && lhs.shouldRetryHeader == rhs.shouldRetryHeader
      && lhs.serverWait == rhs.serverWait
  }

  /// Converts this failure into a `FoundationModels`-independent caller error (`RemoteModelError`,
  /// `URLError`, custom transport error, or `CancellationError`) suitable for model discovery.
  package func toRemoteError() -> any Error {
    if case .cancelled = classification {
      return CancellationError()
    }
    if let underlyingTransportError {
      return underlyingTransportError
    }
    func statusOrProviderError(
      embeddedStatus: Int?,
      code: String? = nil,
      retryAfter: Duration? = nil,
      message: String,
    ) -> RemoteModelError {
      let resolvedCode = code ?? providerCode
      if let resolved = statusCode ?? embeddedStatus {
        return .httpError(
          statusCode: resolved, providerCode: resolvedCode, retryAfter: retryAfter ?? serverWait, message: message,
        )
      }
      return .providerError(providerCode: resolvedCode, message: message)
    }

    switch classification {
    case .remote(let error):
      return error
    case .cancelled:
      return CancellationError()
    case .rateLimited(let embeddedStatus, _, let retryAfter, let code, let msg):
      return statusOrProviderError(embeddedStatus: embeddedStatus, code: code, retryAfter: retryAfter, message: msg)
    case .timeout(let timeoutStatus, let retryAfter, let code, let msg):
      if let resolved = statusCode ?? timeoutStatus {
        if (500...599).contains(resolved) {
          return RemoteModelError.serverError(
            statusCode: resolved,
            providerCode: code ?? providerCode,
            retryAfter: retryAfter,
            message: msg,
          )
        }
        if resolved == 408 {
          return RemoteModelError.httpError(
            statusCode: resolved,
            providerCode: code ?? providerCode,
            retryAfter: retryAfter,
            message: msg,
          )
        }
      }
      return URLError(.timedOut)
    case .guardrailViolation(let embeddedStatus, let code, let msg):
      return statusOrProviderError(embeddedStatus: embeddedStatus, code: code, message: msg)
    case .contextSizeExceeded(let embeddedStatus, _, _, let msg):
      return statusOrProviderError(embeddedStatus: embeddedStatus, message: msg)
    }
  }
}

/// Shared HTTP execution, retry arbitration, SSE framing, bounded reads, and wire errors.
package struct RemoteHTTPClient: Sendable {
  package enum DeliveryMode: Sendable, Equatable {
    case sseWithJSONFallback
    case buffered
  }

  package static let maxErrorBodyBytes = 65_536
  package static let maxJSONFallbackBodyBytes = 16 * 1024 * 1024

  package let transport: any HTTPTransport
  package let retryPolicy: RetryPolicy
  let errorFamily: WireErrorFamily
  let clock: RemoteHTTPClientClock

  package init(
    transport: any HTTPTransport = HTTPTransports.shared,
    retryPolicy: RetryPolicy = .default,
    errorFamily: WireErrorFamily = .openAI,
  ) {
    self.init(transport: transport, retryPolicy: retryPolicy, errorFamily: errorFamily, clock: .live)
  }

  init(
    transport: any HTTPTransport = HTTPTransports.shared,
    retryPolicy: RetryPolicy = .default,
    errorFamily: WireErrorFamily = .openAI,
    clock: RemoteHTTPClientClock,
  ) {
    self.transport = transport
    self.retryPolicy = retryPolicy
    self.errorFamily = errorFamily
    self.clock = clock
  }

  package func data(for request: HTTPRequest) async throws -> BufferedHTTPResponse {
    try await stream(request, mode: .buffered) { delivery, _ in
      guard case .buffered(let response) = delivery else {
        preconditionFailure("Buffered delivery mode must always yield `.buffered`.")
      }
      return response
    }
  }

  /// Executes a streaming or buffered HTTP request with frame-level SSE
  /// parsing and idle watchdog enforcement, pre-commit retry arbitration, and deterministic
  /// cancellation cleanup.
  package func stream<Result>(
    _ request: HTTPRequest,
    mode: DeliveryMode = .sseWithJSONFallback,
    sseIdleTimeout: Duration? = nil,
    initiallyCommitted: Bool = false,
    consume: (RemoteHTTPDelivery, RemoteHTTPAttempt) async throws -> Result,
  ) async throws -> Result {
    var hasCommittedOutput = initiallyCommitted

    var attemptIndex = 0
    while true {
      try Task.checkCancellation()
      let attempt = RemoteHTTPAttempt(
        request: request,
        attemptIndex: attemptIndex,
        errorFamily: errorFamily,
        initiallyCommitted: hasCommittedOutput,
        now: clock.now,
      )

      let failure: RemoteHTTPFailure
      do {
        let result = try await performAttempt(
          request, mode: mode, idleTimeout: sseIdleTimeout, attempt: attempt, consume: consume,
        )
        try attempt.checkCancellation()
        return result
      } catch is CancellationError {
        throw CancellationError()
      } catch var caughtFailure as RemoteHTTPFailure {
        try attempt.checkCancellation()
        hasCommittedOutput = hasCommittedOutput || attempt.isCommitted
        caughtFailure.hadCommittedOutput = hasCommittedOutput
        attempt.applyRetryHints(to: &caughtFailure)
        failure = caughtFailure
      } catch {
        try attempt.checkCancellation()
        if let remote = error as? RemoteModelError {
          throw remote.redactingDetails(attempt.redact)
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

  private func performAttempt<Result>(
    _ request: HTTPRequest,
    mode: DeliveryMode,
    idleTimeout: Duration?,
    attempt: RemoteHTTPAttempt,
    consume: (RemoteHTTPDelivery, RemoteHTTPAttempt) async throws -> Result,
  ) async throws -> Result {
    let streamResponse: HTTPResponse
    do {
      streamResponse = try await transport.send(request)
    } catch {
      throw attempt.transportError(error)
    }

    if Task.isCancelled {
      streamResponse.cancel()
      throw CancellationError()
    }

    attempt.recordResponse(streamResponse)
    let contentType = streamResponse.headers["content-type"]?.lowercased() ?? ""
    let isJSON =
      (contentType.contains("application/json") || contentType.contains("+json"))
      && !contentType.contains("event-stream")
    if (200...299).contains(streamResponse.statusCode), mode == .sseWithJSONFallback, !isJSON {
      return try await performSSEDelivery(
        streamResponse: streamResponse,
        idleTimeout: idleTimeout,
        attempt: attempt,
        consume: consume,
      )
    }

    let body = try await collectBoundedBody(
      from: streamResponse,
      successLimit: mode == .buffered ? .max : Self.maxJSONFallbackBodyBytes,
      attempt: attempt,
    )
    let buffered = BufferedHTTPResponse(
      statusCode: streamResponse.statusCode, body: body, finalURL: streamResponse.finalURL ?? request.url,
    )
    return try await consume(.buffered(buffered), attempt)
  }

  private func collectBoundedBody(
    from streamResponse: HTTPResponse,
    successLimit: Int,
    attempt: RemoteHTTPAttempt,
  ) async throws -> Data {
    let success = (200...299).contains(streamResponse.statusCode)
    let maxBytes = success ? successLimit : Self.maxErrorBodyBytes
    var body = Data()
    do {
      try await withTaskCancellationHandler {
        defer { streamResponse.lifetime.stop() }
        for try await chunk in streamResponse.chunks {
          try Task.checkCancellation()
          body.append(chunk.prefix(maxBytes - body.count))
          if body.count == maxBytes { break }
        }
      } onCancel: {
        streamResponse.cancel()
      }
    } catch {
      try streamResponse.lifetime.checkCancellation()
      let mapped = attempt.transportError(error)
      guard let failure = mapped as? RemoteHTTPFailure else { throw mapped }
      if case .cancelled = failure.classification { throw CancellationError() }
      if success { throw failure }
      // On HTTP failure, the status and retry headers still apply to an interrupted body.
    }
    try streamResponse.lifetime.checkCancellation()
    guard success else {
      throw Self.decodeHTTPFailure(
        statusCode: streamResponse.statusCode,
        headers: streamResponse.headers,
        body: body,
        hadCommittedOutput: attempt.isCommitted,
        now: clock.now(),
        errorFamily: errorFamily,
        redact: attempt.redact,
      )
    }
    return body
  }

  // MARK: - Retry Arbitration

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

    let allowed: Bool
    if failure.shouldRetryHeader == true, failure.statusCode != nil {
      allowed = true
    } else {
      allowed = failure.classification.isRetryable
    }
    guard allowed else {
      return nil
    }

    if let serverWait = failure.serverWait {
      if serverWait > retryPolicy.longestServerWait {
        return nil
      }
      return serverWait
    }

    return computedBackoff(attempt: attemptIndex)
  }

  private func computedBackoff(attempt: Int) -> Duration {
    let seconds = min(0.5 * pow(2.0, Double(attempt)), 8.0)
    let unit = min(max(0.0, clock.randomUnit()), 1.0)
    return Duration.fromSeconds(seconds * (0.75 + 0.5 * unit))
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
