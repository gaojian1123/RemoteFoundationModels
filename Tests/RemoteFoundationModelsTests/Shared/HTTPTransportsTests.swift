import Foundation
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Synchronization
import Testing

@Suite("Built-in HTTP transports", .timeLimit(.minutes(1)))
struct HTTPTransportsTests {
  private func read(_ response: HTTPResponse) async throws -> Data {
    var data = Data()
    for try await chunk in response.chunks {
      try Task.checkCancellation()
      data.append(chunk)
    }
    try Task.checkCancellation()
    return data
  }

  @Test("Same-origin redirects restore headers and preserve a 307 body but never reinstate a body after a GET")
  func sameOriginRedirects() async throws {
    let received = Mutex<[LoopbackRequest]>([])
    let server = try await LoopbackHTTPServer.start { request, connection in
      switch request.path {
      case "/switch":
        try? await connection.sendResponse(statusCode: 302, statusText: "Found", headers: [("Location", "/keep")])
      case "/keep":
        try? await connection.sendResponse(
          statusCode: 307, statusText: "Temporary Redirect", headers: [("Location", "/target")],
        )
      case "/target":
        received.withLock { $0.append(request) }
        try? await connection.sendResponse(statusCode: 200, body: Data("ok".utf8))
      default:
        try? await connection.sendResponse(statusCode: 404)
      }
    }
    defer { server.stop() }

    let payload = Data(#"{"hello":"world"}"#.utf8)
    for path in ["keep", "switch"] {
      let response = try await HTTPTransports.shared.send(
        HTTPRequest(
          method: "POST",
          url: server.baseURL.appendingPathComponent(path),
          headers: [
            "Authorization": "Bearer test", "x-goog-api-key": "test", "X-Custom-Tenant": "tenant-42",
            "Content-Type": "application/json",
          ],
          body: payload,
          sensitiveHeaderNames: ["authorization", "x-goog-api-key", "x-custom-tenant"],
        ))
      #expect(response.statusCode == 200)
      #expect(response.finalURL?.path == "/target")
      #expect(try await read(response) == Data("ok".utf8))
    }
    let requests = received.withLock { $0 }
    try #require(requests.count == 2)
    for request in requests {
      #expect(request.header("Authorization") == "Bearer test")
      #expect(request.header("x-goog-api-key") == "test")
      #expect(request.header("X-Custom-Tenant") == "tenant-42")
    }
    #expect(requests[0].method == "POST")
    #expect(requests[0].body == payload)
    #expect(requests[1].method == "GET")
    #expect(requests[1].body.isEmpty)
    #expect(requests[1].header("Content-Type") == nil)
  }

  @Test("Cross-origin redirects never send credentials to the destination")
  func crossOriginRedirectRefused() async throws {
    let hits = Mutex(0)
    let target = try await LoopbackHTTPServer.start { _, connection in
      hits.withLock { $0 += 1 }
      try? await connection.sendResponse(statusCode: 200)
    }
    defer { target.stop() }
    let targetURL = target.baseURL.appendingPathComponent("other")
    let location = targetURL.appending(queryItems: [.init(name: "private", value: "destination")])
    let source = try await LoopbackHTTPServer.start { _, connection in
      try? await connection.sendResponse(
        statusCode: 307, statusText: "Temporary Redirect", headers: [("Location", location.absoluteString)],
      )
    }
    defer { source.stop() }
    let dedicated = HTTPTransports.makeDedicated()
    defer { dedicated.close() }
    let request = HTTPRequest(
      method: "POST", url: source.baseURL.appending(queryItems: [.init(name: "private", value: "source")]),
      headers: ["Authorization": "Bearer test"], body: Data("{}".utf8),
    )
    for transport in [HTTPTransports.shared, dedicated.transport] {
      await #expect(
        throws: RemoteModelError.redirectRefused(
          originalURL: source.baseURL, redirectedURL: targetURL, statusCode: 307,
        )
      ) {
        try await transport.send(request)
      }
    }
    #expect(hits.withLock { $0 } == 0)
  }

