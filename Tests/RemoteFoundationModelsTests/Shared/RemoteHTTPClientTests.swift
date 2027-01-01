import Foundation
import FoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

@testable import RemoteFoundationModelsCore

private struct SampleDomainError: Error, Equatable, Sendable {
  var code: String
}

/// Deterministic virtual clock for `RemoteHTTPClient` retry, `Date`, and SSE watchdog tests.
private final class VirtualHTTPClock: Sendable {
  private struct State: Sendable {
    var baseInstant: ContinuousClock.Instant
    var elapsed: Duration = .zero
    var fixedDate: Date
    var randomValue: Double
    var maxWatchdogPollInterval: Duration
    var retrySleeps: [Duration] = []
    var watchdogSleeps: [Duration] = []
    var pendingWatchdogWaiters: [UUID: (deadline: Duration, continuation: CheckedContinuation<Void, any Error>)] = [:]
    var sleepCountWaiters: [UUID: (targetCount: Int, continuation: CheckedContinuation<Void, Never>)] = [:]
  }

  private let state: Mutex<State>

  init(
    fixedDate: Date = Date(timeIntervalSince1970: 1_770_000_000),
    randomValue: Double = 0.5,
    maxWatchdogPollInterval: Duration = .milliseconds(50),
  ) {
    self.state = Mutex(
      State(
        baseInstant: ContinuousClock.now,
        fixedDate: fixedDate,
        randomValue: randomValue,
        maxWatchdogPollInterval: maxWatchdogPollInterval,
      ))
  }

  var clock: RemoteHTTPClientClock {
    RemoteHTTPClientClock(
      sleep: { [self] duration in
        try Task.checkCancellation()
        state.withLock { $0.retrySleeps.append(duration) }
      },
      now: { [self] in
        state.withLock { $0.fixedDate }
      },
      randomUnit: { [self] in
        state.withLock { $0.randomValue }
      },
      monotonicNow: { [self] in
        state.withLock { $0.baseInstant.advanced(by: $0.elapsed) }
      },
      watchdogSleep: { [self] duration in
        try await sleepWatchdog(for: duration)
      },
      maxWatchdogPollInterval: state.withLock { $0.maxWatchdogPollInterval },
    )
  }

  var retrySleeps: [Duration] {
    state.withLock { $0.retrySleeps }
  }

  var watchdogSleeps: [Duration] {
    state.withLock { $0.watchdogSleeps }
  }

  func setRandomValue(_ value: Double) {
    state.withLock { $0.randomValue = value }
  }

  func resetRetrySleeps() {
    state.withLock { $0.retrySleeps.removeAll() }
  }

  func waitForWatchdogSleep(count: Int = 1) async {
    let waiterID = UUID()
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let alreadyReached = state.withLock { state -> Bool in
        if state.watchdogSleeps.count >= count {
          return true
        }
        state.sleepCountWaiters[waiterID] = (count, continuation)
        return false
      }
      if alreadyReached {
        continuation.resume()
      }
    }
  }

  func advance(by delta: Duration) {
    let toResume: [CheckedContinuation<Void, any Error>] = state.withLock { state in
      state.elapsed += delta
      var ready: [CheckedContinuation<Void, any Error>] = []
      for (id, entry) in state.pendingWatchdogWaiters where entry.deadline <= state.elapsed {
        ready.append(entry.continuation)
        state.pendingWatchdogWaiters.removeValue(forKey: id)
      }
      return ready
    }
    for continuation in toResume {
      continuation.resume()
    }
  }

  private func sleepWatchdog(for duration: Duration) async throws {
    try Task.checkCancellation()
    let waiterID = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let registration: (cancelled: Bool, countWaiters: [CheckedContinuation<Void, Never>]) = state.withLock {
          state in
          if Task.isCancelled {
            return (true, [])
          }
          state.watchdogSleeps.append(duration)
          let currentCount = state.watchdogSleeps.count
          var satisfied: [CheckedContinuation<Void, Never>] = []
          for (id, entry) in state.sleepCountWaiters where currentCount >= entry.targetCount {
            satisfied.append(entry.continuation)
            state.sleepCountWaiters.removeValue(forKey: id)
          }
          state.pendingWatchdogWaiters[waiterID] = (state.elapsed + duration, continuation)
          return (false, satisfied)
        }
        if registration.cancelled {
          continuation.resume(throwing: CancellationError())
          return
        }
        for waiter in registration.countWaiters {
          waiter.resume()
        }
      }
    } onCancel: { [self] in
      let pending = state.withLock { $0.pendingWatchdogWaiters.removeValue(forKey: waiterID) }
      pending?.continuation.resume(throwing: CancellationError())
    }
  }
}

private func makeRequest(
  url: String = "https://api.example.com/v1/responses",
  method: String = "POST",
  headers: [String: String] = ["Content-Type": "application/json"],
  body: Data? = Data("{}".utf8),
  timeout: Duration = .seconds(30),
  sensitiveHeaderNames: Set<String> = [],
) -> HTTPRequest {
  HTTPRequest(
    method: method,
    url: URL(string: url)!,
    headers: headers,
    body: body,
    timeout: timeout,
    sensitiveHeaderNames: sensitiveHeaderNames,
  )
}

@Suite("RemoteHTTPClient Deep Module")
struct RemoteHTTPClientTests {
  // MARK: - RetryPolicy Public Defaults

  @Test("RetryPolicy and ExecutionPolicy expose documented defaults, clamp invalid inputs, and round-trip Codable")
  func retryPolicyPublicDefaultsAndClamping() throws {
    let policy = RetryPolicy.default
    #expect(policy.maxRetries == 2)
    #expect(policy.longestServerWait == .seconds(30))

    #expect(RetryPolicy.disabled.maxRetries == 0)

    let clampedLow = RetryPolicy(maxRetries: -5, longestServerWait: .seconds(-1))
    #expect(clampedLow.maxRetries == 0)
    #expect(clampedLow.longestServerWait == .zero)

    // ExecutionPolicy Codable round-trips and clamps invalid decoded bounds.
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    for policy in [
      ExecutionPolicy.default,
      ExecutionPolicy(requestTimeout: .seconds(45), sseIdleTimeout: nil, retryPolicy: .disabled),
    ] {
      let encoded = try encoder.encode(policy)
      #expect(try decoder.decode(ExecutionPolicy.self, from: encoded) == policy)
    }

    let rawNegative = try encoder.encode(
      RawExecutionPolicy(
        requestTimeout: .seconds(-5),
        sseIdleTimeout: .seconds(0),
        retryPolicy: RawRetryPolicy(maxRetries: -3, longestServerWait: .seconds(-2)),
      ))
    let decodedClamped = try decoder.decode(ExecutionPolicy.self, from: rawNegative)
    #expect(decodedClamped.requestTimeout == .zero)
    #expect(decodedClamped.sseIdleTimeout == nil)
    #expect(decodedClamped.retryPolicy == RetryPolicy(maxRetries: 0, longestServerWait: .zero))
  }

  private struct RawRetryPolicy: Encodable {
    let maxRetries: Int
    let longestServerWait: Duration
  }

  private struct RawExecutionPolicy: Encodable {
    let requestTimeout: Duration
    let sseIdleTimeout: Duration?
    let retryPolicy: RawRetryPolicy
  }

  // MARK: - Pre-commit Retry

