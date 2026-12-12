public import Foundation
import Synchronization
public import RemoteFoundationModelsWire

public enum StubHTTPTransportError: Error, LocalizedError, Sendable {
    case noStubbedResponse(method: String, url: URL)

    public var errorDescription: String? {
        switch self {
        case .noStubbedResponse(let method, let url):
            return "StubHTTPTransport had no stubbed response for \(method) \(url.absoluteString)."
        }
    }
}

public enum StubHTTPResponse: Sendable {
    case response(HTTPResponse)
    case stream(
        statusCode: Int = 200,
        headers: HTTPHeaders = HTTPHeaders(["Content-Type": "text/event-stream"]),
        chunks: [Data],
        delayPerChunk: Duration = .zero,
        trailingError: (any Error)? = nil
    )
    case error(any Error)

    public static func json(
        statusCode: Int = 200,
        headers: [String: String] = [:],
        body: String
    ) -> StubHTTPResponse {
        var merged = headers
        if merged["Content-Type"] == nil {
            merged["Content-Type"] = "application/json"
        }
        return .response(HTTPResponse(
            statusCode: statusCode,
            headers: HTTPHeaders(merged),
            body: Data(body.utf8)
        ))
    }

    public static func sseFixture(
        named name: String,
        subdirectory: String? = nil,
        chunking: FixtureChunkingMode = .splitUTF8AndCRLF,
        statusCode: Int = 200,
        headers: [String: String] = [:],
        delayPerChunk: Duration = .zero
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
            delayPerChunk: delayPerChunk
        )
    }
}

/// Parallel-safe, Mutex-backed stub `HTTPTransport` for deterministic offline unit tests.
public final class StubHTTPTransport: HTTPTransport, Sendable {
    public typealias Handler = @Sendable (HTTPRequest) async throws -> StubHTTPResponse

    private struct State: Sendable {
        var queue: [Handler] = []
        var recordedRequests: [HTTPRequest] = []
    }

    private let state = Mutex<State>(State())

    public init() {}

    public convenience init(_ responses: [StubHTTPResponse]) {
        self.init()
        for response in responses {
            enqueue(response)
        }
    }

    public func enqueue(_ response: StubHTTPResponse) {
        state.withLock { $0.queue.append { _ in response } }
    }

    public func enqueue(_ handler: @escaping Handler) {
        state.withLock { $0.queue.append(handler) }
    }

    public var recordedRequests: [HTTPRequest] {
        state.withLock { $0.recordedRequests }
    }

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
        case .error(let error):
            throw error
        }
    }

    public func stream(for request: HTTPRequest) async throws -> HTTPStreamResponse {
        try Task.checkCancellation()
        let response = try await nextStub(for: request)
        switch response {
        case .response(let httpResponse):
            let stream = AsyncThrowingStream<Data, any Error> { continuation in
                if !httpResponse.body.isEmpty {
                    continuation.yield(httpResponse.body)
                }
                continuation.finish()
            }
            return HTTPStreamResponse(
                statusCode: httpResponse.statusCode,
                headers: httpResponse.headers,
                finalURL: httpResponse.finalURL ?? request.url,
                chunks: stream
            )
        case .stream(let statusCode, let headers, let chunks, let delayPerChunk, let trailingError):
            let cancelled = Mutex<Bool>(false)
            let stream = AsyncThrowingStream<Data, any Error> { continuation in
                let producer = Task {
                    for chunk in chunks {
                        if Task.isCancelled || cancelled.withLock({ $0 }) {
                            continuation.finish(throwing: CancellationError())
                            return
                        }
                        if delayPerChunk > .zero {
                            do {
                                try await Task.sleep(for: delayPerChunk)
                            } catch {
                                continuation.finish(throwing: CancellationError())
                                return
                            }
                        }
                        continuation.yield(chunk)
                    }
                    if let trailingError {
                        continuation.finish(throwing: trailingError)
                    } else {
                        continuation.finish()
                    }
                }
                continuation.onTermination = { _ in
                    cancelled.withLock { $0 = true }
                    producer.cancel()
                }
            }
            return HTTPStreamResponse(
                statusCode: statusCode,
                headers: headers,
                finalURL: request.url,
                chunks: stream,
                onCancel: {
                    cancelled.withLock { $0 = true }
                }
            )
        case .error(let error):
            throw error
        }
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
