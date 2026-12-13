import Foundation
import Synchronization
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

@Suite("URLSessionHTTPTransport Loopback Integration")
struct URLSessionHTTPTransportLoopbackTests {
  @Test("Same-origin 307 POST and 302 GET redirects restore Authorization, x-goog-api-key, and custom headers")
  func sameOriginRedirectsRestoreAllAuthHeaders() async throws {
    let receivedTargetRequests = Mutex<[LoopbackRequest]>([])

    let server = try await LoopbackHTTPServer.start { request, connection in
      if request.path == "/v1/start" {
        let status = request.method == "POST" ? 307 : 302
        try? await connection.sendResponse(
          statusCode: status,
          statusText: status == 307 ? "Temporary Redirect" : "Found",
          headers: [("Location", "/v1/target")],
        )
      } else if request.path == "/v1/target" {
        receivedTargetRequests.withLock { $0.append(request) }
        try? await connection.sendResponse(
          statusCode: 200,
          headers: [("Content-Type", "application/json")],
          body: Data(#"{"ok":true}"#.utf8),
        )
      } else {
        try? await connection.sendResponse(statusCode: 404)
      }
    }
    defer { server.stop() }

    let transport = URLSessionHTTPTransport()
    defer { transport.invalidateAndCancel() }

    let startURL = server.baseURL.appendingPathComponent("v1/start")
    let postBody = Data(#"{"hello":"world"}"#.utf8)
    let headers = [
      "Authorization": "Bearer sk-same-origin-secret",
      "x-goog-api-key": "AIza-same-origin-secret",
      "X-Custom-Tenant": "tenant-42",
      "Content-Type": "application/json",
    ]

    // 1. Unary POST 307 redirect
    let postResponse = try await transport.data(
      for: HTTPRequest(
        method: "POST",
        url: startURL,
        headers: headers,
        body: postBody,
        sensitiveHeaderNames: ["authorization", "x-goog-api-key", "x-custom-tenant"],
      ))
    #expect(postResponse.statusCode == 200)
    #expect(postResponse.finalURL?.path == "/v1/target")

    // 2. Streaming GET 302 redirect
    let streamResponse = try await transport.stream(
      for: HTTPRequest(
        method: "GET",
        url: startURL,
        headers: headers,
        sensitiveHeaderNames: ["authorization", "x-goog-api-key", "x-custom-tenant"],
      ))
    let streamBody = try await streamResponse.collectBoundedBody(maxBytes: 4096)
    #expect(streamResponse.statusCode == 200)
    #expect(streamResponse.finalURL?.path == "/v1/target")
    #expect(String(decoding: streamBody, as: UTF8.self) == #"{"ok":true}"#)

    let targets = receivedTargetRequests.withLock { $0 }
    #expect(targets.count == 2)
    for req in targets {
      #expect(req.header("Authorization") == "Bearer sk-same-origin-secret")
      #expect(req.header("x-goog-api-key") == "AIza-same-origin-secret")
      #expect(req.header("X-Custom-Tenant") == "tenant-42")
    }
    #expect(targets[0].method == "POST")
    #expect(targets[0].body == postBody)
  }

  @Test("Cross-origin redirect throws RemoteModelError.redirectRefused and never forwards credentials")
  func crossOriginRedirectRefused() async throws {
    let serverBHits = Mutex<Int>(0)
    let serverB = try await LoopbackHTTPServer.start { _, connection in
      serverBHits.withLock { $0 += 1 }
      try? await connection.sendResponse(statusCode: 200, body: Data("leaked".utf8))
    }
    defer { serverB.stop() }

    let targetURL = serverB.baseURL.appendingPathComponent("steal")
    let serverA = try await LoopbackHTTPServer.start { _, connection in
      try? await connection.sendResponse(
        statusCode: 307,
        statusText: "Temporary Redirect",
        headers: [("Location", targetURL.absoluteString)],
      )
    }
    defer { serverA.stop() }

    let transport = URLSessionHTTPTransport()
    defer { transport.invalidateAndCancel() }

    let request = HTTPRequest(
      method: "POST",
      url: serverA.baseURL.appendingPathComponent("v1/responses"),
      headers: [
        "Authorization": "Bearer sk-top-secret",
        "x-goog-api-key": "AIza-top-secret",
      ],
      body: Data("{}".utf8),
    )

    // Unary must refuse cross-origin redirect
    do {
      _ = try await transport.data(for: request)
      Issue.record("Expected RemoteModelError.redirectRefused")
    } catch let error as RemoteModelError {
      if case .redirectRefused(let orig, let redirected, let status) = error {
        #expect(orig == request.url)
        #expect(redirected == targetURL)
        #expect(status == 307)
      } else {
        Issue.record("Expected redirectRefused, got \(error)")
      }
    }

    // Streaming must also refuse cross-origin redirect
    do {
      _ = try await transport.stream(for: request)
      Issue.record("Expected RemoteModelError.redirectRefused on stream")
    } catch let error as RemoteModelError {
      if case .redirectRefused(_, let redirected, let status) = error {
        #expect(redirected == targetURL)
        #expect(status == 307)
      } else {
        Issue.record("Expected redirectRefused, got \(error)")
      }
    }

    #expect(serverBHits.withLock { $0 } == 0)
  }

  @Test("Streams chunked SSE bytes incrementally without transport-level parsing or premature timeout")
  func streamsChunkedSSEBytesIncrementally() async throws {
    let server = try await LoopbackHTTPServer.start { _, connection in
      do {
        try await connection.startChunkedResponse(
          statusCode: 200,
          headers: [("Content-Type", "text/event-stream")],
        )
        try await connection.sendChunk(Data(": keep-alive\n\n".utf8))
        for i in 1...4 {
          try await Task.sleep(for: .milliseconds(40))
          try await connection.sendChunk(Data("data: {\"n\":\(i)}\n\n".utf8))
        }
        try await connection.finishChunkedResponse()
      } catch {
        connection.close()
      }
    }
    defer { server.stop() }

    let transport = URLSessionHTTPTransport()
    defer { transport.invalidateAndCancel() }

    let liveStream = try await transport.stream(
      for: HTTPRequest(
        method: "POST",
        url: server.baseURL.appendingPathComponent("sse-live"),
        headers: ["Accept": "text/event-stream"],
        timeout: .seconds(10),
        sseIdleTimeout: .milliseconds(50),
      ))

    var rawChunks: [Data] = []
    var combined = Data()
    for try await chunk in liveStream.chunks {
      rawChunks.append(chunk)
      combined.append(chunk)
    }

    let text = String(decoding: combined, as: UTF8.self)
    #expect(rawChunks.count >= 2)
    #expect(text.contains(": keep-alive\n\n"))
    for i in 1...4 {
      #expect(text.contains("data: {\"n\":\(i)}\n\n"))
    }
  }

  @Test("Bounded error-body read caps bytes and immediately cancels bytes.task to abort server transfer")
  func boundedErrorBodyReadCancelsTransferImmediately() async throws {
    let chunksSent = Mutex<Int>(0)
    let sawDisconnect = Mutex<Bool>(false)
    let chunkPayload = Data(repeating: UInt8(ascii: "E"), count: 8192)

    let server = try await LoopbackHTTPServer.start { _, connection in
      do {
        try await connection.startChunkedResponse(
          statusCode: 500,
          statusText: "Internal Server Error",
          headers: [("Content-Type", "text/html")],
        )
        for _ in 0..<250 {
          if connection.isClientDisconnected || Task.isCancelled {
            sawDisconnect.withLock { $0 = true }
            break
          }
          try await connection.sendChunk(chunkPayload)
          chunksSent.withLock { $0 += 1 }
          try await Task.sleep(for: .milliseconds(15))
        }
        try? await connection.finishChunkedResponse()
      } catch {
        sawDisconnect.withLock { $0 = true }
        connection.close()
      }
    }
    defer { server.stop() }

    let transport = URLSessionHTTPTransport(maxErrorBodyBytes: 4096)
    defer { transport.invalidateAndCancel() }

    let start = ContinuousClock.now
    let stream = try await transport.stream(
      for: HTTPRequest(
        method: "GET",
        url: server.baseURL.appendingPathComponent("huge-error"),
        timeout: .seconds(10),
      ))
    #expect(stream.statusCode == 500)
    let errorBody = try await stream.collectBoundedBody(maxBytes: 4096)
    let elapsed = ContinuousClock.now - start

    #expect(errorBody.count == 4096)
    #expect(elapsed < .seconds(2))

    // Give the loopback socket a moment to deliver FIN to the server task
    try await Task.sleep(for: .milliseconds(120))
    #expect(sawDisconnect.withLock { $0 } == true)
    #expect(chunksSent.withLock { $0 } < 50)

    // Also verify unary `data(for:)` bounds HTTP 500 error body and cancels transfer early
    chunksSent.withLock { $0 = 0 }
    sawDisconnect.withLock { $0 = false }
    let unaryError = try await transport.data(
      for: HTTPRequest(
        method: "GET",
        url: server.baseURL.appendingPathComponent("huge-error-unary"),
        timeout: .seconds(10),
      ))
    #expect(unaryError.statusCode == 500)
    #expect(unaryError.body.count == 4096)
    try await Task.sleep(for: .milliseconds(120))
    #expect(sawDisconnect.withLock { $0 } == true)
    #expect(chunksSent.withLock { $0 } < 50)
  }

  @Test("Strictly propagates CancellationError when task is cancelled mid-stream and disables URLCache")
  func propagatesCancellationAndDisablesCaching() async throws {
    let hitCounter = Mutex<Int>(0)
    let server = try await LoopbackHTTPServer.start { request, connection in
      if request.path == "/cached" {
        let hit = hitCounter.withLock { n -> Int in
          n += 1; return n
        }
        try? await connection.sendResponse(
          statusCode: 200,
          headers: [
            ("Content-Type", "text/plain"),
            ("Cache-Control", "public, max-age=3600"),
          ],
          body: Data("hit-\(hit)".utf8),
        )
      } else {
        do {
          try await connection.startChunkedResponse(
            statusCode: 200,
            headers: [("Content-Type", "text/event-stream")],
          )
          try await connection.sendChunk(Data("data: first\n\n".utf8))
          try await Task.sleep(for: .seconds(10))
          try? await connection.finishChunkedResponse()
        } catch {
          connection.close()
        }
      }
    }
    defer { server.stop() }

    let transport = URLSessionHTTPTransport()
    defer { transport.invalidateAndCancel() }

    // 1. Ephemeral zero-cache isolation
    let r1 = try await transport.data(for: HTTPRequest(url: server.baseURL.appendingPathComponent("cached")))
    let r2 = try await transport.data(for: HTTPRequest(url: server.baseURL.appendingPathComponent("cached")))
    #expect(String(decoding: r1.body, as: UTF8.self) == "hit-1")
    #expect(String(decoding: r2.body, as: UTF8.self) == "hit-2")

    // 2. Task cancellation throws CancellationError
    let streamTask = Task<Void, any Error> {
      let stream = try await transport.stream(
        for: HTTPRequest(
          url: server.baseURL.appendingPathComponent("hang"),
          timeout: .seconds(10),
        ))
      for try await _ in stream.chunks {
        try Task.checkCancellation()
      }
      try Task.checkCancellation()
    }
    try await Task.sleep(for: .milliseconds(120))
    streamTask.cancel()

    do {
      try await streamTask.value
      Issue.record("Expected CancellationError")
    } catch is CancellationError {
      // expected
    } catch {
      Issue.record("Expected CancellationError, got \(error)")
    }

    // 3. Calling stream.cancel() from another task unblocks a consumer suspended in chunks.next() with CancellationError
    let streamToCancel = try await transport.stream(
      for: HTTPRequest(
        url: server.baseURL.appendingPathComponent("hang"),
        timeout: .seconds(10),
      ))
    let sawFirstChunk = Mutex<Bool>(false)
    let consumerTask = Task<Void, any Error> {
      for try await _ in streamToCancel.chunks {
        sawFirstChunk.withLock { $0 = true }
      }
    }
    for _ in 0..<100 where !sawFirstChunk.withLock({ $0 }) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(sawFirstChunk.withLock { $0 } == true)
    try await Task.sleep(for: .milliseconds(40))
    let cancelStart = ContinuousClock.now
    streamToCancel.cancel()

    do {
      try await consumerTask.value
      Issue.record("Expected CancellationError when streamResponse.cancel() is invoked")
    } catch is CancellationError {
      #expect(ContinuousClock.now - cancelStart < .seconds(2))
    } catch {
      Issue.record("Expected CancellationError, got \(error)")
    }
  }
}