  @Test("Retries transient 503 up to maxRetries with exponential backoff and jitter")
  func retriesTransientFailuresWithBackoff() async throws {
    let virtualClock = VirtualHTTPClock(randomValue: 0.5)
    let transport = StubHTTPTransport([
      .json(statusCode: 503, body: #"{"error":{"code":"service_unavailable","message":"Outage 1"}}"#),
      .json(statusCode: 503, body: #"{"error":{"code":"service_unavailable","message":"Outage 2"}}"#),
      .json(statusCode: 200, body: #"{"ok":true}"#),
    ])

    let client = RemoteHTTPClient(transport: transport, clock: virtualClock.clock)
    let response = try await client.data(for: makeRequest())
    #expect(response.statusCode == 200)
    #expect(transport.recordedRequests.count == 3)
    #expect(virtualClock.retrySleeps == [.milliseconds(500), .seconds(1)])

    let jitterClock = VirtualHTTPClock(randomValue: 0.0)
    let jitterTransport = StubHTTPTransport(
      Array(repeating: .json(statusCode: 503, body: #"{"error":{"message":"Busy"}}"#), count: 6)
        + [.json(body: #"{"ok":true}"#)])
    let jitterClient = RemoteHTTPClient(
      transport: jitterTransport,
      retryPolicy: RetryPolicy(maxRetries: 6),
      clock: jitterClock.clock,
    )
    _ = try await jitterClient.data(for: makeRequest())
    #expect(
      jitterClock.retrySleeps == [
        .milliseconds(375), .milliseconds(750), .milliseconds(1500),
        .seconds(3), .seconds(6), .seconds(6),
      ])
  }

  @Test(
    "Honors x-should-retry header, and NEVER retries quotaExceeded or CancellationError even with x-should-retry: true")
  func honorsShouldRetryAndProtectsNonRetryableInvariants() async {
    let virtualClock = VirtualHTTPClock()

    // 1. x-should-retry: false overrides 503
    let t1 = StubHTTPTransport([
      .json(statusCode: 503, headers: ["x-should-retry": "false"], body: #"{"error":{"message":"Do not retry"}}"#)
    ])
    let c1 = RemoteHTTPClient(transport: t1, retryPolicy: .default, clock: virtualClock.clock)
    do {
      _ = try await c1.data(for: makeRequest())
      Issue.record("Expected throw")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.shouldRetryHeader == false)
      #expect(failure.statusCode == 503)
    } catch {
      Issue.record("Expected RemoteHTTPFailure, got \(error)")
    }
    #expect(t1.recordedRequests.count == 1)

    // 2. x-should-retry: true overrides non-retryable 400
    let t2 = StubHTTPTransport([
      .json(statusCode: 400, headers: ["x-should-retry": "true"], body: #"{"error":{"message":"Retry once"}}"#),
      .json(statusCode: 200, body: #"{"ok":true}"#),
    ])
    let c2 = RemoteHTTPClient(transport: t2, retryPolicy: .default, clock: virtualClock.clock)
    do {
      let ok = try await c2.data(for: makeRequest())
      #expect(ok.statusCode == 200)
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
    #expect(t2.recordedRequests.count == 2)

    // 3. quotaExceeded (HTTP 402 and 429) is NEVER retried even with x-should-retry: true
    virtualClock.resetRetrySleeps()
    for status in [402, 429] {
      let tQuota = StubHTTPTransport([
        .json(
          statusCode: status,
          headers: ["x-should-retry": "true"],
          body: #"{"error":{"code":"insufficient_quota","message":"No credits"}}"#,
        )
      ])
      let cQuota = RemoteHTTPClient(transport: tQuota, retryPolicy: .default, clock: virtualClock.clock)
      do {
        _ = try await cQuota.data(for: makeRequest())
        Issue.record("Expected quotaExceeded failure for HTTP \(status)")
      } catch let failure as RemoteHTTPFailure {
        if case .remote(.quotaExceeded(let code, _, _)) = failure.classification {
          #expect(code == status)
        } else {
          Issue.record("Expected quotaExceeded, got \(failure.classification)")
        }
      } catch {
        Issue.record("Expected RemoteHTTPFailure, got \(error)")
      }
      #expect(tQuota.recordedRequests.count == 1)
    }

    // 4. CancellationError and HTTP 499 cancelled (even with x-should-retry: true) are NEVER retried
    let tCancel = StubHTTPTransport([.error(CancellationError())])
    let cCancel = RemoteHTTPClient(transport: tCancel, retryPolicy: .default, clock: virtualClock.clock)
    do {
      _ = try await cCancel.data(for: makeRequest())
      Issue.record("Expected CancellationError")
    } catch is CancellationError {
      // expected
    } catch {
      Issue.record("Expected CancellationError, got \(error)")
    }
    #expect(tCancel.recordedRequests.count == 1)

    let t499 = StubHTTPTransport([
      .json(
        statusCode: 499,
        headers: ["x-should-retry": "true"],
        body: #"{"error":{"code":"cancelled","message":"Client closed"}}"#,
      )
    ])
    let c499 = RemoteHTTPClient(transport: t499, retryPolicy: .default, clock: virtualClock.clock)
    do {
      _ = try await c499.data(for: makeRequest())
      Issue.record("Expected HTTP 499 failure")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.classification == .cancelled)
      #expect(failure.toFoundationModelsError() is CancellationError)
      #expect(failure.toRemoteError() is CancellationError)
    } catch {
      Issue.record("Expected RemoteHTTPFailure, got \(error)")
    }
    #expect(t499.recordedRequests.count == 1)
    #expect(virtualClock.retrySleeps.isEmpty)
  }

  @Test("Interrupted error payloads do not echo input and URL failures keep only safe diagnostics")
  func privateErrorDiagnostics() async throws {
    let marker = UUID().uuidString
    let payload = #"{"detail":[{"input":"\#(marker)","msg":"partial"#
    let transport = StubHTTPTransport([
      .stream(statusCode: 422, chunks: [Data(payload.utf8)], trailingError: URLError(.networkConnectionLost))
    ])
    let endpoint = RemoteEndpoint.openAI(authentication: .none, transport: transport)
    do {
      _ = try await endpoint.listModels(retryPolicy: .disabled)
      Issue.record("Expected the HTTP failure")
    } catch let error as RemoteModelError {
      guard case .httpError(422, _, _, let detail) = error else { throw error }
      #expect(!detail.contains(marker))
      #expect(!error.localizedDescription.contains(marker))
    }
    var parts = try #require(URLComponents(string: "https://example.test/models"))
    parts.password = marker
    parts.user = "user"
    parts.query = marker
    let failing = try #require(parts.url)
    let urlError = URLError(
      .timedOut,
      userInfo: [
        NSURLErrorFailingURLErrorKey: failing,
        NSLocalizedDescriptionKey: marker,
      ],
    )
    let failingEndpoint = RemoteEndpoint.openAI(
      authentication: .none, transport: StubHTTPTransport([.error(urlError)]),
    )
    do {
      _ = try await failingEndpoint.listModels(retryPolicy: .disabled)
      Issue.record("Expected the transport error")
    } catch let error as URLError {
      #expect(error.code == .timedOut)
      #expect(!error.localizedDescription.contains(marker))
      #expect(!String(reflecting: error).contains(marker))
      #expect(!String(describing: error.userInfo).contains(marker))
    }
  }

  @Test("A cancellation in either envelope overrides a conflicting failure and retry hint")
  func nestedCancellation() {
    for name in ["response", "interaction"] {
      var payload: JSONObject = ["status": "failed", "error": ["code": "overloaded"]]
      payload[name] = ["status": "cancelled"]
      let family: WireErrorFamily = name == "interaction" ? .gemini : .openAI
      let failure = RemoteHTTPClient.decodeEmbeddedError(from: payload, errorFamily: family)
      #expect(failure.classification == .cancelled)
    }
  }

  @Test(
    "A failing envelope supplies its status and code even when only the message is nested",
    arguments: ["response", "interaction"], [true, false],
  )
  func nestedFailureDetails(_ name: String, nestedMessage: Bool) {
    var failureObject: JSONObject = ["status": "failed", "code": 503]
    if nestedMessage {
      failureObject["error"] = ["message": "Busy"]
    } else {
      failureObject["message"] = "Busy"
    }
    let payload: JSONObject = ["status": "completed", name: .object(failureObject)]
    let family: WireErrorFamily = name == "interaction" ? .gemini : .openAI
    let failure = RemoteHTTPClient.decodeEmbeddedError(from: payload, errorFamily: family)
    #expect(failure.message == "Busy")
    #expect(failure.classification.isRetryable)
    #expect((failure.toRemoteError() as? RemoteModelError)?.statusCode == 503)
  }

  @Test(
    "Discovery preserves a custom transport error; inference maps it to non-retryable transportFailure without copying its description"
  )
  func customErrorURL() {
    let message = "Order ABC-42 at https://example.test/path?private-query failed."
    let error = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    let failure = RemoteHTTPClient.classifyTransportFailure(error, hadCommittedOutput: false)
    #expect(failure.toRemoteError() as NSError === error)
    #expect(failure.classification.isRetryable == false)
    guard case RemoteModelError.transportFailure(let detail) = failure.toFoundationModelsError() else {
      Issue.record("Expected transportFailure for inference")
      return
    }
    #expect(!detail.contains("ABC-42"))
    #expect(!detail.contains("example.test"))
  }

  @Test("HTTP retry budgets survive interrupted error bodies and explicit server overrides")
  func retryBudgetOnBodyFailures() async throws {
    let headers = HTTPHeaders(["Retry-After": "120", "x-should-retry": "true"])
    for status in [429, 401] {
      let transport = StubHTTPTransport([
        .stream(
          statusCode: status, headers: headers, chunks: [Data("partial".utf8)],
          trailingError: status == 429 ? URLError(.networkConnectionLost) : nil,
        ),
        .json(body: "{}"),
      ])
      let clock = VirtualHTTPClock()
      let client = RemoteHTTPClient(
        transport: transport, retryPolicy: .init(maxRetries: 1, longestServerWait: .seconds(5)), clock: clock.clock,
      )
      do {
        _ = try await client.data(for: makeRequest())
        Issue.record("Unexpected retry success")
      } catch let failure as RemoteHTTPFailure {
        #expect(failure.statusCode == status)
      }
      #expect(transport.recordedRequests.count == 1)
      #expect(clock.retrySleeps.isEmpty)
    }
  }

  @Test("Prioritizes retry-after-ms > Retry-After > google.rpc.RetryInfo and fails fast above longestServerWait")
  func serverWaitPriorityCapAndOversizedSafety() async throws {
    let fixedNow = Date(timeIntervalSince1970: 1_770_000_000)
    let virtualClock = VirtualHTTPClock(fixedDate: fixedNow)

    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    let futureHTTPDate = formatter.string(from: fixedNow.addingTimeInterval(6))

    // 1. retry-after-ms overrides Retry-After and google.rpc.RetryInfo
    let tPriority = StubHTTPTransport([
      .json(
        statusCode: 429,
        headers: ["retry-after-ms": "1250", "Retry-After": "9"],
        body:
          #"{"error":{"code":"rate_limit_exceeded","message":"Slow down","details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"8s"}]}}"#,
      ),
      .json(
        statusCode: 429,
        headers: ["Retry-After": futureHTTPDate],
        body:
          #"{"error":{"code":"rate_limit_exceeded","message":"HTTP-date","details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"9s"}]}}"#,
      ),
      .json(
        statusCode: 429,
        body:
          #"{"error":{"code":429,"status":"TOO_MANY_REQUESTS","message":"RPC delay","details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"2.5s"}]}}"#,
      ),
      .json(statusCode: 200, body: #"{"ok":true}"#),
    ])
    let cPriority = RemoteHTTPClient(
      transport: tPriority,
      retryPolicy: RetryPolicy(maxRetries: 3, longestServerWait: .seconds(10)),
      errorFamily: .gemini,
      clock: virtualClock.clock,
    )
    let res = try await cPriority.data(for: makeRequest())
    #expect(res.statusCode == 200)
    #expect(virtualClock.retrySleeps == [.milliseconds(1250), .seconds(6), .milliseconds(2500)])

    // 2. Exceeding longestServerWait fails fast with zero sleep
    virtualClock.resetRetrySleeps()
    let tOverCap = StubHTTPTransport([
      .json(
        statusCode: 429,
        headers: ["Retry-After": "120"],
        body: #"{"error":{"code":"rate_limit_exceeded","message":"Retry in 120s"}}"#,
      )
    ])
    let cOverCap = RemoteHTTPClient(
      transport: tOverCap,
      retryPolicy: RetryPolicy(maxRetries: 2, longestServerWait: .seconds(10)),
      clock: virtualClock.clock,
    )
    do {
      _ = try await cOverCap.data(for: makeRequest())
      Issue.record("Expected fast failure")
    } catch let failure as RemoteHTTPFailure {
      if case .rateLimited(_, let resetDate, let retryAfter, _, _) = failure.classification {
        #expect(retryAfter == .seconds(120))
        #expect(resetDate == fixedNow.addingTimeInterval(120))
      } else {
        Issue.record("Expected rateLimited, got \(failure.classification)")
      }
    }
    #expect(tOverCap.recordedRequests.count == 1)
    #expect(virtualClock.retrySleeps.isEmpty)

    // 3. Oversized finite Retry-After bounds safely without Int64 trap and fails fast
    let tOversized = StubHTTPTransport([
      .json(
        statusCode: 429,
        headers: ["Retry-After": "999999999999999999999999"],
        body: #"{"error":{"message":"Slow down"}}"#,
      )
    ])
    let cOversized = RemoteHTTPClient(
      transport: tOversized,
      retryPolicy: RetryPolicy(maxRetries: 2, longestServerWait: .seconds(60)),
      clock: virtualClock.clock,
    )
    do {
      _ = try await cOversized.data(for: makeRequest())
      Issue.record("Expected fast failure for oversized Retry-After")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.classification.retryAfter != nil)
      #expect((failure.classification.retryAfter ?? .zero) > .seconds(60))
    }
    #expect(tOversized.recordedRequests.count == 1)
    #expect(virtualClock.retrySleeps.isEmpty)
  }

  // MARK: - Error Decoding (HTTP & Embedded Mid-Stream)

  @Test(
    "Structured quota classification survives redaction and opaque plain-text bodies never leak",
    arguments: [
      (
        WireErrorFamily.openAI, "application/json",
        #"{"error":{"code":"insufficient_quota","message":"You exceeded your current quota"}}"#,
      ),
      (
        WireErrorFamily.openAI, "application/json",
        #"{"error":{"code":"organization_usage_limit_exceeded","message":"Monthly org limit reached"}}"#,
      ),
      (
        WireErrorFamily.openAI, "text/event-stream",
        #"data: {"error":{"type":"insufficient_quota"}}"# + "\n\n",
      ),
      (
        WireErrorFamily.gemini, "application/json",
        #"{"error":{"code":"quota_exceeded","status":"RESOURCE_EXHAUSTED","message":"Daily quota exhausted"}}"#,
      ),
    ],
  )
  func privateQuotaClassification(_ payload: (WireErrorFamily, String, String)) async throws {
    let reply = StubHTTPResponse.stream(
      statusCode: 429, headers: HTTPHeaders(["Content-Type": payload.1, "Retry-After": "0"]),
      chunks: [Data(payload.2.utf8)],
    )
    let transport = StubHTTPTransport([reply, .json(body: "{}")])
    let client = RemoteHTTPClient(transport: transport, retryPolicy: .init(maxRetries: 1), errorFamily: payload.0)
    let request = makeRequest(headers: ["X-Account": "a"], sensitiveHeaderNames: ["x-account"])
    do {
      _ = try await client.data(for: request)
      Issue.record("A depleted quota must not retry")
    } catch let failure as RemoteHTTPFailure {
      let error = try #require(failure.toRemoteError() as? RemoteModelError)
      guard case .quotaExceeded = error else { throw error }
      #expect(!error.isRetryable)
    }
    #expect(transport.recordedRequests.count == 1)

    // Opaque plain-text bodies classify strictly by HTTP status without prose scanning or leaking body content.
    let plainTextTransport = StubHTTPTransport([
      .stream(
        statusCode: 429, headers: HTTPHeaders(["Content-Type": "text/plain"]),
        chunks: [Data("insufficient_quota: private-body".utf8)],
      )
    ])
    do {
      _ = try await RemoteHTTPClient(transport: plainTextTransport, retryPolicy: .disabled).data(for: makeRequest())
      Issue.record("Expected HTTP 429 rateLimited for opaque plain-text body")
    } catch let failure as RemoteHTTPFailure {
      guard case .rateLimited(_, _, _, _, let detail) = failure.classification else { throw failure }
      #expect(!detail.contains("private-body"))
      #expect(detail == "HTTP 429 error")
    }
  }

  @Test(
    "Context counts follow their labels, ignore URL digits, and never publish opaque plain-text bodies",
    arguments: [
      (
        WireErrorFamily.openAI,
        #"{"error":{"code":"context_length_exceeded","message":"maximum context length is 8192 tokens, requested 9000"}}"#,
      ),
      (
        WireErrorFamily.openAI,
        #"{"error":{"code":"invalid_request_error","message":"https://example.test/v1?key=12345 maximum context length is 8192 tokens, requested 9000"}}"#,
      ),
      (
        WireErrorFamily.openAI,
        #"{"error":{"code":"invalid_request_error","message":"The input token count (9000) exceeds the maximum number of tokens allowed (8192)"}}"#,
      ),
      (
        WireErrorFamily.gemini,
        #"{"error":{"code":"invalid_request","message":"The input token count (9000) exceeds the maximum number of tokens allowed (8192)"}}"#,
      ),
    ],
  )
  func privateContextCounts(_ item: (WireErrorFamily, String)) async throws {
    let transport = StubHTTPTransport([.json(statusCode: 400, body: item.1)])
    do {
      _ = try await RemoteHTTPClient(transport: transport, retryPolicy: .disabled, errorFamily: item.0)
        .data(for: makeRequest())
      Issue.record("Expected a context overflow")
    } catch let failure as RemoteHTTPFailure {
      guard case .contextSizeExceeded(_, let limit, let used, _) = failure.classification else { throw failure }
      #expect(limit == 8192)
      #expect(used == 9000)
    }

    // Opaque plain-text 400 falls back to HTTP 400 without exposing body prose.
    let plainTransport = StubHTTPTransport([
      .stream(
        statusCode: 400, headers: HTTPHeaders(["Content-Type": "text/plain"]),
        chunks: [Data("maximum context length is 8192: private-body".utf8)],
      )
    ])
    do {
      _ = try await RemoteHTTPClient(transport: plainTransport, retryPolicy: .disabled).data(for: makeRequest())
      Issue.record("Expected HTTP 400 httpError for opaque plain-text body")
    } catch let failure as RemoteHTTPFailure {
      guard case .remote(.httpError(400, _, _, let detail)) = failure.classification else { throw failure }
      #expect(!detail.contains("private-body"))
      #expect(detail == "HTTP 400 error")
    }
  }

  @Test("Classifies quota exhaustion before HTTP 429 across OpenAI, Google Interactions, and Google RPC")
  func quotaExhaustedPrecedesRateLimit() async {
    let cases: [(WireErrorFamily, Int, String, String?)] = [
      (
        .gemini, 402, #"{"error":{"code":"resource_exhausted","message":"Billing account inactive"}}"#,
        "resource_exhausted",
      ),
      (
        .openAI, 429,
        #"{"error":{"message":"You exceeded your current quota","type":"insufficient_quota","code":"insufficient_quota"}}"#,
        "insufficient_quota",
      ),
      (
        .gemini, 429,
        #"[{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"Quota exceeded for generate_content"}}]"#,
        "RESOURCE_EXHAUSTED",
      ),
      (
        .openAI, 429,
        #"[{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"Quota exceeded for Gemini OpenAI route"}}]"#,
        "RESOURCE_EXHAUSTED",
      ),
      (
        .openAI, 429,
        #"{"error":{"code":"monthly_spend_limit_exceeded","message":"Spend limit reached"}}"#,
        "monthly_spend_limit_exceeded",
      ),
    ]

    for (family, status, body, expectedCode) in cases {
      let transport = StubHTTPTransport([.json(statusCode: status, body: body)])
      let client = RemoteHTTPClient(transport: transport, retryPolicy: .disabled, errorFamily: family)
      do {
        _ = try await client.data(for: makeRequest())
        Issue.record("Expected failure for HTTP \(status)")
      } catch let failure as RemoteHTTPFailure {
        if case .remote(let err) = failure.classification, case .quotaExceeded = err {
          #expect(err.isRetryable == false)
          #expect(err.statusCode == status)
          #expect(err.providerCode == expectedCode)
        } else {
          Issue.record("Expected quotaExceeded, got \(failure.classification)")
        }
      } catch {
        Issue.record("Expected RemoteHTTPFailure, got \(error)")
      }
    }

    // Google RESOURCE_EXHAUSTED explicitly tagged with ErrorInfo reason RATE_LIMIT_EXCEEDED on 429 -> rateLimited on both families
    let rateLimitedRPC =
      #"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"Too many requests","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"RATE_LIMIT_EXCEEDED"}]}}"#
    for family in [WireErrorFamily.gemini, .openAI] {
      let tRate = StubHTTPTransport([.json(statusCode: 429, body: rateLimitedRPC)])
      let cRate = RemoteHTTPClient(transport: tRate, retryPolicy: .disabled, errorFamily: family)
      do {
        _ = try await cRate.data(for: makeRequest())
        Issue.record("Expected rateLimited for \(family)")
      } catch let failure as RemoteHTTPFailure {
        if case .rateLimited(_, _, _, let code, _) = failure.classification {
          #expect(code == "RATE_LIMIT_EXCEEDED")
          #expect(failure.classification.isRetryable == true)
        } else {
          Issue.record("Expected rateLimited for \(family), got \(failure.classification)")
        }
      } catch {
        Issue.record("Expected RemoteHTTPFailure, got \(error)")
      }
    }
  }

  @Test("Decodes Google RPC ErrorInfo API_KEY_INVALID overriding HTTP 400, SSE-framed errors, and semantic categories")
  func decodesStandardAndSSEFramedHTTPErrors() async throws {
    // 1. Google RPC API_KEY_INVALID overrides HTTP 400 -> unauthorized on both native Gemini and Gemini's OpenAI-compatible route
    let apiKeyBody =
      #"[{"error":{"code":400,"status":"INVALID_ARGUMENT","message":"API key not valid. Please pass a valid API key.","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"API_KEY_INVALID","domain":"googleapis.com"}]}}]"#
    for family in [WireErrorFamily.gemini, .openAI] {
      let tAuth = StubHTTPTransport([.json(statusCode: 400, body: apiKeyBody)])
      do {
        _ = try await RemoteHTTPClient(transport: tAuth, retryPolicy: .disabled, errorFamily: family)
          .data(for: makeRequest())
        Issue.record("Expected unauthorized for \(family)")
      } catch let failure as RemoteHTTPFailure {
        if case .remote(.unauthorized(let status, let code, let message)) = failure.classification {
          #expect(status == 400)
          #expect(code == "API_KEY_INVALID")
          #expect(message.contains("API key not valid"))
        } else {
          Issue.record("Expected unauthorized for \(family), got \(failure.classification)")
        }
      }
    }

    // 1b. Gemini OpenAI-compatible route also honors google.rpc.RetryInfo delays under .openAI
    let rpcRetryBody =
      #"{"error":{"code":429,"status":"TOO_MANY_REQUESTS","message":"RPC delay","details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"4s"}]}}"#
    let tOpenAIRetryInfo = StubHTTPTransport([.json(statusCode: 429, body: rpcRetryBody)])
    do {
      _ = try await RemoteHTTPClient(transport: tOpenAIRetryInfo, retryPolicy: .disabled, errorFamily: .openAI)
        .data(for: makeRequest())
      Issue.record("Expected rateLimited with RetryInfo delay under .openAI")
    } catch let failure as RemoteHTTPFailure {
      if case .rateLimited(let status, _, let retryAfter, _, _) = failure.classification {
        #expect(status == 429)
        #expect(retryAfter == .seconds(4))
      } else {
        Issue.record("Expected rateLimited, got \(failure.classification)")
      }
    }

    // 2. SSE-framed error fixture
    let sseFixture = try Fixtures.loadData(named: "sse-midstream-error.sse")
    let tSSE = StubHTTPTransport([
      .stream(statusCode: 429, chunks: [sseFixture])
    ])
    do {
      _ = try await RemoteHTTPClient(transport: tSSE, retryPolicy: .disabled).data(for: makeRequest())
      Issue.record("Expected rateLimited from SSE fixture")
    } catch let failure as RemoteHTTPFailure {
      if case .rateLimited(_, _, _, let code, let message) = failure.classification {
        #expect(code == "rate_limit_exceeded")
        #expect(message.contains("mid-stream"))
      } else {
        Issue.record("Expected rateLimited, got \(failure.classification)")
      }
    }

    // 3. Context size, guardrail, incompatible endpoint, 503 serverError, 403 forbidden, 504 timeout
    let semanticTransport = StubHTTPTransport([
      .json(
        statusCode: 400,
        body:
          #"{"error":{"code":"context_length_exceeded","message":"This model's maximum context length is 128000 tokens. However, your messages resulted in 140500 tokens."}}"#,
      ),
      .json(statusCode: 400, body: #"{"error":{"code":"prohibited_content","message":"Blocked by safety filter"}}"#),
      .json(statusCode: 404, body: #"{"error":{"code":"model_not_found","message":"No such model"}}"#),
      .json(statusCode: 503, body: #"{"error":{"code":"service_unavailable","message":"Backend busy"}}"#),
      .json(statusCode: 403, body: #"{"error":{"code":"permission_denied","message":"Access denied"}}"#),
      .json(statusCode: 504, body: #"{"error":{"code":"deadline_exceeded","message":"Gateway timeout"}}"#),
    ])
    let client = RemoteHTTPClient(transport: semanticTransport, retryPolicy: .disabled, errorFamily: .gemini)

    do {
      _ = try await client.data(for: makeRequest())
      Issue.record("Expected contextSizeExceeded")
    } catch let f as RemoteHTTPFailure {
      if case .contextSizeExceeded(_, let limit, let used, _) = f.classification {
        #expect(limit == 128_000)
        #expect(used == 140_500)
        #expect(f.classification.isRetryable == false)
      } else {
        Issue.record("Expected contextSizeExceeded, got \(f.classification)")
      }
    }

    do {
      _ = try await client.data(for: makeRequest())
      Issue.record("Expected guardrailViolation")
    } catch let f as RemoteHTTPFailure {
      if case .guardrailViolation(_, let code, _) = f.classification {
        #expect(code == "prohibited_content")
        #expect(f.classification.isRetryable == false)
      } else {
        Issue.record("Expected guardrailViolation, got \(f.classification)")
      }
    }

    do {
      _ = try await client.data(for: makeRequest())
      Issue.record("Expected incompatibleEndpoint")
    } catch let f as RemoteHTTPFailure {
      if case .remote(.incompatibleEndpoint(let status, let code, _)) = f.classification {
        #expect(status == 404)
        #expect(code == "model_not_found")
      } else {
        Issue.record("Expected incompatibleEndpoint, got \(f.classification)")
      }
    }

    do {
      _ = try await client.data(for: makeRequest())
      Issue.record("Expected serverError")
    } catch let f as RemoteHTTPFailure {
      if case .remote(.serverError(let status, _, _, _)) = f.classification {
        #expect(status == 503)
        #expect(f.classification.isRetryable == true)
      } else {
        Issue.record("Expected serverError, got \(f.classification)")
      }
    }

    do {
      _ = try await client.data(for: makeRequest())
      Issue.record("Expected forbidden")
    } catch let f as RemoteHTTPFailure {
      if case .remote(.forbidden(let status, let code, _)) = f.classification {
        #expect(status == 403)
        #expect(code == "permission_denied")
      } else {
        Issue.record("Expected forbidden, got \(f.classification)")
      }
    }

    do {
      _ = try await client.data(for: makeRequest())
      Issue.record("Expected timeout")
    } catch let f as RemoteHTTPFailure {
      if case .timeout = f.classification {
        #expect(f.classification.isRetryable == true)
      } else {
        Issue.record("Expected timeout, got \(f.classification)")
      }
    }
  }

  @Test(
    "Embedded errors classify documented transient codes per family without fabricating HTTP statuses"
  )
  func embeddedMidStreamErrorDecodingInvariants() async throws {
    let fixedNow = Date(timeIntervalSince1970: 1_770_000_000)

    // 1. OpenAI statusless transient codes -> retryable serverError(statusCode: nil)
    for code in [
      "service_unavailable", "server_is_overloaded",
      "overloaded", "internal_error", "server_error",
    ] {
      let payload = try JSONObject.parse(#"{"error":{"code":"\#(code)","message":"Try later"}}"#)
      let failure = RemoteHTTPClient.decodeEmbeddedError(from: payload, now: fixedNow, errorFamily: .openAI)
      if case .remote(.serverError(let status, let providerCode, _, let msg)) = failure.classification {
        #expect(status == nil)
        #expect(providerCode == code)
        #expect(msg == "Try later")
        #expect(failure.classification.isRetryable == true)
        #expect(failure.statusCode == nil)
      } else {
        Issue.record("Expected serverError(nil) for OpenAI \(code), got \(failure.classification)")
      }
    }

    // 2. Gemini statusless transient codes (including Gemini Interactions' documented `api_error` 500)
    //    -> retryable serverError(statusCode: nil); OpenAI keeps statusless `api_error` non-retryable.
    for code in ["api_error", "service_unavailable", "unavailable", "internal", "server_error", "overloaded"] {
      let payload = try JSONObject.parse(#"{"error":{"code":"\#(code)","message":"Transient failure"}}"#)
      let failure = RemoteHTTPClient.decodeEmbeddedError(from: payload, now: fixedNow, errorFamily: .gemini)
      if case .remote(.serverError(let status, let providerCode, _, _)) = failure.classification {
        #expect(status == nil)
        #expect(providerCode == code)
        #expect(failure.classification.isRetryable == true)
      } else {
        Issue.record("Expected serverError(nil) for Gemini \(code), got \(failure.classification)")
      }
    }

    // 2a. Statusless semantic errors preserve statusCode == nil (never fabricate 401/403/429).
    let statuslessQuota = RemoteHTTPClient.decodeEmbeddedError(
      from: try JSONObject.parse(#"{"error":{"code":"insufficient_quota","message":"No balance"}}"#),
      now: fixedNow,
      errorFamily: .openAI,
    )
    #expect(
      statuslessQuota.classification
        == .remote(.quotaExceeded(statusCode: nil, providerCode: "insufficient_quota", message: "No balance"))
    )
    let statuslessAuth = RemoteHTTPClient.decodeEmbeddedError(
      from: try JSONObject.parse(#"{"error":{"code":"authentication","message":"Invalid key"}}"#),
      now: fixedNow,
      errorFamily: .gemini,
    )
    #expect(
      statuslessAuth.classification
        == .remote(.unauthorized(statusCode: nil, providerCode: "authentication", message: "Invalid key"))
    )
    let statuslessForbidden = RemoteHTTPClient.decodeEmbeddedError(
      from: try JSONObject.parse(#"{"error":{"code":"permission_denied","message":"Denied"}}"#),
      now: fixedNow,
      errorFamily: .gemini,
    )
    #expect(
      statuslessForbidden.classification
        == .remote(.forbidden(statusCode: nil, providerCode: "permission_denied", message: "Denied"))
    )
    let geminiUnimplemented = RemoteHTTPClient.decodeEmbeddedError(
      from: try JSONObject.parse(#"{"error":{"code":"unimplemented","message":"Feature unavailable"}}"#),
      now: fixedNow,
      errorFamily: .gemini,
    )
    #expect(
      geminiUnimplemented.classification
        == .remote(
          .incompatibleEndpoint(statusCode: nil, providerCode: "unimplemented", message: "Feature unavailable"))
    )
    for guardrailCode in ["image_recitation", "image_other"] {
      let blocked = RemoteHTTPClient.decodeEmbeddedError(
        from: try JSONObject.parse(#"{"error":{"code":"\#(guardrailCode)","message":"Blocked"}}"#),
        now: fixedNow,
        errorFamily: .gemini,
      )
      #expect(
        blocked.classification
          == .guardrailViolation(statusCode: nil, providerCode: guardrailCode, message: "Blocked")
      )
    }
    let unsupportedLanguage = RemoteHTTPClient.decodeEmbeddedError(
      from: try JSONObject.parse(#"{"error":{"code":"language","message":"Unsupported language"}}"#),
      now: fixedNow,
      errorFamily: .gemini,
    )
    #expect(
      unsupportedLanguage.classification
        == .remote(.providerError(providerCode: "language", message: "Unsupported language"))
    )

    // 2b. Real HTTP 500 or explicit numeric 500 with "api_error" remains retryable serverError(500)
    let http500APIErrorTransport = StubHTTPTransport([
      .json(statusCode: 500, body: #"{"type":"api_error","message":"Upstream internal failure"}"#)
    ])
    do {
      _ = try await RemoteHTTPClient(transport: http500APIErrorTransport, retryPolicy: .disabled).data(
        for: makeRequest()
      )
      Issue.record("Expected HTTP 500 serverError for real HTTP 500 api_error")
    } catch let failure as RemoteHTTPFailure {
      if case .remote(.serverError(let status, let providerCode, _, let msg)) = failure.classification {
        #expect(status == 500)
        #expect(providerCode == "api_error")
        #expect(msg == "Upstream internal failure")
        #expect(failure.classification.isRetryable == true)
      } else {
        Issue.record("Expected serverError(500), got \(failure.classification)")
      }
    }

    let numeric500APIError = try JSONObject.parse(
      #"{"type":"api_error","status":500,"message":"Embedded 500 api_error"}"#
    )
    let fNumeric500APIError = RemoteHTTPClient.decodeEmbeddedError(from: numeric500APIError, now: fixedNow)
    if case .remote(.serverError(let status, let providerCode, _, let msg)) = fNumeric500APIError.classification {
      #expect(status == 500)
      #expect(providerCode == "api_error")
      #expect(msg == "Embedded 500 api_error")
      #expect(fNumeric500APIError.classification.isRetryable == true)
    } else {
      Issue.record("Expected serverError(500) for numeric 500 api_error, got \(fNumeric500APIError.classification)")
    }

    // 3. Explicit rate-limit and timeout codes
    for code in ["rate_limit_exceeded", "too_many_requests"] {
      let payload = try JSONObject.parse(
        #"{"error":{"code":"\#(code)","message":"Slow","details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"3s"}]}}"#
      )
      let failure = RemoteHTTPClient.decodeEmbeddedError(from: payload, now: fixedNow, errorFamily: .gemini)
      if case .rateLimited(let embeddedStatus, let resetDate, let retryAfter, _, _) = failure.classification {
        #expect(embeddedStatus == nil)
        #expect(retryAfter == .seconds(3))
        #expect(resetDate == fixedNow.addingTimeInterval(3))
        #expect(failure.classification.isRetryable == true)
      } else {
        Issue.record("Expected rateLimited for \(code), got \(failure.classification)")
      }
    }

    for code in ["deadline_exceeded", "timeout"] {
      let payload = try JSONObject.parse(#"{"error":{"code":"\#(code)","message":"Timed out"}}"#)
      let failure = RemoteHTTPClient.decodeEmbeddedError(from: payload, now: fixedNow)
      if case .timeout = failure.classification {
        #expect(failure.classification.isRetryable == true)
      } else {
        Issue.record("Expected timeout for \(code), got \(failure.classification)")
      }
    }

    // 4. Numeric 500...599 inside payload -> serverError(status), keeping HTTP statusCode & rawBody nil
    let numeric502 = try JSONObject.parse(#"{"error":{"code":502,"message":"Bad gateway"}}"#)
    let f502 = RemoteHTTPClient.decodeEmbeddedError(from: numeric502, now: fixedNow)
    if case .remote(.serverError(let status, _, _, _)) = f502.classification {
      #expect(status == 502)
      #expect(f502.statusCode == nil)
      #expect(f502.rawBody == nil)
      #expect(f502.classification.isRetryable == true)
    } else {
      Issue.record("Expected serverError(502), got \(f502.classification)")
    }

    // 5. Numeric 4xx inside payload -> semantic match or .httpError(statusCode:), keeping HTTP statusCode & rawBody nil
    let numeric422 = try JSONObject.parse(#"{"error":{"code":422,"message":"Unprocessable schema"}}"#)
    let f422 = RemoteHTTPClient.decodeEmbeddedError(from: numeric422, now: fixedNow)
    if case .remote(.httpError(let status, _, _, let msg)) = f422.classification {
      #expect(status == 422)
      #expect(f422.statusCode == nil)
      #expect(f422.rawBody == nil)
      #expect(msg == "Unprocessable schema")
      #expect(f422.classification.isRetryable == false)
    } else {
      Issue.record("Expected httpError(422), got \(f422.classification)")
    }

    // 6. Statusless unknown/client errors (including ambiguous "api_error" and unsupported_parameter)
    //    MUST map to .providerError (NEVER fabricate HTTP 400/500 or overload .responseInterrupted!)
    //    and preserve providerCode as a structured field without mutating message.
    let statuslessCases: [(raw: String, expectedCode: String?, expectedMessage: String)] = [
      (
        #"{"type":"api_error","message":"Unsupported parameter: reasoning"}"#,
        "api_error",
        "Unsupported parameter: reasoning",
      ),
      (
        #"{"error":{"type":"api_error","code":"unsupported_parameter","message":"Unsupported parameter: reasoning"}}"#,
        "unsupported_parameter",
        "Unsupported parameter: reasoning",
      ),
      (
        #"{"error":{"type":"api_error","message":"Unsupported parameter: stream_options"}}"#,
        "api_error",
        "Unsupported parameter: stream_options",
      ),
      (
        #"{"error":{"code":"invalid_request","message":"Unsupported parameter"}}"#,
        "invalid_request",
        "Unsupported parameter",
      ),
      (
        #"{"error":{"code":"mystery_failure","message":"Unknown mid-stream failure"}}"#,
        "mystery_failure",
        "Unknown mid-stream failure",
      ),
      (
        #"{"error":{"code":"   ","message":"Blank code failure"}}"#,
        nil,
        "Blank code failure",
      ),
      (
        #"{"message":"Bare mid-stream failure"}"#,
        nil,
        "Bare mid-stream failure",
      ),
    ]
    for (raw, expectedCode, expectedMessage) in statuslessCases {
      let payload = try JSONObject.parse(raw)
      let failure = RemoteHTTPClient.decodeEmbeddedError(from: payload, now: fixedNow)
      if case .remote(let remote) = failure.classification,
        case .providerError(let code, let message) = remote
      {
        #expect(code == expectedCode)
        #expect(remote.providerCode == expectedCode)
        #expect(message == expectedMessage)
        #expect(remote.message == expectedMessage)
        #expect(remote.statusCode == nil)
        #expect(remote.description == "Provider error")
        #expect(failure.statusCode == nil)
        #expect(failure.rawBody == nil)
        #expect(failure.classification.isRetryable == false)
      } else {
        Issue.record(
          "Expected providerError (never HTTP 500 or responseInterrupted) for \(raw), got \(failure.classification)")
      }
    }

    // 6b. String-valued `"error"` payloads preserve real message and semantic classification
    let stringCtx = try JSONObject.parse(#"{"error":"maximum context length is 8192 tokens, requested 9000"}"#)
    let fStringCtx = RemoteHTTPClient.decodeEmbeddedError(from: stringCtx, now: fixedNow)
    if case .contextSizeExceeded(let embeddedStatus, let limit, let count, let msg) = fStringCtx.classification {
      #expect(embeddedStatus == nil)
      #expect(limit == 8192)
      #expect(count == 9000)
      #expect(msg.contains("8192"))
      #expect(fStringCtx.statusCode == nil)
      #expect(fStringCtx.rawBody == nil)
    } else {
      Issue.record("Expected contextSizeExceeded for string error, got \(fStringCtx.classification)")
    }

    let stringAuth = try JSONObject.parse(#"{"error":"API key not valid"}"#)
    let fStringAuth = RemoteHTTPClient.decodeEmbeddedError(from: stringAuth, now: fixedNow)
    #expect(fStringAuth.classification == .remote(.providerError(message: "API key not valid")))
    #expect(fStringAuth.statusCode == nil)

    let stringGeneric = try JSONObject.parse(#"{"error":"Custom proxy fault"}"#)
    let fStringGeneric = RemoteHTTPClient.decodeEmbeddedError(from: stringGeneric, now: fixedNow)
    #expect(fStringGeneric.classification == .remote(.providerError(message: "Custom proxy fault")))

    // 7. End-to-end inside stream(): statusless unknown error does NOT retry; explicit transient code DOES retry before commit
    let virtualClock = VirtualHTTPClock()
    let tNoRetry = StubHTTPTransport([
      .stream(chunks: [Data("data: {\"error\":{\"code\":\"invalid_request\",\"message\":\"Bad arg\"}}\n\n".utf8)])
    ])
    let cNoRetry = RemoteHTTPClient(transport: tNoRetry, retryPolicy: .default, clock: virtualClock.clock)
    do {
      try await cNoRetry.stream(makeRequest()) { delivery, attempt in
        guard case .sse(let events) = delivery else { return }
        for try await event in events {
          let obj = try JSONObject.parse(event.data)
          throw attempt.decodeEmbeddedError(from: obj)
        }
      }
      Issue.record("Expected providerError failure")
    } catch let failure as RemoteHTTPFailure {
      #expect(
        failure.classification
          == .remote(.providerError(providerCode: "invalid_request", message: "Bad arg")))
      #expect(failure.statusCode == nil)
      #expect(failure.rawBody == nil)
      #expect(failure.hadCommittedOutput == false)
    }
    #expect(tNoRetry.recordedRequests.count == 1)
    #expect(tNoRetry.streamCancelCount == 1)

    let tTransientRetry = StubHTTPTransport([
      .stream(chunks: [Data("data: {\"error\":{\"code\":\"overloaded\",\"message\":\"Busy\"}}\n\n".utf8)]),
      .stream(chunks: [Data("data: {\"text\":\"ok\"}\n\n".utf8)]),
    ])
    let cTransientRetry = RemoteHTTPClient(
      transport: tTransientRetry,
      retryPolicy: .default,
      clock: virtualClock.clock,
    )
    let seenIndices = Mutex<[Int]>([])
    let recovered: String = try await cTransientRetry.stream(makeRequest()) { delivery, attempt in
      seenIndices.withLock { $0.append(attempt.attemptIndex) }
      guard case .sse(let events) = delivery else { return "" }
      for try await event in events {
        let obj = try JSONObject.parse(event.data)
        if obj["error"] != nil {
          throw attempt.decodeEmbeddedError(from: obj)
        }
        attempt.markCommitted()
        return obj["text"]?.stringValue ?? ""
      }
      return ""
    }
    #expect(recovered == "ok")
    #expect(seenIndices.withLock { $0 } == [0, 1])
    #expect(tTransientRetry.streamCancelCount == 2)
  }

  // MARK: - Error Bridging (toFoundationModelsError & toRemoteError)

  @Test("Maps every WireErrorClassification and RemoteHTTPFailure to FoundationModels and Remote errors")
  func mapsFailuresToFoundationModelsAndRemoteErrors() throws {
    let resetDate = Date(timeIntervalSince1970: 1_770_000_000)

    // rateLimited
    let rateFailure = RemoteHTTPFailure(
      classification: .rateLimited(
        resetDate: resetDate,
        retryAfter: .seconds(5),
        providerCode: "rate_limit_exceeded",
        message: "Too fast",
      ),
      statusCode: 429,
      providerCode: "rate_limit_exceeded",
      message: "Too fast",
    )
    if case LanguageModelError.rateLimited(let details) = rateFailure.toFoundationModelsError() {
      #expect(details.resetDate == resetDate)
      #expect(!details.debugDescription.contains("Too fast"))
    } else {
      Issue.record("Expected LanguageModelError.rateLimited")
    }
    if case RemoteModelError.httpError(let status, let code, let retryAfter, _) = rateFailure.toRemoteError() {
      #expect(status == 429)
      #expect(code == "rate_limit_exceeded")
      #expect(retryAfter == .seconds(5))
    } else {
      Issue.record("Expected RemoteModelError.httpError(429)")
    }

    // timeout (statusless/watchdog vs HTTP 408 / 504)
    let timeoutFailure = RemoteHTTPFailure(classification: .timeout(message: "Idle"), message: "Idle")
    if case LanguageModelError.timeout(let details) = timeoutFailure.toFoundationModelsError() {
      #expect(!details.debugDescription.contains("Idle"))
    } else {
      Issue.record("Expected LanguageModelError.timeout")
    }
    if let urlError = timeoutFailure.toRemoteError() as? URLError {
      #expect(urlError.code == .timedOut)
    } else {
      Issue.record("Expected URLError.timedOut")
    }

    let http408Failure = RemoteHTTPFailure(
      classification: .timeout(statusCode: 408, retryAfter: .seconds(2), providerCode: "timeout", message: "Slow"),
      statusCode: 408,
      providerCode: "timeout",
      message: "Slow",
    )
    #expect(http408Failure.toFoundationModelsError() is LanguageModelError)
    if case RemoteModelError.httpError(let status, let code, let retryAfter, let msg) = http408Failure.toRemoteError() {
      #expect(status == 408)
      #expect(code == "timeout")
      #expect(retryAfter == .seconds(2))
      #expect(msg == "Slow")
      #expect(
        RemoteModelError.httpError(statusCode: status, providerCode: code, retryAfter: retryAfter, message: msg)
          .isRetryable)
    } else {
      Issue.record("Expected RemoteModelError.httpError(408) from toRemoteError")
    }

    let http504Failure = RemoteHTTPFailure(
      classification: .timeout(
        statusCode: 504, retryAfter: .seconds(7), providerCode: "deadline_exceeded", message: "Gateway",
      ),
      statusCode: 504,
      providerCode: "deadline_exceeded",
      message: "Gateway",
    )
    #expect(http504Failure.toFoundationModelsError() is LanguageModelError)
    if case RemoteModelError.serverError(let status, let code, let retryAfter, let msg) =
      http504Failure.toRemoteError()
    {
      #expect(status == 504)
      #expect(code == "deadline_exceeded")
      #expect(retryAfter == .seconds(7))
      #expect(msg == "Gateway")
    } else {
      Issue.record("Expected RemoteModelError.serverError(504) from toRemoteError")
    }

    // Non-408 4xx timeout falls back to URLError.timedOut rather than returning a non-retryable httpError.
    let http400Timeout = RemoteHTTPFailure(
      classification: .timeout(statusCode: 400, providerCode: "deadline_exceeded", message: "Timed out"),
      statusCode: 400,
      providerCode: "deadline_exceeded",
      message: "Timed out",
    )
    #expect(http400Timeout.toFoundationModelsError() is LanguageModelError)
    if let urlError = http400Timeout.toRemoteError() as? URLError {
      #expect(urlError.code == .timedOut)
    } else {
      Issue.record("Expected URLError.timedOut for non-408 4xx timeout")
    }

    // remote (quotaExceeded)
    let quotaFailure = RemoteHTTPFailure(
      classification: .remote(.quotaExceeded(statusCode: 402, providerCode: "resource_exhausted", message: "Billing")),
      statusCode: 402,
      providerCode: "resource_exhausted",
      message: "Billing",
    )
    if case RemoteModelError.quotaExceeded = quotaFailure.toFoundationModelsError() {
      // expected
    } else {
      Issue.record("Expected RemoteModelError.quotaExceeded")
    }
    if case RemoteModelError.quotaExceeded = quotaFailure.toRemoteError() {
      // expected
    } else {
      Issue.record("Expected RemoteModelError.quotaExceeded from toRemoteError")
    }

    // contextSizeExceeded
    let ctxFailure = RemoteHTTPFailure(
      classification: .contextSizeExceeded(contextSize: 8192, tokenCount: 9000, message: "Too long"),
      statusCode: 400,
      message: "Too long",
    )
    if case LanguageModelError.contextSizeExceeded(let details) = ctxFailure.toFoundationModelsError() {
      #expect(details.contextSize == 8192)
      #expect(details.tokenCount == 9000)
      #expect(!details.debugDescription.contains("Too long"))
    } else {
      Issue.record("Expected LanguageModelError.contextSizeExceeded")
    }
    if case RemoteModelError.httpError(let status, _, _, _) = ctxFailure.toRemoteError() {
      #expect(status == 400)
    } else {
      Issue.record("Expected httpError(400)")
    }

    // guardrailViolation
    let guardrailFailure = RemoteHTTPFailure(
      classification: .guardrailViolation(providerCode: "safety", message: "Blocked"),
      statusCode: 400,
      providerCode: "safety",
      message: "Blocked",
    )
    if case LanguageModelError.guardrailViolation(let details) = guardrailFailure.toFoundationModelsError() {
      #expect(!details.debugDescription.contains("Blocked"))
    } else {
      Issue.record("Expected LanguageModelError.guardrailViolation")
    }
    if case RemoteModelError.httpError(_, let code, _, _) = guardrailFailure.toRemoteError() {
      #expect(code == "safety")
    } else {
      Issue.record("Expected httpError with providerCode safety")
    }

    // Embedded numeric 429/400 statuses on HTTP 200 preserve statusCode and retryAfter in model discovery.
    let embedded429 = RemoteHTTPClient.decodeEmbeddedError(
      from: try JSONObject.parse(
        #"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"Throttled","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"RATE_LIMIT_EXCEEDED"},{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"5s"}]}}"#
      ),
      errorFamily: .gemini,
    )
    #expect(
      embedded429.toRemoteError() as? RemoteModelError
        == .httpError(
          statusCode: 429, providerCode: "RATE_LIMIT_EXCEEDED", retryAfter: .seconds(5), message: "Throttled",
        )
    )
    let embedded400Safety = RemoteHTTPClient.decodeEmbeddedError(
      from: try JSONObject.parse(#"{"error":{"code":400,"status":"prohibited_content","message":"Blocked"}}"#),
      headers: HTTPHeaders(["Retry-After": "9"]),
      errorFamily: .gemini,
    )
    #expect(
      embedded400Safety.toRemoteError() as? RemoteModelError
        == .httpError(statusCode: 400, providerCode: "prohibited_content", retryAfter: .seconds(9), message: "Blocked")
    )
    let embedded400Context = RemoteHTTPClient.decodeEmbeddedError(
      from: try JSONObject.parse(
        #"{"error":{"status":400,"code":"context_length_exceeded","message":"Maximum context length is 8192 tokens, requested 9000"}}"#
      ),
      headers: HTTPHeaders(["Retry-After": "12"]),
      errorFamily: .openAI,
    )
    #expect(
      embedded400Context.toRemoteError() as? RemoteModelError
        == .httpError(
          statusCode: 400, providerCode: "context_length_exceeded", retryAfter: .seconds(12),
          message: "Maximum context length is 8192 tokens, requested 9000",
        )
    )

    // Statusless embedded semantic failures map to providerError in model discovery (never fabricate 400/429).
    let statuslessRate = RemoteHTTPFailure(
      classification: .rateLimited(
        resetDate: nil, retryAfter: nil, providerCode: "rate_limit_exceeded", message: "Slow",
      ),
      providerCode: "rate_limit_exceeded",
      message: "Slow",
    )
    #expect(
      statuslessRate.toRemoteError() as? RemoteModelError
        == .providerError(providerCode: "rate_limit_exceeded", message: "Slow")
    )
    let statuslessSafety = RemoteHTTPFailure(
      classification: .guardrailViolation(providerCode: "safety", message: "Blocked"),
      providerCode: "safety",
      message: "Blocked",
    )
    #expect(
      statuslessSafety.toRemoteError() as? RemoteModelError
        == .providerError(providerCode: "safety", message: "Blocked")
    )

    // cancelled
    let cancelFailure = RemoteHTTPFailure(classification: .cancelled, message: "Cancelled")
    #expect(cancelFailure.toFoundationModelsError() is CancellationError)
    #expect(cancelFailure.toRemoteError() is CancellationError)
  }

  // MARK: - SSE Parsing & Delivery Modes

  @Test(
    "SSE parser handles BOM, CRLF/LF/CR, U+2028/U+2029, split Chinese UTF-8 across all chunking modes, comments, NUL IDs, and EOF flush"
  )
  func sseParsingEdgeCasesAndAllChunkingModes() async throws {
    // 1. BOM, mixed CRLF/LF/CR, U+2028/U+2029 preserved in data, single-byte chunking
    let bom = Data([0xEF, 0xBB, 0xBF])
    let mixedText =
      "data: first\r\n\r\ndata: second\n\ndata: third\r\rdata: fourth\u{2028}same\u{2029}line\n\ndata: trailing"
    var full = bom
    full.append(Data(mixedText.utf8))
    let tMixed = StubHTTPTransport([.stream(chunks: Fixtures.chunk(full, mode: .singleByte))])
    let mixedEvents: [SSEEvent] = try await RemoteHTTPClient(transport: tMixed, retryPolicy: .disabled)
      .stream(makeRequest()) { delivery, _ in
        guard case .sse(let stream) = delivery else { return [] }
        var collected: [SSEEvent] = []
        for try await event in stream {
          collected.append(event)
        }
        return collected
      }
    #expect(mixedEvents.map(\.data) == ["first", "second", "third", "fourth\u{2028}same\u{2029}line", "trailing"])

    // 2. All 6 chunking modes with split Chinese UTF-8, emoji, multi-line data, CRLF, and [DONE]
    let raw = Data(
      ": keep-alive\r\n\r\nevent: message\r\nid: 42\r\ndata: {\"text\":\"你好，世界 🚀\"}\r\ndata:  indented\r\n\r\ndata: [DONE]\r\n\r\n"
        .utf8)
    let modes: [FixtureChunkingMode] = [
      .whole, .singleByte, .fixedBytes(2), .fixedBytes(3), .splitUTF8AndCRLF, .perFrame,
    ]
    for mode in modes {
      let transport = StubHTTPTransport([.stream(chunks: Fixtures.chunk(raw, mode: mode))])
      let events: [SSEEvent] = try await RemoteHTTPClient(transport: transport, retryPolicy: .disabled)
        .stream(makeRequest()) { delivery, _ in
          #expect(delivery.isSSE == true)
          guard case .sse(let stream) = delivery else { return [] }
          var collected: [SSEEvent] = []
          for try await event in stream {
            collected.append(event)
          }
          return collected
        }
      #expect(events.count == 2)
      #expect(events[0].event == "message")
      #expect(events[0].id == "42")
      #expect(events[0].data == "{\"text\":\"你好，世界 🚀\"}\n indented")
      #expect(events[0].isDoneSentinel == false)
      #expect(events[1].event == nil)
      #expect(events[1].data == "[DONE]")
      #expect(events[1].isDoneSentinel == true)
      #expect(transport.streamCancelCount == 1)
    }

    // 3. Bundled fixture via StubHTTPResponse.sseFixture
    let tFixture = StubHTTPTransport([
      try .sseFixture(named: "basic-utf8-chinese.sse", chunking: .splitUTF8AndCRLF)
    ])
    let fixtureEvents: [SSEEvent] = try await RemoteHTTPClient(transport: tFixture, retryPolicy: .disabled)
      .stream(makeRequest()) { delivery, _ in
        guard case .sse(let stream) = delivery else { return [] }
        var collected: [SSEEvent] = []
        for try await event in stream {
          collected.append(event)
        }
        return collected
      }
    #expect(fixtureEvents.count == 2)
    #expect(fixtureEvents[0].data == #"{"text":"你好，世界"}"#)
    #expect(fixtureEvents[1].isDoneSentinel == true)

    // 4. Comments never dispatch; NUL in id ignored; retry parsed; EOF flushes unterminated frame
    let tComments = StubHTTPTransport([
      .stream(chunks: [
        Data(": keep-alive\n\n: another\r\n\r\n".utf8),
        Data("event: custom\nretry: 1500\nid: has\0nul\ndata: final payload".utf8),
      ])
    ])
    let commentEvents: [SSEEvent] = try await RemoteHTTPClient(transport: tComments, retryPolicy: .disabled)
      .stream(makeRequest()) { delivery, _ in
        guard case .sse(let stream) = delivery else { return [] }
        var collected: [SSEEvent] = []
        for try await event in stream {
          collected.append(event)
        }
        return collected
      }
    #expect(commentEvents.count == 1)
    #expect(commentEvents[0].event == "custom")
    #expect(commentEvents[0].retry == 1500)
    #expect(commentEvents[0].id == nil)
    #expect(commentEvents[0].data == "final payload")
  }

  @Test("Handles JSON fallback, buffered mode, 64 KiB error cap, and 16 MiB JSON cap")
  func deliveryModesAndBoundedReads() async throws {
    // 1. sseWithJSONFallback receiving application/json -> .buffered
    let tJSON = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "application/json; charset=utf-8"]),
        chunks: [Data(#"{"result":"ok"}"#.utf8)],
      )
    ])
    let bodyString: String = try await RemoteHTTPClient(transport: tJSON, retryPolicy: .disabled)
      .stream(makeRequest(), sseIdleTimeout: .seconds(15)) { delivery, _ in
        #expect(delivery.isSSE == false)
        guard case .buffered(let response) = delivery else {
          Issue.record("Expected buffered JSON fallback")
          return ""
        }
        return String(decoding: response.body, as: UTF8.self)
      }
    #expect(bodyString == #"{"result":"ok"}"#)
    #expect(tJSON.streamCancelCount == 1)

    // Buffered operations collect the same stream regardless of its content type.
    let tBuffered = StubHTTPTransport([.stream(chunks: [Data("one".utf8), Data("two".utf8)])])
    let bufferedResp = try await RemoteHTTPClient(transport: tBuffered, retryPolicy: .disabled).data(for: makeRequest())
    #expect(bufferedResp.statusCode == 200)
    #expect(bufferedResp.body == Data("onetwo".utf8))

    // 3. Non-2xx streaming response caps error body at 64 KiB and cancels stream
    let hugeErrorChunks = Array(repeating: Data(repeating: UInt8(ascii: "X"), count: 16_384), count: 8)
    let tHugeErr = StubHTTPTransport([
      .stream(statusCode: 500, headers: HTTPHeaders(["Content-Type": "text/plain"]), chunks: hugeErrorChunks)
    ])
    do {
      try await RemoteHTTPClient(transport: tHugeErr, retryPolicy: .disabled).stream(makeRequest()) { _, _ in }
      Issue.record("Expected 500 failure")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.statusCode == 500)
      #expect(failure.rawBody?.count == 65_536)
    }
    #expect(tHugeErr.streamCancelCount == 1)

    // 4. JSON fallback caps body at 16 MiB
    let oneMiB = Data(repeating: UInt8(ascii: "A"), count: 1024 * 1024)
    let tHugeJSON = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "application/json"]),
        chunks: Array(repeating: oneMiB, count: 17),
      )
    ])
    let capturedLength: Int = try await RemoteHTTPClient(transport: tHugeJSON, retryPolicy: .disabled)
      .stream(makeRequest()) { delivery, _ in
        guard case .buffered(let response) = delivery else { return 0 }
        return response.body.count
      }
    #expect(capturedLength == 16 * 1024 * 1024)
    #expect(tHugeJSON.streamCancelCount == 1)
  }

  // MARK: - Commitment Barrier & Consumer Error Propagation

  @Test("Pre-first-byte commitment barrier prevents retry and authoritatively stamps hadCommittedOutput")
  func commitmentBarrierAndConsumeErrorRules() async throws {
    let virtualClock = VirtualHTTPClock()

    // 1. markCommitted() stops retries even if consume throws retryable RemoteHTTPFailure(hadCommittedOutput: false)
    let tCommitted = StubHTTPTransport([
      .stream(chunks: [Data("data: first\n\n".utf8)])
    ])
    let cCommitted = RemoteHTTPClient(transport: tCommitted, retryPolicy: .default, clock: virtualClock.clock)
    do {
      try await cCommitted.stream(makeRequest()) { delivery, attempt in
        #expect(attempt.isCommitted == false)
        guard case .sse(let events) = delivery else { return }
        for try await _ in events {
          attempt.markCommitted()
          #expect(attempt.isCommitted == true)
          throw RemoteHTTPFailure(
            classification: .remote(.serverError(statusCode: 503, message: "Mid-stream drop")),
            statusCode: 503,
            message: "Mid-stream drop",
            hadCommittedOutput: false,
          )
        }
      }
      Issue.record("Expected failure")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.hadCommittedOutput == true)
      #expect(failure.statusCode == 503)
    }
    #expect(tCommitted.recordedRequests.count == 1)
    #expect(tCommitted.streamCancelCount == 1)

    // 2. initiallyCommitted: true prevents retry even on HTTP 503 before consume runs
    let tInitial = StubHTTPTransport([
      .stream(statusCode: 503, headers: HTTPHeaders(["Content-Type": "application/json"]), chunks: [Data("{}".utf8)])
    ])
    let cInitial = RemoteHTTPClient(transport: tInitial, retryPolicy: .default, clock: virtualClock.clock)
    do {
      try await cInitial.stream(makeRequest(), initiallyCommitted: true) { _, _ in }
      Issue.record("Expected 503 without retry")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.hadCommittedOutput == true)
      #expect(failure.statusCode == 503)
    }
    #expect(tInitial.recordedRequests.count == 1)
    #expect(tInitial.streamCancelCount == 1)

    // 3. Domain errors and CancellationError thrown by consume pass through verbatim without retry
    let tDomain = StubHTTPTransport([
      .stream(chunks: [Data("data: hello\n\n".utf8)]),
      .stream(chunks: [Data("data: never-reached\n\n".utf8)]),
    ])
    let cDomain = RemoteHTTPClient(transport: tDomain, retryPolicy: .default, clock: virtualClock.clock)
    do {
      try await cDomain.stream(makeRequest()) { delivery, _ in
        guard case .sse(let events) = delivery else { return }
        for try await _ in events {
          throw SampleDomainError(code: "schema_mismatch")
        }
      }
      Issue.record("Expected SampleDomainError")
    } catch let error as SampleDomainError {
      #expect(error == SampleDomainError(code: "schema_mismatch"))
    }
    #expect(tDomain.recordedRequests.count == 1)
    #expect(tDomain.streamCancelCount == 1)

    let tConsumerCancel = StubHTTPTransport([.stream(chunks: [Data("data: hello\n\n".utf8)])])
    let cConsumerCancel = RemoteHTTPClient(
      transport: tConsumerCancel,
      retryPolicy: .default,
      clock: virtualClock.clock,
    )
    do {
      try await cConsumerCancel.stream(makeRequest()) { _, _ in
        throw CancellationError()
      }
      Issue.record("Expected CancellationError")
    } catch is CancellationError {
      // expected
    }
    #expect(tConsumerCancel.recordedRequests.count == 1)
    #expect(tConsumerCancel.streamCancelCount == 1)
  }

  // MARK: - Virtual-Clock Millisecond Frame-Level Watchdog & Cancellation

  @Test("Virtual-clock watchdog ignores : keep-alive comments, resets on valid SSEEvent, and cancels underlying stream")
  func virtualClockFrameWatchdogBehavior() async throws {
    // Part 1: Keep-alive comments only -> times out at exact virtual idleTimeout
    let clock1 = VirtualHTTPClock(maxWatchdogPollInterval: .milliseconds(50))
    let control1 = StubHTTPStreamController()
    let transport1 = StubHTTPTransport([.controlledStream(controller: control1)])
    let client1 = RemoteHTTPClient(transport: transport1, retryPolicy: .disabled, clock: clock1.clock)

    let task1 = Task {
      try await client1.stream(makeRequest(), sseIdleTimeout: .milliseconds(200)) { delivery, _ in
        guard case .sse(let events) = delivery else { return }
        for try await _ in events {}
      }
    }

    try await control1.waitUntilAttached()
    await clock1.waitForWatchdogSleep(count: 1)
    control1.yield(": keep-alive\n\n")
    clock1.advance(by: .milliseconds(50))

    await clock1.waitForWatchdogSleep(count: 2)
    control1.yield(": still-just-a-comment\r\n\r\n")
    clock1.advance(by: .milliseconds(50))

    await clock1.waitForWatchdogSleep(count: 3)
    control1.yield("data: partial-without-blank-line\n")
    clock1.advance(by: .milliseconds(50))

    await clock1.waitForWatchdogSleep(count: 4)
    clock1.advance(by: .milliseconds(50))

    do {
      try await task1.value
      Issue.record("Expected idle timeout")
    } catch let failure as RemoteHTTPFailure {
      if case .timeout = failure.classification {
        #expect(failure.hadCommittedOutput == false)
      } else {
        Issue.record("Expected .timeout, got \(failure.classification)")
      }
    }
    #expect(control1.isCancelled == true)
    #expect(transport1.streamCancelCount == 1)

    // Part 2: Valid SSEEvent resets activity timer, allowing total stream duration > idleTimeout
    let clock2 = VirtualHTTPClock(maxWatchdogPollInterval: .milliseconds(50))
    let control2 = StubHTTPStreamController()
    let transport2 = StubHTTPTransport([.controlledStream(controller: control2)])
    let client2 = RemoteHTTPClient(transport: transport2, retryPolicy: .disabled, clock: clock2.clock)

    let (receivedSignal, receivedCont) = AsyncStream<String>.makeStream()
    let task2 = Task {
      try await client2.stream(makeRequest(), sseIdleTimeout: .milliseconds(200)) { delivery, _ in
        guard case .sse(let events) = delivery else { return [String]() }
        var payloads: [String] = []
        for try await event in events {
          payloads.append(event.data)
          receivedCont.yield(event.data)
        }
        receivedCont.finish()
        return payloads
      }
    }

    var signalIter = receivedSignal.makeAsyncIterator()
    try await control2.waitUntilAttached()
    await clock2.waitForWatchdogSleep(count: 1)
    clock2.advance(by: .milliseconds(120))  // t = 120ms (< 200ms)
    await clock2.waitForWatchdogSleep(count: 2)

    control2.yield("data: frame-1\n\n")
    #expect(await signalIter.next() == "frame-1")  // Guarantees recordFrameActivity() ran at t = 120ms

    clock2.advance(by: .milliseconds(120))  // t = 240ms (> 200ms total, 120ms since frame-1)
    await clock2.waitForWatchdogSleep(count: 3)

    control2.yield("data: frame-2\n\n")
    #expect(await signalIter.next() == "frame-2")  // Guarantees recordFrameActivity() ran at t = 240ms

    control2.finish()
    let payloads = try await task2.value
    #expect(payloads == ["frame-1", "frame-2"])
    #expect(transport2.streamCancelCount == 1)

    // Part 3: nil sseIdleTimeout disables the watchdog completely even across long idle pauses.
    let clock3 = VirtualHTTPClock(maxWatchdogPollInterval: .milliseconds(50))
    let control3 = StubHTTPStreamController()
    let transport3 = StubHTTPTransport([.controlledStream(controller: control3)])
    let client3 = RemoteHTTPClient(transport: transport3, retryPolicy: .disabled, clock: clock3.clock)

    let task3 = Task {
      try await client3.stream(makeRequest(), sseIdleTimeout: nil) { delivery, _ in
        guard case .sse(let events) = delivery else { return [String]() }
        var payloads: [String] = []
        for try await event in events {
          payloads.append(event.data)
        }
        return payloads
      }
    }

    try await control3.waitUntilAttached()
    control3.yield(": keep-alive\n\n")
    clock3.advance(by: .seconds(120))
    #expect(clock3.watchdogSleeps.isEmpty)
    control3.yield("data: after-long-idle\n\n")
    control3.finish()
    #expect(try await task3.value == ["after-long-idle"])
    #expect(clock3.watchdogSleeps.isEmpty)
  }

  @Test("Watchdog timeout retries before commit, stops after commit, and yields to Task.isCancelled on race")
  func virtualClockWatchdogRetryAndCancellationRace() async throws {
    // 1. Pre-commit timeout retries and succeeds on attempt 1
    let clockRetry = VirtualHTTPClock(maxWatchdogPollInterval: .milliseconds(50))
    let controlFail = StubHTTPStreamController()
    let transportRetry = StubHTTPTransport([
      .controlledStream(controller: controlFail),
      .stream(chunks: [Data("data: recovered\n\n".utf8)]),
    ])
    let clientRetry = RemoteHTTPClient(
      transport: transportRetry,
      retryPolicy: RetryPolicy(maxRetries: 1),
      clock: clockRetry.clock,
    )

    let retryTask = Task {
      try await clientRetry.stream(makeRequest(), sseIdleTimeout: .milliseconds(100)) { delivery, _ in
        guard case .sse(let events) = delivery else { return "" }
        var out = ""
        for try await event in events {
          out += event.data
        }
        return out
      }
    }

    try await controlFail.waitUntilAttached()
    await clockRetry.waitForWatchdogSleep(count: 1)
    clockRetry.advance(by: .milliseconds(100))

    let recovered = try await retryTask.value
    #expect(recovered == "recovered")
    #expect(controlFail.isCancelled == true)
    #expect(transportRetry.streamCancelCount == 2)
    #expect(clockRetry.retrySleeps == [.milliseconds(500)])

    // 2. Post-commit timeout NEVER retries and stamps hadCommittedOutput == true
    let clockPostCommit = VirtualHTTPClock(maxWatchdogPollInterval: .milliseconds(50))
    let controlPostCommit = StubHTTPStreamController()
    let transportPostCommit = StubHTTPTransport([
      .controlledStream(controller: controlPostCommit),
      .stream(chunks: [Data("data: must-not-retry\n\n".utf8)]),
    ])
    let clientPostCommit = RemoteHTTPClient(
      transport: transportPostCommit,
      retryPolicy: .default,
      clock: clockPostCommit.clock,
    )

    let (committedSignal, committedCont) = AsyncStream<Void>.makeStream()
    let postCommitTask = Task {
      try await clientPostCommit.stream(makeRequest(), sseIdleTimeout: .milliseconds(100)) { delivery, attempt in
        guard case .sse(let events) = delivery else { return }
        for try await _ in events {
          attempt.markCommitted()
          committedCont.yield()
          committedCont.finish()
        }
      }
    }

    try await controlPostCommit.waitUntilAttached()
    await clockPostCommit.waitForWatchdogSleep(count: 1)
    controlPostCommit.yield("data: first-token\n\n")
    var committedIter = committedSignal.makeAsyncIterator()
    await committedIter.next()
    clockPostCommit.advance(by: .milliseconds(100))

    do {
      try await postCommitTask.value
      Issue.record("Expected post-commit timeout failure")
    } catch let failure as RemoteHTTPFailure {
      if case .timeout = failure.classification {
        #expect(failure.hadCommittedOutput == true)
      } else {
        Issue.record("Expected .timeout, got \(failure.classification)")
      }
    }
    #expect(controlPostCommit.isCancelled == true)
    #expect(transportPostCommit.recordedRequests.count == 1)
    #expect(transportPostCommit.streamCancelCount == 1)
    #expect(clockPostCommit.retrySleeps.isEmpty)

    // 3. Race precedence: Task.isCancelled MUST beat didTimeOut and never retry
    let clockRace = VirtualHTTPClock(maxWatchdogPollInterval: .milliseconds(50))
    let controlRace = StubHTTPStreamController()
    let transportRace = StubHTTPTransport([
      .controlledStream(controller: controlRace),
      .stream(chunks: [Data("data: must-not-retry\n\n".utf8)]),
    ])
    let clientRace = RemoteHTTPClient(transport: transportRace, retryPolicy: .default, clock: clockRace.clock)

    let (sawTimeoutStream, sawTimeoutCont) = AsyncStream<Void>.makeStream()
    let (allowRethrowStream, allowRethrowCont) = AsyncStream<Void>.makeStream()

    let raceTask = Task {
      try await clientRace.stream(makeRequest(), sseIdleTimeout: .milliseconds(100)) { delivery, _ in
        guard case .sse(let events) = delivery else { return }
        do {
          for try await _ in events {}
        } catch {
          // Watchdog has already set didTimeOut = true; wait until outer task is cancelled, then rethrow timeout error.
          sawTimeoutCont.yield()
          sawTimeoutCont.finish()
          for await _ in allowRethrowStream { break }
          throw error
        }
      }
    }

    try await controlRace.waitUntilAttached()
    await clockRace.waitForWatchdogSleep(count: 1)
    clockRace.advance(by: .milliseconds(100))

    var sawIter = sawTimeoutStream.makeAsyncIterator()
    await sawIter.next()
    raceTask.cancel()
    allowRethrowCont.yield()
    allowRethrowCont.finish()

    do {
      try await raceTask.value
      Issue.record("Expected CancellationError to beat didTimeOut")
    } catch is CancellationError {
      // expected
    } catch {
      Issue.record("Expected CancellationError, got \(error)")
    }
    #expect(transportRace.recordedRequests.count == 1)
    #expect(transportRace.streamCancelCount == 1)
    #expect(clockRace.retrySleeps.isEmpty)
  }

  @Test("HTTPResponse.cancel immediately aborts sleeping producer and unblocks suspended consumer")
  func stubTransportCancelAbortsProducerImmediately() async throws {
    let transport = StubHTTPTransport([
      .stream(
        chunks: [Data("data: slow\n\n".utf8), Data("data: slower\n\n".utf8)],
        delayPerChunk: .seconds(10),
      )
    ])
    let streamResponse = try await transport.send(makeRequest())

    let start = ContinuousClock.now
    let consumer = Task<Void, any Error> {
      for try await _ in streamResponse.chunks {}
    }

    // Cancel while producer is inside its 10s sleep
    try await Task.sleep(for: .milliseconds(20))
    streamResponse.cancel()

    do {
      try await consumer.value
      Issue.record("Expected CancellationError")
    } catch is CancellationError {
      #expect(ContinuousClock.now - start < .seconds(2))
    }
    #expect(transport.streamCancelCount == 1)
  }

  @Test("Early consumer break deterministically cancels underlying stream and watchdog")
  func earlyConsumerExitCancelsUnderlyingStream() async throws {
    let control = StubHTTPStreamController()
    let transport = StubHTTPTransport([.controlledStream(controller: control)])
    let clock = VirtualHTTPClock(maxWatchdogPollInterval: .milliseconds(50))
    let client = RemoteHTTPClient(transport: transport, retryPolicy: .disabled, clock: clock.clock)

    control.yield("data: [DONE]\n\n")
    let sawDone: Bool = try await client.stream(makeRequest(), sseIdleTimeout: .seconds(5)) { delivery, _ in
      guard case .sse(let events) = delivery else { return false }
      for try await event in events where event.isDoneSentinel {
        return true
      }
      return false
    }

    #expect(sawDone == true)
    #expect(control.isCancelled == true)
    #expect(transport.streamCancelCount == 1)
  }

  @Test("Classifies transport failures: retries network drops, never retries redirectRefused or URLError.cancelled")
  func transportFailureClassificationAndRetries() async throws {
    let clock = VirtualHTTPClock()

    // 1. URLError(.networkConnectionLost) retries and recovers
    let tNet = StubHTTPTransport([
      .error(URLError(.networkConnectionLost)),
      .json(statusCode: 200, body: #"{"recovered":true}"#),
    ])
    let cNet = RemoteHTTPClient(
      transport: tNet,
      retryPolicy: RetryPolicy(maxRetries: 1),
      clock: clock.clock,
    )
    let ok = try await cNet.data(for: makeRequest())
    #expect(ok.statusCode == 200)
    #expect(tNet.recordedRequests.count == 2)
    #expect(clock.retrySleeps == [.milliseconds(500)])

    // 2. RemoteModelError.redirectRefused never retries
    clock.resetRetrySleeps()
    let redirectErr = RemoteModelError.redirectRefused(
      originalURL: URL(string: "https://a.example.com/v1")!,
      redirectedURL: URL(string: "https://b.example.com/v1")!,
      statusCode: 307,
    )
    let tRedirect = StubHTTPTransport([.error(redirectErr)])
    let cRedirect = RemoteHTTPClient(transport: tRedirect, retryPolicy: .default, clock: clock.clock)
    do {
      _ = try await cRedirect.data(for: makeRequest())
      Issue.record("Expected redirectRefused")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.classification == .remote(redirectErr))
      #expect(failure.statusCode == 307)
      #expect(failure.toRemoteError() as? RemoteModelError == redirectErr)
    }
    #expect(tRedirect.recordedRequests.count == 1)
    #expect(clock.retrySleeps.isEmpty)

    // 3. URLError(.cancelled) propagates as CancellationError with zero retries
    let tCancelled = StubHTTPTransport([.error(URLError(.cancelled))])
    let cCancelled = RemoteHTTPClient(transport: tCancelled, retryPolicy: .default, clock: clock.clock)
    do {
      _ = try await cCancelled.data(for: makeRequest())
      Issue.record("Expected CancellationError")
    } catch is CancellationError {
      // expected
    }
    #expect(tCancelled.recordedRequests.count == 1)
    #expect(clock.retrySleeps.isEmpty)

    // 4. RemoteModelError.authenticationChallengeCancelled and URLError(.userCancelledAuthentication) never retry
    let challengeErr = RemoteModelError.authenticationChallengeCancelled(
      authenticationMethod: "NSURLAuthenticationMethodServerTrust",
      host: "api.example.com",
    )
    let tChallenge = StubHTTPTransport([.error(challengeErr)])
    let cChallenge = RemoteHTTPClient(transport: tChallenge, retryPolicy: .default, clock: clock.clock)
    do {
      _ = try await cChallenge.data(for: makeRequest())
      Issue.record("Expected authenticationChallengeCancelled")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.classification == .remote(challengeErr))
      #expect(failure.toRemoteError() as? RemoteModelError == challengeErr)
    }
    #expect(tChallenge.recordedRequests.count == 1)
    #expect(clock.retrySleeps.isEmpty)

    let tUserCancelledAuth = StubHTTPTransport([
      .error(URLError(.userCancelledAuthentication)),
      .error(
        URLError(
          .userCancelledAuthentication,
          userInfo: [
            NSURLErrorFailingURLErrorKey: URL(string: "https://user:secret@api.example.com/v1?token=1")!
          ],
        )),
    ])
    let cUserCancelledAuth = RemoteHTTPClient(transport: tUserCancelledAuth, retryPolicy: .default, clock: clock.clock)
    do {
      _ = try await cUserCancelledAuth.data(for: makeRequest())
      Issue.record("Expected userCancelledAuthentication failure")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.classification.isRetryable == false)
      #expect(
        failure.classification
          == .remote(.authenticationChallengeCancelled(authenticationMethod: nil, host: nil)))
    }
    do {
      _ = try await cUserCancelledAuth.data(for: makeRequest())
      Issue.record("Expected userCancelledAuthentication failure with host")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.classification.isRetryable == false)
      #expect(
        failure.classification
          == .remote(.authenticationChallengeCancelled(authenticationMethod: nil, host: "api.example.com")))
    }
    #expect(tUserCancelledAuth.recordedRequests.count == 2)
    #expect(clock.retrySleeps.isEmpty)
  }

  @Test("Classifies HTTP 410 and 415 as incompatibleEndpoint and validates new local RemoteModelError cases")
  func endpointStatusAndLocalErrorCases() async throws {
    let clock = VirtualHTTPClock()
    for status in [410, 415] {
      let transport = StubHTTPTransport([
        .json(statusCode: status, body: #"{"error":{"code":"unsupported","message":"Bad target"}}"#)
      ])
      let client = RemoteHTTPClient(transport: transport, retryPolicy: .default, clock: clock.clock)
      do {
        _ = try await client.data(for: makeRequest())
        Issue.record("Expected incompatibleEndpoint for HTTP \(status)")
      } catch let failure as RemoteHTTPFailure {
        if case .remote(.incompatibleEndpoint(let codeStatus, let providerCode, _)) = failure.classification {
          #expect(codeStatus == status)
          #expect(providerCode == "unsupported")
          #expect(!failure.classification.isRetryable)
        } else {
          Issue.record("Expected incompatibleEndpoint, got \(failure.classification)")
        }
      }
      #expect(transport.recordedRequests.count == 1)
    }

    let localCases: [(RemoteModelError, String)] = [
      (.invalidConfiguration(message: "secret https://u:p@example.test/v1?k=1"), "Invalid configuration"),
      (.invalidRequest(message: "secret https://u:p@example.test/v1?k=1"), "Invalid request"),
      (.unsupportedEnvironment(message: "secret https://u:p@example.test/v1?k=1"), "Unsupported environment"),
      (.responseInterrupted(message: "secret https://u:p@example.test/v1?k=1"), "Response interrupted"),
      (.providerError(message: "secret https://u:p@example.test/v1?k=1"), "Provider error"),
      (.transportFailure(message: "secret https://u:p@example.test/v1?k=1"), "HTTP transport failure"),
    ]
    for (error, expectedSummary) in localCases {
      #expect(error.statusCode == nil)
      #expect(error.providerCode == nil)
      #expect(error.retryAfter == nil)
      #expect(!error.isRetryable)
      #expect(error.message == "secret https://u:p@example.test/v1?k=1")
      #expect(error.description == expectedSummary)
      #expect(error.errorDescription == expectedSummary)
      #expect(!String(describing: error).contains("secret"))
      let redacted = error.redactingDetails(EndpointURLResolver.redactingURLs(in:))
      let detail = redacted.message ?? ""
      #expect(!detail.contains("u:p"))
      #expect(!detail.contains("k=1"))
      #expect(detail.contains("https://example.test/v1"))
    }

    let codedProviderError = RemoteModelError.providerError(
      providerCode: "api_error https://u:p@example.test/v1?k=1",
      message: "secret https://u:p@example.test/v1?k=1",
    )
    #expect(codedProviderError.statusCode == nil)
    #expect(codedProviderError.providerCode == "api_error https://u:p@example.test/v1?k=1")
    #expect(!codedProviderError.isRetryable)
    #expect(codedProviderError.description == "Provider error")
    let redactedCoded = codedProviderError.redactingDetails(EndpointURLResolver.redactingURLs(in:))
    #expect(redactedCoded.providerCode == "api_error https://example.test/v1")
    #expect(redactedCoded.message == "secret https://example.test/v1")
  }

  @Test("Detached watchdog triggers cleanly when stream is initiated from @MainActor")
  @MainActor
  func mainActorCallerWatchdogDetachedExecution() async throws {
    let clock = VirtualHTTPClock(maxWatchdogPollInterval: .milliseconds(50))
    let control = StubHTTPStreamController()
    let transport = StubHTTPTransport([.controlledStream(controller: control)])
    let client = RemoteHTTPClient(transport: transport, retryPolicy: .disabled, clock: clock.clock)

    let driver = Task.detached {
      try await control.waitUntilAttached()
      await clock.waitForWatchdogSleep(count: 1)
      clock.advance(by: .milliseconds(100))
    }

    do {
      try await client.stream(makeRequest(), sseIdleTimeout: .milliseconds(100)) { delivery, _ in
        guard case .sse(let events) = delivery else { return }
        for try await _ in events {}
      }
      Issue.record("Expected timeout on MainActor-initiated stream")
    } catch let failure as RemoteHTTPFailure {
      if case .timeout = failure.classification {
        // expected
      } else {
        Issue.record("Expected .timeout, got \(failure.classification)")
      }
    }
    try await driver.value
    #expect(control.isCancelled == true)
    #expect(transport.streamCancelCount == 1)
  }

  // MARK: - Real Loopback Keep-Alive Watchdog Integration

  @Test("Loopback SSE idle watchdog times out on : keep-alive comments and stays alive on real SSE frames")
  func loopbackSSEKeepAliveWatchdog() async throws {
    // Part 1: Keep-alive comments only -> MUST trigger .timeout via RemoteHTTPClient
    let sawDisconnect = Mutex<Bool>(false)
    let keepAliveServer = try await LoopbackHTTPServer.start { _, connection in
      do {
        try await connection.startChunkedResponse(
          statusCode: 200,
          headers: [("Content-Type", "text/event-stream")],
        )
        for _ in 0..<80 {
          if connection.isClientDisconnected || Task.isCancelled {
            sawDisconnect.withLock { $0 = true }
            break
          }
          try await connection.sendChunk(Data(": keep-alive\n\n".utf8))
          try await Task.sleep(for: .milliseconds(40))
        }
        try? await connection.finishChunkedResponse()
      } catch {
        sawDisconnect.withLock { $0 = true }
        connection.close()
      }
    }
    defer { keepAliveServer.stop() }

    let dedicated = HTTPTransports.makeDedicated()
    defer { dedicated.close() }
    let client = RemoteHTTPClient(transport: dedicated.transport, retryPolicy: .disabled)

    let startInstant = ContinuousClock.now
    var timedOut = false
    do {
      try await client.stream(
        HTTPRequest(
          method: "POST",
          url: keepAliveServer.baseURL.appendingPathComponent("sse-keepalive"),
          headers: ["Accept": "text/event-stream"],
          timeout: .seconds(10),
        ),
        sseIdleTimeout: .milliseconds(250),
      ) { delivery, _ in
        guard case .sse(let events) = delivery else { return }
        for try await _ in events {}
      }
    } catch let failure as RemoteHTTPFailure {
      if case .timeout = failure.classification {
        timedOut = true
      } else {
        Issue.record("Expected .timeout failure, got \(failure.classification)")
      }
    } catch {
      Issue.record("Expected RemoteHTTPFailure(.timeout), got \(error)")
    }

    let elapsed = ContinuousClock.now - startInstant
    #expect(timedOut == true)
    #expect(elapsed < .seconds(2))

    // Part 2: Real SSE frames spaced 100ms apart (total 400ms > 300ms idle timeout) -> MUST succeed
    let liveServer = try await LoopbackHTTPServer.start { _, connection in
      do {
        try await connection.startChunkedResponse(
          statusCode: 200,
          headers: [("Content-Type", "text/event-stream")],
        )
        for i in 1...4 {
          try await Task.sleep(for: .milliseconds(100))
          try await connection.sendChunk(Data("data: {\"n\":\(i)}\n\n".utf8))
        }
        try await connection.finishChunkedResponse()
      } catch {
        connection.close()
      }
    }
    defer { liveServer.stop() }

    let events: [SSEEvent] = try await client.stream(
      HTTPRequest(
        method: "POST",
        url: liveServer.baseURL.appendingPathComponent("sse-live"),
        headers: ["Accept": "text/event-stream"],
        timeout: .seconds(10),
      ),
      sseIdleTimeout: .milliseconds(300),
    ) { delivery, _ in
      guard case .sse(let stream) = delivery else { return [] }
      var received: [SSEEvent] = []
      for try await event in stream {
        received.append(event)
      }
      return received
    }

    #expect(events.count == 4)
    #expect(events.map(\.data) == [#"{"n":1}"#, #"{"n":2}"#, #"{"n":3}"#, #"{"n":4}"#])
  }

  @Test("StubHTTPStreamController handles pre-cancelled waiters, FIFO chunks, and buffered read cancellation")
  func stubControllerCancellationAndOrdering() async throws {
    // 1. Pre-cancelled task must not hang in waitUntilAttached() or waitUntilCancelled()
    let idleController = StubHTTPStreamController()
    let preCancelledAttach = Task {
      try await idleController.waitUntilAttached()
    }
    preCancelledAttach.cancel()
    do {
      try await preCancelledAttach.value
      Issue.record("Expected CancellationError from waitUntilAttached")
    } catch is CancellationError {
      // expected
    }

    let preCancelledCancel = Task {
      try await idleController.waitUntilCancelled()
    }
    preCancelledCancel.cancel()
    do {
      try await preCancelledCancel.value
      Issue.record("Expected CancellationError from waitUntilCancelled")
    } catch is CancellationError {
      // expected
    }

    // 2. Pre-buffered chunks must arrive before post-attach yield/finish in strict FIFO order
    let fifoController = StubHTTPStreamController()
    fifoController.yield("A")
    let fifoTransport = StubHTTPTransport([.controlledStream(controller: fifoController)])
    let readTask = Task {
      let response = try await fifoTransport.send(makeRequest())
      var data = Data()
      for try await chunk in response.chunks { data.append(chunk) }
      return data
    }
    try await fifoController.waitUntilAttached()
    fifoController.yield("B")
    fifoController.finish()
    let data = try await readTask.value
    #expect(String(data: data, encoding: .utf8) == "AB")
    #expect(fifoController.isCancelled == false)

    // 2b. Normal EOF must not mark the controller as cancelled.
    let eofController = StubHTTPStreamController()
    let eofTransport = StubHTTPTransport([.controlledStream(controller: eofController)])
    let eofStream = try await eofTransport.send(makeRequest())
    eofController.yield("ok")
    eofController.finish()
    var eofData = Data()
    for try await chunk in eofStream.chunks {
      eofData.append(chunk)
    }
    #expect(String(data: eofData, encoding: .utf8) == "ok")
    #expect(eofController.isCancelled == false)

    // 3. Cancelling a task suspended inside data(for:) .controlledStream notifies controller and throws CancellationError
    let cancelController = StubHTTPStreamController()
    let cancelTransport = StubHTTPTransport([.controlledStream(controller: cancelController)])
    let dataTask = Task {
      try await RemoteHTTPClient(transport: cancelTransport).data(for: makeRequest())
    }
    try await cancelController.waitUntilAttached()
    cancelController.yield("partial")
    dataTask.cancel()
    try await cancelController.waitUntilCancelled()
    do {
      _ = try await dataTask.value
      Issue.record("Expected CancellationError from cancelled data(for:) controlledStream")
    } catch is CancellationError {
      // expected
    }
  }

  @Test("Closing a dedicated transport rejects the very next queued SSE event")
  func closeQueuedEvents() async throws {
    let server = try await LoopbackHTTPServer.start { _, connection in
      try? await connection.sendResponse(
        statusCode: 200,
        headers: [("Content-Type", "text/event-stream")],
        body: Data("data: first\n\ndata: second\n\n".utf8),
      )
    }
    defer { server.stop() }
    let dedicated = HTTPTransports.makeDedicated()
    let client = RemoteHTTPClient(transport: dedicated.transport)
    await #expect(throws: CancellationError.self) {
      try await client.stream(HTTPRequest(url: server.baseURL)) { delivery, _ in
        guard case .sse(let events) = delivery else {
          Issue.record("Expected event stream")
          return
        }
        var reader = events.makeAsyncIterator()
        #expect(try await reader.next()?.data == "first")
        dedicated.close()
        let extra = try await reader.next()
        Issue.record("Unexpected read after close: \(String(describing: extra))")
      }
    }
  }

  @Test("Built-in transport and client bound non-success responses at 64 KiB")
  func streamingErrorBodyHonorsFixedLimit() async throws {
    let padding = String(repeating: "z", count: 72_000)
    let largeErrorJSON = Data(
      #"{"error":{"message":"\#(padding)","code":"large_stream_error"}}"#.utf8
    )
    #expect(largeErrorJSON.count > RemoteHTTPClient.maxErrorBodyBytes)

    let server = try await LoopbackHTTPServer.start { _, connection in
      try? await connection.sendResponse(
        statusCode: 500,
        statusText: "Internal Server Error",
        headers: [("Content-Type", "application/json")],
        body: largeErrorJSON,
      )
    }
    defer { server.stop() }

    let request = HTTPRequest(
      method: "POST",
      url: server.baseURL.appendingPathComponent("stream-err"),
      headers: ["Accept": "text/event-stream"],
      timeout: .seconds(10),
    )

    let client = RemoteHTTPClient(retryPolicy: .disabled)
    do {
      try await client.stream(request) { _, _ in }
      Issue.record("Expected bounded RemoteHTTPFailure")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.statusCode == 500)
      #expect(failure.rawBody?.count == 65_536)
      #expect(failure.providerCode == nil)
    }
  }

