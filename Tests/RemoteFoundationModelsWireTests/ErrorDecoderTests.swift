import Foundation
import Testing
import RemoteFoundationModelsWire
import RemoteFoundationModelsTestSupport

@Suite("WireErrorDecoder and RemoteModelError")
struct ErrorDecoderTests {
    @Test("Classifies quota exhaustion before HTTP 429 across OpenAI, Google Interactions, and Google RPC")
    func quotaExhaustedPrecedesRateLimit() {
        // 1. HTTP 402 with Google Interactions resource_exhausted
        let google402 = Data(#"{"error":{"code":"resource_exhausted","message":"Billing account inactive"}}"#.utf8)
        let r1 = WireErrorDecoder.decode(statusCode: 402, headers: HTTPHeaders(), body: google402)
        if case .remote(let err) = r1 {
            #expect(err.isQuotaExhausted == true)
            #expect(err.isRetryable == false)
            #expect(err.statusCode == 402)
            #expect(err.providerCode == "resource_exhausted")
        } else {
            Issue.record("Expected RemoteModelError.quotaExceeded, got \(r1)")
        }

        // 2. HTTP 429 with OpenAI insufficient_quota
        let openAI429Quota = Data(#"{"error":{"message":"You exceeded your current quota","type":"insufficient_quota","code":"insufficient_quota"}}"#.utf8)
        let r2 = WireErrorDecoder.decode(statusCode: 429, headers: HTTPHeaders(), body: openAI429Quota)
        if case .remote(let err) = r2 {
            #expect(err.isQuotaExhausted == true)
            #expect(err.isRetryable == false)
            #expect(err.statusCode == 429)
            #expect(err.providerCode == "insufficient_quota")
        } else {
            Issue.record("Expected RemoteModelError.quotaExceeded, got \(r2)")
        }

        // 3. HTTP 429 with Google RPC 1-element array RESOURCE_EXHAUSTED
        let googleRPC429 = Data(#"[{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"Quota exceeded for generate_content"}}]"#.utf8)
        let r3 = WireErrorDecoder.decode(statusCode: 429, headers: HTTPHeaders(), body: googleRPC429)
        if case .remote(let err) = r3 {
            #expect(err.isQuotaExhausted == true)
            #expect(err.isRetryable == false)
            #expect(err.statusCode == 429)
        } else {
            Issue.record("Expected RemoteModelError.quotaExceeded, got \(r3)")
        }

        // 4. Spend limit suffix on HTTP 429
        let spendLimit = Data(#"{"error":{"code":"monthly_spend_limit_exceeded","message":"Spend limit reached"}}"#.utf8)
        let r4 = WireErrorDecoder.decode(statusCode: 429, headers: HTTPHeaders(), body: spendLimit)
        if case .remote(let err) = r4 {
            #expect(err.isQuotaExhausted == true)
            #expect(err.isRetryable == false)
        } else {
            Issue.record("Expected RemoteModelError.quotaExceeded, got \(r4)")
        }
    }

    @Test("Decodes Google RPC ErrorInfo API_KEY_INVALID overriding HTTP 400 to unauthorized")
    func googleRPCAPIKeyInvalidOverrides400() {
        let body = Data(
            #"[{"error":{"code":400,"status":"INVALID_ARGUMENT","message":"API key not valid. Please pass a valid API key.","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"API_KEY_INVALID","domain":"googleapis.com"}]}}]"#.utf8
        )
        let decoded = WireErrorDecoder.decode(statusCode: 400, headers: HTTPHeaders(), body: body)
        if case .remote(.unauthorized(let status, let code, let message)) = decoded {
            #expect(status == 400)
            #expect(code == "API_KEY_INVALID")
            #expect(message.contains("API key not valid"))
        } else {
            Issue.record("Expected unauthorized, got \(decoded)")
        }
    }

    @Test("Extracts retry delays from retry-after-ms, Retry-After seconds/HTTP-date, and google.rpc.RetryInfo")
    func extractsRetryDelays() {
        let fixedNow = Date(timeIntervalSince1970: 1_770_000_000)

        // retry-after-ms takes precedence
        let r1 = WireErrorDecoder.decode(
            statusCode: 429,
            headers: HTTPHeaders(["retry-after-ms": "1250", "Retry-After": "9"]),
            body: Data(#"{"error":{"code":"rate_limit_exceeded","message":"Slow down"}}"#.utf8),
            now: fixedNow
        )
        if case .rateLimited(let resetDate, let retryAfter, let code, _) = r1 {
            #expect(retryAfter == .milliseconds(1250))
            #expect(code == "rate_limit_exceeded")
            #expect(resetDate != nil)
        } else {
            Issue.record("Expected rateLimited, got \(r1)")
        }

        // Retry-After delta seconds
        let r2 = WireErrorDecoder.decode(
            statusCode: 429,
            headers: HTTPHeaders(["Retry-After": "7"]),
            body: Data(),
            now: fixedNow
        )
        #expect(r2.retryAfter == .seconds(7))
        #expect(r2.isRetryable == true)

        // Retry-After HTTP-date (+15s from fixedNow)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let futureHeader = formatter.string(from: fixedNow.addingTimeInterval(15))
        let r3 = WireErrorDecoder.decode(
            statusCode: 429,
            headers: HTTPHeaders(["Retry-After": futureHeader]),
            body: Data(),
            now: fixedNow
        )
        #expect(r3.retryAfter == .seconds(15))

        // Google RPC RetryInfo (12.5s)
        let rpcRetryBody = Data(
            #"{"error":{"code":429,"status":"TOO_MANY_REQUESTS","message":"Rate limit","details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"12.5s"}]}}"#.utf8
        )
        let r4 = WireErrorDecoder.decode(
            statusCode: 429,
            headers: HTTPHeaders(),
            body: rpcRetryBody,
            now: fixedNow
        )
        #expect(r4.retryAfter == .milliseconds(12_500))
    }

    @Test("Decodes SSE-framed error payloads")
    func decodesSSEFramedErrors() throws {
        let fixture = try Fixtures.loadData(named: "sse-midstream-error.sse")
        let decoded = WireErrorDecoder.decode(
            statusCode: 429,
            headers: HTTPHeaders(["Content-Type": "text/event-stream"]),
            body: fixture
        )
        if case .rateLimited(_, _, let code, let message) = decoded {
            #expect(code == "rate_limit_exceeded")
            #expect(message.contains("mid-stream"))
        } else {
            Issue.record("Expected rateLimited from SSE fixture, got \(decoded)")
        }
    }

    @Test("Maps standard semantic errors: context size, guardrail, incompatible endpoint, server error, cancelled")
    func mapsStandardErrorCategories() {
        let ctx = WireErrorDecoder.decode(
            statusCode: 400,
            headers: HTTPHeaders(),
            body: Data(#"{"error":{"code":"context_length_exceeded","message":"This model's maximum context length is 128000 tokens. However, your messages resulted in 140500 tokens."}}"#.utf8)
        )
        if case .contextSizeExceeded(let limit, let used, _) = ctx {
            #expect(limit == 128_000)
            #expect(used == 140_500)
            #expect(ctx.isRetryable == false)
        } else {
            Issue.record("Expected contextSizeExceeded, got \(ctx)")
        }

        let safety = WireErrorDecoder.decode(
            statusCode: 400,
            headers: HTTPHeaders(),
            body: Data(#"{"error":{"code":"prohibited_content","message":"Blocked by safety filter"}}"#.utf8)
        )
        if case .guardrailViolation(let code, _) = safety {
            #expect(code == "prohibited_content")
            #expect(safety.isRetryable == false)
        } else {
            Issue.record("Expected guardrailViolation, got \(safety)")
        }

        let notFound = WireErrorDecoder.decode(
            statusCode: 404,
            headers: HTTPHeaders(),
            body: Data(#"{"error":{"code":"model_not_found","message":"No such model"}}"#.utf8)
        )
        if case .remote(.incompatibleEndpoint(let status, let code, _)) = notFound {
            #expect(status == 404)
            #expect(code == "model_not_found")
            #expect(notFound.isRetryable == false)
        } else {
            Issue.record("Expected incompatibleEndpoint, got \(notFound)")
        }

        let srv = WireErrorDecoder.decode(
            statusCode: 503,
            headers: HTTPHeaders(),
            body: Data(#"{"error":{"code":"service_unavailable","message":"Backend busy"}}"#.utf8)
        )
        if case .remote(.serverError(let status, _, _, _)) = srv {
            #expect(status == 503)
            #expect(srv.isRetryable == true)
        } else {
            Issue.record("Expected serverError, got \(srv)")
        }

        let cancelled = WireErrorDecoder.decode(
            statusCode: 499,
            headers: HTTPHeaders(),
            body: Data(#"{"error":{"code":"cancelled","message":"Client closed request"}}"#.utf8)
        )
        #expect(cancelled == .cancelled)
    }
}
