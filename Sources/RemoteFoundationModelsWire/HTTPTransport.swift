public import Foundation

/// Case-insensitive HTTP header collection preserving original casing and multi-value headers.
public struct HTTPHeaders: Sendable, Equatable, Hashable {
    public struct Entry: Sendable, Equatable, Hashable {
        public var name: String
        public var value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    public var entries: [Entry]

    public init(_ dictionary: [String: String] = [:]) {
        self.entries = dictionary
            .sorted { $0.key.lowercased() < $1.key.lowercased() }
            .map { Entry(name: $0.key, value: $0.value) }
    }

    public init(pairs: [(String, String)]) {
        self.entries = pairs.map { Entry(name: $0.0, value: $0.1) }
    }

    public init(entries: [Entry]) {
        self.entries = entries
    }

    /// Case-insensitive lookup returning the first matching header value.
    public subscript(name: String) -> String? {
        let needle = name.lowercased()
        return entries.first(where: { $0.name.lowercased() == needle })?.value
    }

    /// Case-insensitive lookup returning all matching header values in order.
    public func allValues(for name: String) -> [String] {
        let needle = name.lowercased()
        return entries.compactMap { entry in
            entry.name.lowercased() == needle ? entry.value : nil
        }
    }

    public var dictionary: [String: String] {
        var result: [String: String] = [:]
        for entry in entries {
            result[entry.name] = entry.value
        }
        return result
    }
}

/// Outbound HTTP request descriptor used by `HTTPTransport`.
public struct HTTPRequest: Sendable, Equatable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?
    public var timeout: Duration
    public var sseIdleTimeout: Duration?
    /// Lowercased header names holding credentials that must be restored on same-origin redirects
    /// and stripped before outbound request observation.
    public var sensitiveHeaderNames: Set<String>

    public init(
        method: String = "GET",
        url: URL,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: Duration = .seconds(60),
        sseIdleTimeout: Duration? = nil,
        sensitiveHeaderNames: Set<String> = []
    ) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.timeout = timeout
        self.sseIdleTimeout = sseIdleTimeout
        self.sensitiveHeaderNames = Set(sensitiveHeaderNames.map { $0.lowercased() })
    }
}

/// Buffered unary HTTP response.
public struct HTTPResponse: Sendable, Equatable {
    public var statusCode: Int
    public var headers: HTTPHeaders
    public var body: Data
    public var finalURL: URL?

    public init(
        statusCode: Int,
        headers: HTTPHeaders = HTTPHeaders(),
        body: Data = Data(),
        finalURL: URL? = nil
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
        self.finalURL = finalURL
    }
}

/// Streaming HTTP response with explicit cancellation support for bounded error reads.
public struct HTTPStreamResponse: Sendable {
    public var statusCode: Int
    public var headers: HTTPHeaders
    public var finalURL: URL?
    public var chunks: AsyncThrowingStream<Data, any Error>
    private let cancelHandler: @Sendable () -> Void

    public init(
        statusCode: Int,
        headers: HTTPHeaders = HTTPHeaders(),
        finalURL: URL? = nil,
        chunks: AsyncThrowingStream<Data, any Error>,
        onCancel: @escaping @Sendable () -> Void = {}
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.finalURL = finalURL
        self.chunks = chunks
        self.cancelHandler = onCancel
    }

    public func cancel() {
        cancelHandler()
    }

    /// Reads at most `maxBytes` from `chunks` and immediately invokes `cancel()` to stop
    /// downloading remaining response body bytes (e.g. large HTML error pages).
    public func collectBoundedBody(maxBytes: Int = 65_536) async throws -> Data {
        let limit = max(0, maxBytes)
        defer { cancel() }
        guard limit > 0 else { return Data() }

        var collected = Data()
        collected.reserveCapacity(min(limit, 8192))

        for try await chunk in chunks {
            try Task.checkCancellation()
            let remaining = limit - collected.count
            if chunk.count >= remaining {
                collected.append(chunk.prefix(remaining))
                break
            } else {
                collected.append(chunk)
            }
        }
        return collected
    }
}

/// Concurrency-safe HTTP transport abstraction replacing global `URLProtocol` testing hooks.
public protocol HTTPTransport: Sendable {
    func data(for request: HTTPRequest) async throws -> HTTPResponse
    func stream(for request: HTTPRequest) async throws -> HTTPStreamResponse
}