  @Test("Built-in transports ignore explicit cache lifetimes and do not persist cookies")
  func noCachingOrCookies() async throws {
    let received = Mutex<[LoopbackRequest]>([])
    let server = try await LoopbackHTTPServer.start { request, connection in
      let hit = received.withLock {
        $0.append(request)
        return $0.count
      }
      try? await connection.sendResponse(
        statusCode: 200,
        headers: [("Cache-Control", "public, max-age=3600"), ("Set-Cookie", "session=private; Path=/")],
        body: Data("hit-\(hit)".utf8),
      )
    }
    defer { server.stop() }
    let request = HTTPRequest(url: server.baseURL)
    for expected in 1...2 {
      let response = try await HTTPTransports.shared.send(request)
      #expect(try await read(response) == Data("hit-\(expected)".utf8))
    }
    #expect(received.withLock { $0.allSatisfy { $0.header("Cookie") == nil } })
  }

  @Test("Redirect error descriptions include the status but not the destination or source")
  func safeRedirectDescriptions() throws {
    let original = try #require(URL(string: "https://example.test/start?flag=private-query#private-fragment"))
    var target = try #require(URLComponents(string: "https://other.test/next"))
    target.user = "private-user"
    target.password = "private-" + UUID().uuidString
    let error = RemoteModelError.redirectRefused(
      originalURL: original, redirectedURL: try #require(target.url), statusCode: 307,
    )
    for text in [error.localizedDescription, String(describing: error), String(reflecting: error)] {
      #expect(!text.contains("private-"))
      #expect(!text.contains("example.test"))
      #expect(!text.contains("other.test"))
      #expect(text.contains("HTTP 307"))
    }
  }

  @Test("Cross-origin refusal outranks the redirect limit and server retry hints")
  func refuseAfterHopLimit() async throws {
    let hits = Mutex(0)
    let target = try await LoopbackHTTPServer.start { _, connection in
      Issue.record("Unexpected cross-origin request")
      connection.close()
    }
    defer { target.stop() }
    let destinationURL = target.baseURL.appendingPathComponent("off-origin")
    let server = try await LoopbackHTTPServer.start { request, connection in
      hits.withLock { $0 += 1 }
      let hop = Int(request.path.dropFirst()) ?? 0
      let next = hop < 10 ? "/\(hop + 1)" : destinationURL.absoluteString
      try? await connection.sendResponse(
        statusCode: 302, statusText: "Found",
        headers: [("Location", next), ("x-should-retry", "true"), ("Retry-After", "0")],
      )
    }
    defer { server.stop() }
    let endpoint = try RemoteEndpoint.openAI(baseURL: server.baseURL, authentication: .none)
    do {
      _ = try await endpoint.listModels(retryPolicy: .init(maxRetries: 1))
      Issue.record("Expected redirect refusal")
    } catch RemoteModelError.redirectRefused(_, let destination, let status) {
      #expect(destination == destinationURL)
      #expect(status == 302)
    } catch {
      Issue.record("Expected redirectRefused, got \(error)")
    }
    #expect(hits.withLock { $0 } == 11)
  }

  @Test("Response cancellation takes precedence over bytes queued for the next read")
  func cancelQueuedBytes() async throws {
    let (chunks, producer) = AsyncThrowingStream<Data, any Error>.makeStream()
    let response = HTTPResponse(
      statusCode: 200, chunks: chunks, onCancel: { producer.finish(throwing: CancellationError()) },
    )
    var reader = response.chunks.makeAsyncIterator()
    producer.yield(Data([1]))
    #expect(try await reader.next() == Data([1]))
    producer.yield(Data([2]))
    response.cancel()
    await #expect(throws: CancellationError.self) { try await reader.next() }
  }