  @Test(
    "Forwards 2xx response Retry-After into embedded errors, preserves timeout retryAfter, and guards x-should-retry")
  func embeddedErrorRetryAfterTimeoutBackoffAndShouldRetryGuard() async throws {
    let virtualClock = VirtualHTTPClock()
    let policy = RetryPolicy(longestServerWait: .seconds(5))

    // 1. Streaming 200 SSE response with Retry-After forwards delay to attempt.decodeEmbeddedError
    //    without treating HTTP 200 as an HTTP error statusCode.
    let tSSE = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream", "Retry-After": "3"]),
        chunks: [Data("data: {\"error\":{\"code\":\"overloaded\",\"message\":\"Busy\"}}\n\n".utf8)],
      ),
      .stream(chunks: [Data("data: {\"ok\":true}\n\n".utf8)]),
    ])
    let cSSE = RemoteHTTPClient(transport: tSSE, retryPolicy: policy, clock: virtualClock.clock)
    let sseRecovered: Bool = try await cSSE.stream(makeRequest()) { delivery, attempt in
      guard case .sse(let events) = delivery else { return false }
      for try await event in events {
        let obj = try JSONObject.parse(event.data)
        if let errorValue = obj["error"], !errorValue.isNull {
          let failure = attempt.decodeEmbeddedError(from: obj)
          #expect(failure.statusCode == nil)
          #expect(failure.classification.retryAfter == .seconds(3))
          throw failure
        }
        attempt.markCommitted()
        return true
      }
      return false
    }
    #expect(sseRecovered == true)
    #expect(tSSE.recordedRequests.count == 2)
    #expect(virtualClock.retrySleeps == [.seconds(3)])
    virtualClock.resetRetrySleeps()

    // 2. Buffered 200 response with retry-after-ms forwards delay to attempt.decodeEmbeddedError
    //    for embedded timeout errors and honors longestServerWait.
    let tBufferedTimeout = StubHTTPTransport([
      .json(
        statusCode: 200,
        headers: ["Content-Type": "application/json", "retry-after-ms": "2500"],
        body: #"{"error":{"code":"deadline_exceeded","message":"Timed out"}}"#,
      ),
      .json(statusCode: 200, body: #"{"ok":true}"#),
    ])
    let cBuffered = RemoteHTTPClient(transport: tBufferedTimeout, retryPolicy: policy, clock: virtualClock.clock)
    let bufferedRecovered: Bool = try await cBuffered.stream(makeRequest(), mode: .buffered) { delivery, attempt in
      guard case .buffered(let response) = delivery else { return false }
      let obj = try JSONObject.parse(response.body)
      if let errorValue = obj["error"], !errorValue.isNull {
        let failure = attempt.decodeEmbeddedError(from: obj)
        #expect(failure.statusCode == nil)
        #expect(
          failure.classification
            == .timeout(
              statusCode: nil, retryAfter: .milliseconds(2500), providerCode: "deadline_exceeded",
              message: "Timed out",
            ))
        #expect(failure.classification.retryAfter == .milliseconds(2500))
        throw failure
      }
      return true
    }
    #expect(bufferedRecovered == true)
    #expect(tBufferedTimeout.recordedRequests.count == 2)
    #expect(virtualClock.retrySleeps == [.milliseconds(2500)])
    virtualClock.resetRetrySleeps()

    // 3. HTTP 504 timeout preserves Retry-After and fails fast when Retry-After exceeds longestServerWait.
    let t504FastFail = StubHTTPTransport([
      .json(
        statusCode: 504,
        headers: ["Retry-After": "10"],
        body: #"{"error":{"message":"Gateway timeout"}}"#,
      )
    ])
    let c504 = RemoteHTTPClient(transport: t504FastFail, retryPolicy: policy, clock: virtualClock.clock)
    do {
      _ = try await c504.data(for: makeRequest())
      Issue.record("Expected HTTP 504 timeout to fail fast when Retry-After exceeds longestServerWait")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.statusCode == 504)
      #expect(
        failure.classification
          == .timeout(statusCode: 504, retryAfter: .seconds(10), providerCode: nil, message: "Gateway timeout"))
      #expect(failure.classification.retryAfter == .seconds(10))
    }
    #expect(t504FastFail.recordedRequests.count == 1)
    #expect(virtualClock.retrySleeps.isEmpty)

    // 4. HTTP 200 with x-should-retry: true MUST NOT turn a non-retryable embedded error into retryable.
    let t200ShouldRetry = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream", "x-should-retry": "true"]),
        chunks: [Data("data: {\"error\":{\"code\":\"invalid_request\",\"message\":\"Bad input\"}}\n\n".utf8)],
      ),
      .stream(chunks: [Data("data: {\"ok\":true}\n\n".utf8)]),
    ])
    let c200Guard = RemoteHTTPClient(transport: t200ShouldRetry, retryPolicy: policy, clock: virtualClock.clock)
    do {
      try await c200Guard.stream(makeRequest()) { delivery, attempt in
        guard case .sse(let events) = delivery else { return }
        for try await event in events {
          let obj = try JSONObject.parse(event.data)
          throw attempt.decodeEmbeddedError(from: obj)
        }
      }
      Issue.record("Expected non-retryable embedded error without retry")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.statusCode == nil)
      #expect(failure.shouldRetryHeader == true)
      #expect(
        failure.classification
          == .remote(.providerError(providerCode: "invalid_request", message: "Bad input")))
    }
    #expect(t200ShouldRetry.recordedRequests.count == 1)
    #expect(virtualClock.retrySleeps.isEmpty)

    // 5. Real non-2xx HTTP failure (statusCode != nil) with x-should-retry: true still retries,
    //    and HTTP 200 x-should-retry: false still suppresses retries on embedded transient errors.
    let t409Retry = StubHTTPTransport([
      .json(
        statusCode: 409,
        headers: ["x-should-retry": "true"],
        body: #"{"error":{"message":"Lock conflict"}}"#,
      ),
      .json(statusCode: 200, body: #"{"ok":true}"#),
    ])
    let c409 = RemoteHTTPClient(transport: t409Retry, retryPolicy: policy, clock: virtualClock.clock)
    let conflictResp = try await c409.data(for: makeRequest())
    #expect(conflictResp.statusCode == 200)
    #expect(t409Retry.recordedRequests.count == 2)
    virtualClock.resetRetrySleeps()

    let t200NoRetry = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream", "x-should-retry": "false"]),
        chunks: [Data("data: {\"error\":{\"code\":\"overloaded\",\"message\":\"Busy\"}}\n\n".utf8)],
      )
    ])
    let c200NoRetry = RemoteHTTPClient(transport: t200NoRetry, retryPolicy: policy, clock: virtualClock.clock)
    do {
      try await c200NoRetry.stream(makeRequest()) { delivery, attempt in
        guard case .sse(let events) = delivery else { return }
        for try await event in events {
          throw attempt.decodeEmbeddedError(from: try JSONObject.parse(event.data))
        }
      }
      Issue.record("Expected embedded overloaded failure without retry when x-should-retry: false")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.statusCode == nil)
      #expect(failure.shouldRetryHeader == false)
    }
    #expect(t200NoRetry.recordedRequests.count == 1)

    // 6. 2xx SSE idle timeout and pre-commit stream drop honor x-should-retry: false and Retry-After.
    let timeoutController = StubHTTPStreamController()
    let tTimeoutNoRetry = StubHTTPTransport([
      .controlledStream(
        statusCode: 200,
        headers: HTTPHeaders([
          "Content-Type": "text/event-stream",
          "x-should-retry": "false",
          "Retry-After": "4",
        ]),
        controller: timeoutController,
      ),
      .stream(chunks: [Data("data: ok\n\n".utf8)]),
    ])
    let cTimeoutNoRetry = RemoteHTTPClient(transport: tTimeoutNoRetry, retryPolicy: policy, clock: virtualClock.clock)
    let timeoutTask = Task {
      try await cTimeoutNoRetry.stream(makeRequest(), sseIdleTimeout: .milliseconds(100)) { delivery, _ in
        guard case .sse(let events) = delivery else { return }
        for try await _ in events {}
      }
    }
    try await timeoutController.waitUntilAttached()
    await virtualClock.waitForWatchdogSleep(count: 1)
    virtualClock.advance(by: .milliseconds(100))
    do {
      try await timeoutTask.value
      Issue.record("Expected idle timeout without retry when x-should-retry: false")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.shouldRetryHeader == false)
      #expect(failure.classification.retryAfter == .seconds(4))
    }
    #expect(tTimeoutNoRetry.recordedRequests.count == 1)

    let tDropNoRetry = StubHTTPTransport([
      .stream(
        statusCode: 200,
        headers: HTTPHeaders(["Content-Type": "text/event-stream", "x-should-retry": "false"]),
        chunks: [],
        trailingError: URLError(.networkConnectionLost),
      ),
      .stream(chunks: [Data("data: ok\n\n".utf8)]),
    ])
    let cDropNoRetry = RemoteHTTPClient(transport: tDropNoRetry, retryPolicy: policy, clock: virtualClock.clock)
    do {
      try await cDropNoRetry.stream(makeRequest()) { delivery, _ in
        guard case .sse(let events) = delivery else { return }
        for try await _ in events {}
      }
      Issue.record("Expected networkUnavailable without retry when x-should-retry: false")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.shouldRetryHeader == false)
    }
    #expect(tDropNoRetry.recordedRequests.count == 1)
  }

  @Test("Decodes FastAPI/Pydantic HTTP 422 array-valued detail[] into readable messages and providerCode")
  func decodesFastAPI422ValidationDetailArray() async throws {
    let pydantic422 = #"""
      {
        "detail": [
          {
            "type": "extra_forbidden",
            "loc": ["body", "stream_options"],
            "msg": "Extra inputs are not permitted",
            "input": { "include_usage": true }
          },
          {
            "type": "missing",
            "loc": ["body", "messages", 0, "role"],
            "msg": "Field required"
          }
        ]
      }
      """#
    let transport = StubHTTPTransport([.json(statusCode: 422, body: pydantic422)])
    let client = RemoteHTTPClient(transport: transport, retryPolicy: .disabled)
    do {
      _ = try await client.data(for: makeRequest())
      Issue.record("Expected HTTP 422 RemoteHTTPFailure")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.statusCode == 422)
      #expect(failure.providerCode == "extra_forbidden")
      #expect(
        failure.message
          == "body.stream_options: Extra inputs are not permitted; body.messages.0.role: Field required"
      )
      if case .remote(.httpError(let status, let code, _, let msg)) = failure.classification {
        #expect(status == 422)
        #expect(code == "extra_forbidden")
        #expect(msg.contains("body.stream_options: Extra inputs are not permitted"))
      } else {
        Issue.record("Expected RemoteModelError.httpError(422), got \(failure.classification)")
      }
    }

    // Flat 200 envelope detection requires Pydantic's (loc, msg, type) shape (OpenAI family only).
    let flatEnvelope = try JSONObject.parse(pydantic422)
    #expect(WireErrorFamily.openAI.hasFlatErrorEnvelope(in: flatEnvelope) == true)
    #expect(WireErrorFamily.gemini.hasFlatErrorEnvelope(in: flatEnvelope) == false)
    let errorsArray = try JSONObject.parse(#"{"errors":[{"code":"rate_limit_exceeded","message":"Slow"}]}"#)
    #expect(WireErrorFamily.gemini.hasExplicitEmbeddedError(in: errorsArray) == true)
    #expect(WireErrorFamily.openAI.hasExplicitEmbeddedError(in: errorsArray) == false)
    let emptyDetail = try JSONObject.parse(#"{"detail":[]}"#)
    #expect(WireErrorFamily.openAI.hasFlatErrorEnvelope(in: emptyDetail) == false)
    let nonErrorObjectDetail = try JSONObject.parse(#"{"detail":{"type":"heartbeat"}}"#)
    #expect(WireErrorFamily.openAI.hasFlatErrorEnvelope(in: nonErrorObjectDetail) == false)
    let nonErrorArrayDetail = try JSONObject.parse(#"{"detail":[{"type":"info"}]}"#)
    #expect(WireErrorFamily.openAI.hasFlatErrorEnvelope(in: nonErrorArrayDetail) == false)
    let nonErrorMetadataWithMessage = try JSONObject.parse(#"{"detail":[{"type":"info","message":"heartbeat"}]}"#)
    #expect(WireErrorFamily.openAI.hasFlatErrorEnvelope(in: nonErrorMetadataWithMessage) == false)

    // Actual HTTP 422 failures still extract messages permissively even without `loc`.
    let permissiveTransport = StubHTTPTransport([
      .json(statusCode: 422, body: #"{"detail":[{"type":"value_error","message":"Bad payload"}]}"#)
    ])
    let permissiveClient = RemoteHTTPClient(transport: permissiveTransport, retryPolicy: .disabled)
    do {
      _ = try await permissiveClient.data(for: makeRequest())
      Issue.record("Expected HTTP 422 RemoteHTTPFailure")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.statusCode == 422)
      #expect(failure.providerCode == "value_error")
      #expect(failure.message == "Bad payload")
    }

    // Custom Pydantic validation types like `"timeout"` MUST stay diagnostic-only and NEVER hijack provider classification or trigger retries.
    let virtualClock = VirtualHTTPClock()
    let timeoutTyped422 = #"{"detail":[{"loc":["body","timeout"],"msg":"Must be positive","type":"timeout"}]}"#
    let noRetryTransport = StubHTTPTransport([
      .json(statusCode: 422, body: timeoutTyped422),
      .json(statusCode: 200, body: #"{"ok":true}"#),
    ])
    let noRetryClient = RemoteHTTPClient(
      transport: noRetryTransport,
      retryPolicy: .default,
      clock: virtualClock.clock,
    )
    do {
      _ = try await noRetryClient.data(for: makeRequest())
      Issue.record("Expected non-retryable HTTP 422 RemoteHTTPFailure")
    } catch let failure as RemoteHTTPFailure {
      #expect(failure.statusCode == 422)
      #expect(failure.providerCode == "timeout")
      #expect(failure.message == "body.timeout: Must be positive")
      #expect(failure.classification.isRetryable == false)
      if case .remote(.httpError(let status, let code, _, let msg)) = failure.classification {
        #expect(status == 422)
        #expect(code == "timeout")
        #expect(msg == "body.timeout: Must be positive")
      } else {
        Issue.record("Expected RemoteModelError.httpError(422), got \(failure.classification)")
      }
    }
    #expect(noRetryTransport.recordedRequests.count == 1)

    // Root-level Pydantic validation errors with empty `loc: []` are recognized by flat-envelope detection
    // and format cleanly without a leading path separator, including during model discovery.
    let rootValidationBody = #"{"detail":[{"loc":[],"msg":"Invalid input","type":"value_error"}]}"#
    let rootEnvelope = try JSONObject.parse(rootValidationBody)
    #expect(WireErrorFamily.openAI.hasFlatErrorEnvelope(in: rootEnvelope) == true)
    let rootFailure = RemoteHTTPClient.decodeEmbeddedError(from: rootEnvelope)
    #expect(rootFailure.providerCode == "value_error")
    #expect(rootFailure.message == "Invalid input")
    let endpoint = RemoteEndpoint.openAI(
      authentication: .none,
      transport: StubHTTPTransport([.json(body: rootValidationBody)]),
    )
    do {
      _ = try await endpoint.listModels(retryPolicy: .disabled)
      Issue.record("Expected a root-level Pydantic error during discovery")
    } catch let error as RemoteModelError {
      guard case .providerError(let code, let detail) = error else { throw error }
      #expect(code == "value_error")
      #expect(error.providerCode == "value_error")
      #expect(detail == "Invalid input")
      #expect(!error.localizedDescription.contains("Invalid input"))
    }
  }

  @Test(
    "Routes deterministic TLS/ATS/URL/custom transport errors to non-retryable transportFailure and keeps transient connectivity errors retryable"
  )
  func transportFailureVsNetworkUnavailableClassificationAndRetries() async throws {
    let virtualClock = VirtualHTTPClock()

    let deterministicCodes: [URLError.Code] = [
      .secureConnectionFailed,
      .serverCertificateHasBadDate,
      .serverCertificateUntrusted,
      .serverCertificateHasUnknownRoot,
      .serverCertificateNotYetValid,
      .clientCertificateRejected,
      .clientCertificateRequired,
      .appTransportSecurityRequiresSecureConnection,
      .badURL,
      .unsupportedURL,
      .cannotLoadFromNetwork,
    ]
    for code in deterministicCodes {
      let transport = StubHTTPTransport([.error(URLError(code)), .json(body: #"{"ok":true}"#)])
      let client = RemoteHTTPClient(transport: transport, retryPolicy: .default, clock: virtualClock.clock)
      do {
        _ = try await client.data(for: makeRequest())
        Issue.record("Expected non-retryable transportFailure for URLError.\(code)")
      } catch let failure as RemoteHTTPFailure {
        guard case .remote(let remote) = failure.classification,
          case .transportFailure = remote
        else {
          Issue.record("Expected transportFailure for URLError.\(code), got \(failure.classification)")
          continue
        }
        #expect(remote.isRetryable == false)
        #expect(remote.description == "HTTP transport failure")
        #expect(remote.message != nil)
        #expect((failure.toRemoteError() as? URLError)?.code == code)
      }
      #expect(transport.recordedRequests.count == 1)
    }

    // Unknown custom HTTPTransport error -> non-retryable transportFailure on inference, original error on discovery.
    struct AppTransportError: Error, Equatable {
      let token = "secret-app-token"
    }
    let customErr = AppTransportError()
    let customTransport = StubHTTPTransport([.error(customErr), .json(body: #"{"ok":true}"#)])
    let customClient = RemoteHTTPClient(transport: customTransport, retryPolicy: .default, clock: virtualClock.clock)
    do {
      _ = try await customClient.data(for: makeRequest())
      Issue.record("Expected non-retryable transportFailure for custom HTTPTransport error")
    } catch let failure as RemoteHTTPFailure {
      guard case RemoteModelError.transportFailure(let msg) = failure.toFoundationModelsError() else {
        Issue.record("Expected transportFailure for custom error, got \(failure.toFoundationModelsError())")
        return
      }
      #expect(!msg.contains("secret-app-token"))
      #expect(failure.toRemoteError() as? AppTransportError == customErr)
    }
    #expect(customTransport.recordedRequests.count == 1)

    // Genuinely transient connectivity URLErrors and explicit RemoteModelError.networkUnavailable stay retryable.
    let transientCodes: [URLError.Code] = [
      .notConnectedToInternet,
      .networkConnectionLost,
      .cannotFindHost,
      .cannotConnectToHost,
      .dnsLookupFailed,
      .internationalRoamingOff,
      .callIsActive,
      .dataNotAllowed,
      .resourceUnavailable,
    ]
    for code in transientCodes {
      let transport = StubHTTPTransport([.error(URLError(code)), .json(body: #"{"ok":true}"#)])
      let client = RemoteHTTPClient(transport: transport, retryPolicy: .default, clock: virtualClock.clock)
      let response = try await client.data(for: makeRequest())
      #expect(response.statusCode == 200)
      #expect(transport.recordedRequests.count == 2)
    }

    let explicitNetworkTransport = StubHTTPTransport([
      .error(RemoteModelError.networkUnavailable(message: "Custom socket reset")),
      .json(body: #"{"ok":true}"#),
    ])
    let explicitClient = RemoteHTTPClient(
      transport: explicitNetworkTransport, retryPolicy: .default, clock: virtualClock.clock,
    )
    let explicitResponse = try await explicitClient.data(for: makeRequest())
    #expect(explicitResponse.statusCode == 200)
    #expect(explicitNetworkTransport.recordedRequests.count == 2)
  }

  @Test("RemoteModelError.message returns associated detail for message-carrying cases and nil otherwise")
  func remoteModelErrorMessageAccessor() throws {
    let url = try #require(URL(string: "https://example.test/v1"))
    let withMessages: [RemoteModelError] = [
      .invalidConfiguration(message: "m1"),
      .invalidRequest(message: "m2"),
      .unsupportedEnvironment(message: "m3"),
      .missingCredentials(message: "m4"),
      .unauthorized(statusCode: 401, providerCode: "auth", message: "m5"),
      .forbidden(statusCode: 403, providerCode: "perm", message: "m6"),
      .quotaExceeded(statusCode: 402, providerCode: "quota", message: "m7"),
      .incompatibleEndpoint(statusCode: 404, providerCode: "not_found", message: "m8"),
      .responseInterrupted(message: "m9"),
      .providerError(providerCode: "unsupported_parameter", message: "m10"),
      .networkUnavailable(message: "m11"),
      .transportFailure(message: "m12"),
      .serverError(statusCode: 503, providerCode: "overloaded", retryAfter: nil, message: "m13"),
      .httpError(statusCode: 418, providerCode: "teapot", retryAfter: nil, message: "m14"),
    ]
    for (idx, error) in withMessages.enumerated() {
      #expect(error.message == "m\(idx + 1)")
      #expect(!error.description.contains("m\(idx + 1)"))
    }

    let withoutMessages: [RemoteModelError] = [
      .redirectRefused(originalURL: url, redirectedURL: url, statusCode: 302),
      .authenticationChallengeCancelled(authenticationMethod: "tls", host: "example.test"),
    ]
    for error in withoutMessages {
      #expect(error.message == nil)
    }
  }
}
