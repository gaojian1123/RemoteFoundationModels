import Foundation
import Synchronization
import Testing
import RemoteFoundationModelsWire

@Suite("RetryPolicy and Pre-First-Byte RetryExecutor")
struct RetryPolicyTests {
    @Test("Defaults to maxRetries == 2 and retries transient failures up to the limit")
    func retriesTransientFailuresUpToLimit() async throws {
        #expect(RetryPolicy.default.maxRetries == 2)

        let sleeps = Mutex<[Duration]>([])
        let attempts = Mutex<Int>(0)

        let executor = RetryExecutor(
            policy: RetryPolicy(
                maxRetries: 2,
                initialDelay: .milliseconds(500),
                maxDelay: .seconds(4),
                longestServerWait: .seconds(30),
                jitterFactor: 0.0
            ),
            sleep: { duration in
                sleeps.withLock { $0.append(duration) }
            },
            randomUnit: { 0.5 }
        )

        let result: String = try await executor.execute(
            hasCommittedOutput: { false },
            operation: {
                let n = attempts.withLock { count -> Int in
                    count += 1
                    return count
                }
                if n < 3 {
                    throw WireRetryableError(
                        classification: .remote(.serverError(statusCode: 503, message: "Temporary outage")),
                        shouldRetryHeader: nil
                    )
                }
                return "recovered"
            }
        )

        #expect(result == "recovered")
        #expect(attempts.withLock { $0 } == 3)
        #expect(sleeps.withLock { $0 } == [.milliseconds(500), .seconds(1)])
    }