  @Test("A non-success response stops the transfer at exactly 64 KiB without waiting for EOF")
  func boundedErrorRead() async throws {
    let sent = Mutex(0)
    let server = try await LoopbackHTTPServer.start { _, connection in
      do {
        try await connection.startChunkedResponse(statusCode: 500, statusText: "Internal Server Error")
        for _ in 0..<250 {
          if connection.isClientDisconnected { break }
          try await connection.sendChunk(Data(repeating: 65, count: 8191))
          sent.withLock { $0 += 1 }
          try await Task.sleep(for: .milliseconds(15))
        }
        try await connection.finishChunkedResponse()
      } catch {
        connection.close()
      }
    }
    defer { server.stop() }
    let response = try await HTTPTransports.shared.send(HTTPRequest(url: server.baseURL))
    #expect(response.statusCode == 500)
    #expect(try await read(response).count == 65_536)
    #expect(sent.withLock { $0 } < 250)
  }

  @Test("The response streams before EOF, and per-response cancellation does not close the transport")
  func cancelResponse() async throws {
    let server = try await LoopbackHTTPServer.start { request, connection in
      if request.path == "/next" {
        try? await connection.sendResponse(statusCode: 200, body: Data("next".utf8))
        return
      }
      do {
        try await connection.startChunkedResponse(statusCode: 200, headers: [("Content-Type", "text/event-stream")])
        try await connection.sendChunk(Data(": keep-alive\n\n".utf8))
        try await Task.sleep(for: .seconds(10))
        try await connection.finishChunkedResponse()
      } catch {
        connection.close()
      }
    }
    defer { server.stop() }
    let dedicated = HTTPTransports.makeDedicated()
    defer { dedicated.close() }
    let response = try await dedicated.transport.send(HTTPRequest(url: server.baseURL))
    var chunks = response.chunks.makeAsyncIterator()
    let first = Data(": keep-alive\n\n".utf8)
    var received = Data()
    while received.count < first.count, let chunk = try await chunks.next() {
      received.append(chunk)
    }
    #expect(received == first)
    response.cancel()
    await #expect(throws: CancellationError.self) { try await chunks.next() }
    let next = try await dedicated.transport.send(HTTPRequest(url: server.baseURL.appendingPathComponent("next")))
    #expect(try await read(next) == Data("next".utf8))
  }

  @Test("Dedicated close cancels pending headers and open bodies, is terminal, and leaves other transports alone")
  func closeDedicated() async throws {
    let (waiting, arrived) = AsyncStream<Void>.makeStream()
    let hits = Mutex(0)
    let server = try await LoopbackHTTPServer.start { request, connection in
      hits.withLock { $0 += 1 }
      switch request.path {
      case "/pending":
        arrived.yield()
        arrived.finish()
      case "/open":
        try? await connection.startChunkedResponse(statusCode: 200, headers: [("Content-Type", "text/event-stream")])
        try? await connection.sendChunk(Data("data: open\n\n".utf8))
      default:
        try? await connection.sendResponse(statusCode: 200, body: Data("ok".utf8))
        return
      }
      try? await Task.sleep(for: .seconds(10))
      connection.close()
    }
    defer { server.stop() }
    let dedicated = HTTPTransports.makeDedicated()
    let transport = dedicated.transport
    let open = try await transport.send(HTTPRequest(url: server.baseURL.appendingPathComponent("open")))
    var chunks = open.chunks.makeAsyncIterator()
    try #require(try await chunks.next() != nil)
    let pending = Task {
      try await transport.send(
        HTTPRequest(url: server.baseURL.appendingPathComponent("pending"), timeout: .seconds(10)))
    }
    for await _ in waiting { break }
    dedicated.close()
    dedicated.close()
    await #expect(throws: CancellationError.self) { try await pending.value }
    await #expect(throws: CancellationError.self) { try await chunks.next() }
    await #expect(throws: CancellationError.self) {
      try await transport.send(HTTPRequest(url: server.baseURL, timeout: .seconds(1)))
    }
    #expect(hits.withLock { $0 } == 2)
    let other = HTTPTransports.makeDedicated()
    defer { other.close() }
    for available in [HTTPTransports.shared, other.transport] {
      let response = try await available.send(HTTPRequest(url: server.baseURL))
      #expect(try await read(response) == Data("ok".utf8))
    }
  }
}
