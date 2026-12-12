import Foundation

/// Pre-first-byte transient retry configuration shared across remote protocols and discovery.
public struct RetryPolicy: Sendable, Hashable, Codable {
    public var maxRetries: Int
    public var initialDelay: Duration
    public var maxDelay: Duration
    public var longestServerWait: Duration
    /// Fractional symmetric jitter around computed backoff (e.g. `0.25` yields `0.75...1.25`).
    public var jitterFactor: Double

    public init(
        maxRetries: Int = 2,
        initialDelay: Duration = .milliseconds(500),
        maxDelay: Duration = .seconds(8),
        longestServerWait: Duration = .seconds(30),
        jitterFactor: Double = 0.25
    ) {
        self.maxRetries = max(0, maxRetries)
        self.initialDelay = initialDelay
        self.maxDelay = maxDelay
        self.longestServerWait = longestServerWait
        self.jitterFactor = min(max(0, jitterFactor), 1.0)
    }

    public static let `default` = RetryPolicy()
    public static let disabled = RetryPolicy(maxRetries: 0)
}

/// Executes an async operation with pre-first-byte retry backoff and server wait honoring.
package struct RetryExecutor: Sendable {
    package var policy: RetryPolicy
    package var sleep: @Sendable (Duration) async throws -> Void
    package var randomUnit: @Sendable () -> Double

    package init(
        policy: RetryPolicy = .default,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { duration in
            try await Task.sleep(for: duration)
        },
        randomUnit: @escaping @Sendable () -> Double = {
            Double.random(in: 0.0...1.0)
        }
    ) {
        self.policy = policy
        self.sleep = sleep
        self.randomUnit = randomUnit
    }

    package func execute<T: Sendable>(
        hasCommittedOutput: @Sendable () -> Bool,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard !hasCommittedOutput(), attempt < policy.maxRetries else {
                    throw error
                }

                let classification: WireErrorClassification
                let shouldRetryHeader: Bool?
                if let carrier = error as? WireRetryableError {
                    classification = carrier.classification
                    shouldRetryHeader = carrier.shouldRetryHeader
                } else {
                    classification = WireErrorDecoder.classify(transportError: error)
                    shouldRetryHeader = nil
                }

                if case .cancelled = classification {
                    throw CancellationError()
                }
                if case .remote(.quotaExceeded) = classification {
                    throw error
                }
                if shouldRetryHeader == false {
                    throw error
                }
                let allowed = shouldRetryHeader ?? classification.isRetryable
                guard allowed else {
                    throw error
                }

                let delay: Duration
                if let serverWait = classification.retryAfter {
                    if serverWait > policy.longestServerWait {
                        throw error
                    }
                    delay = serverWait
                } else {
                    delay = computedBackoff(attempt: attempt)
                }

                attempt += 1
                if delay > .zero {
                    try await sleep(delay)
                }
            }
        }
    }

    private func computedBackoff(attempt: Int) -> Duration {
        let baseSeconds = policy.initialDelay.secondsDouble * pow(2.0, Double(attempt))
        let cappedSeconds = min(baseSeconds, policy.maxDelay.secondsDouble)
        let jitterMultiplier: Double
        if policy.jitterFactor > 0 {
            let unit = min(max(0.0, randomUnit()), 1.0)
            jitterMultiplier = (1.0 - policy.jitterFactor) + (2.0 * policy.jitterFactor * unit)
        } else {
            jitterMultiplier = 1.0
        }
        return Duration.fromSeconds(max(0.0, cappedSeconds * jitterMultiplier))
    }
}

package extension Duration {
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