    @Test("Honors x-should-retry: false and never retries quotaExceeded or CancellationError")
    func honorsNonRetryableSignals() async {
        let sleeps = Mutex<[Duration]>([])
        let executor = RetryExecutor(
            policy: .default,
            sleep: { d in sleeps.withLock { $0.append(d) } }
        )

        // 1. x-should-retry: false overrides 503
        let attempts1 = Mutex<Int>(0)
        do {
            let _: Int = try await executor.execute(hasCommittedOutput: { false }) {
                attempts1.withLock { $0 += 1 }
                throw WireRetryableError(
                    classification: .remote(.serverError(statusCode: 503, message: "Do not retry")),
                    shouldRetryHeader: false
                )
            }
            Issue.record("Expected throw")
        } catch {}
        #expect(attempts1.withLock { $0 } == 1)

        // 2. quotaExceeded is never retried
        let attempts2 = Mutex<Int>(0)
        do {
            let _: Int = try await executor.execute(hasCommittedOutput: { false }) {
                attempts2.withLock { $0 += 1 }
                throw WireRetryableError(
                    classification: .remote(.quotaExceeded(statusCode: 429, providerCode: "insufficient_quota", message: "No credits")),
                    shouldRetryHeader: nil
                )
            }
            Issue.record("Expected throw")
        } catch {}
        #expect(attempts2.withLock { $0 } == 1)

        // 3. CancellationError is never retried
        let attempts3 = Mutex<Int>(0)
        do {
            let _: Int = try await executor.execute(hasCommittedOutput: { false }) {
                attempts3.withLock { $0 += 1 }
                throw CancellationError()
            }
            Issue.record("Expected throw")
        } catch is CancellationError {
            // expected
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
        #expect(attempts3.withLock { $0 } == 1)
        #expect(sleeps.withLock { $0 }.isEmpty)
    }

    @Test("Respects server Retry-After and fails fast when server wait exceeds longestServerWait")
    func respectsServerWaitAndCap() async throws {
        let sleeps = Mutex<[Duration]>([])
        let executor = RetryExecutor(
            policy: RetryPolicy(maxRetries: 2, longestServerWait: .seconds(10)),
            sleep: { d in sleeps.withLock { $0.append(d) } }
        )

        // Within cap -> uses exact server delay
        let attempts = Mutex<Int>(0)
        let ok: String = try await executor.execute(hasCommittedOutput: { false }) {
            let n = attempts.withLock { c -> Int in c += 1; return c }
            if n == 1 {
                throw WireRetryableError(
                    classification: .rateLimited(
                        resetDate: Date().addingTimeInterval(3),
                        retryAfter: .seconds(3),
                        providerCode: "rate_limit_exceeded",
                        message: "Retry in 3s"
                    ),
                    shouldRetryHeader: nil
                )
            }
            return "ok"
        }
        #expect(ok == "ok")
        #expect(sleeps.withLock { $0 } == [.seconds(3)])

        // Exceeds cap -> fails fast with zero sleep
        sleeps.withLock { $0.removeAll() }
        let overCapAttempts = Mutex<Int>(0)
        do {
            let _: String = try await executor.execute(hasCommittedOutput: { false }) {
                overCapAttempts.withLock { $0 += 1 }
                throw WireRetryableError(
                    classification: .rateLimited(
                        resetDate: Date().addingTimeInterval(120),
                        retryAfter: .seconds(120),
                        providerCode: "rate_limit_exceeded",
                        message: "Retry in 120s"
                    ),
                    shouldRetryHeader: nil
                )
            }
            Issue.record("Expected fast failure")
        } catch {}
        #expect(overCapAttempts.withLock { $0 } == 1)
        #expect(sleeps.withLock { $0 }.isEmpty)
    }

    @Test("Never retries once first byte or channel output has been committed")
    func preFirstByteBarrier() async {
        let committed = Mutex<Bool>(false)
        let attempts = Mutex<Int>(0)
        let executor = RetryExecutor(
            policy: .default,
            sleep: { _ in }
        )

        do {
            let _: String = try await executor.execute(hasCommittedOutput: { committed.withLock { $0 } }) {
                attempts.withLock { $0 += 1 }
                committed.withLock { $0 = true }
                throw WireRetryableError(
                    classification: .remote(.serverError(statusCode: 503, message: "Mid-stream drop")),
                    shouldRetryHeader: nil
                )
            }
            Issue.record("Expected throw")
        } catch {}

        #expect(attempts.withLock { $0 } == 1)
    }

    @Test("x-should-retry: true NEVER overrides quotaExceeded classification")
    func shouldRetryHeaderNeverOverridesQuotaExhausted() async {
        let sleeps = Mutex<[Duration]>([])
        let executor = RetryExecutor(
            policy: RetryPolicy(maxRetries: 2),
            sleep: { d in sleeps.withLock { $0.append(d) } }
        )

        for statusCode in [402, 429] {
            let attempts = Mutex<Int>(0)
            do {
                let _: String = try await executor.execute(hasCommittedOutput: { false }) {
                    attempts.withLock { $0 += 1 }
                    throw WireRetryableError(
                        classification: .remote(.quotaExceeded(
                            statusCode: statusCode,
                            providerCode: "insufficient_quota",
                            message: "Quota exhausted"
                        )),
                        shouldRetryHeader: true
                    )
                }
                Issue.record("Expected quotaExceeded to throw immediately for HTTP \(statusCode)")
            } catch {}
            #expect(attempts.withLock { $0 } == 1)
        }
        #expect(sleeps.withLock { $0 }.isEmpty)
    }

    @Test("Oversized finite Retry-After values bound safely without trapping and fail fast over cap")
    func oversizedRetryAfterDoesNotTrap() async {
        // Huge finite Double (e.g. Retry-After: 999999999999999999999999) must not trap Int64 conversion.
        let decoded = WireErrorDecoder.decode(
            statusCode: 429,
            headers: HTTPHeaders(["Retry-After": "999999999999999999999999"]),
            body: Data(#"{"error":{"message":"Slow down"}}"#.utf8)
        )
        let boundedDuration = Duration.fromSeconds(9.999999999999999e23)
        #expect(boundedDuration > .seconds(60))
        #expect(decoded.retryAfter != nil)

        let attempts = Mutex<Int>(0)
        let executor = RetryExecutor(
            policy: RetryPolicy(maxRetries: 2, longestServerWait: .seconds(60)),
            sleep: { _ in Issue.record("Should fail fast without sleeping") }
        )
        do {
            let _: String = try await executor.execute(hasCommittedOutput: { false }) {
                attempts.withLock { $0 += 1 }
                throw WireRetryableError(classification: decoded, shouldRetryHeader: nil)
            }
            Issue.record("Expected fast failure for oversized Retry-After")
        } catch {}
        #expect(attempts.withLock { $0 } == 1)
    }
}
