import Foundation
import Synchronization
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

private final class RedirectTargetStubProtocol: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "downgrade-source.example" || request.url?.host == "non-http-source.example"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let targetString =
      request.url?.host == "non-http-source.example"
      ? "ftp://evil.example:21/payload"
      : "http://downgrade-target.example/leak?token=super-secret#frag"
    guard let url = request.url,
      let target = URL(string: targetString),
      let response = HTTPURLResponse(
        url: url,
        statusCode: 307,
        httpVersion: "HTTP/1.1",
        headerFields: ["Location": target.absoluteString],
      )
    else {
      return
    }
    var redirected = request
    redirected.url = target
    client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

private struct ForwardingTransportDecorator: HTTPTransport {
  let wrapped: any HTTPTransport

  var maxErrorBodyBytes: Int {
    wrapped.maxErrorBodyBytes
  }

  func data(for request: HTTPRequest) async throws -> HTTPResponse {
    try await wrapped.data(for: request)
  }

  func stream(for request: HTTPRequest) async throws -> HTTPStreamResponse {
    try await wrapped.stream(for: request)
  }
}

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

    let transport = URLSessionHTTPTransport(configuration: .init(maxErrorBodyBytes: 4096))
    defer { transport.invalidateAndCancel() }

    let start = ContinuousClock.now
    // Verify direct stream(for:) enforces transport.maxErrorBodyBytes even without manual collectBoundedBody limit
    let stream = try await transport.stream(
      for: HTTPRequest(
        method: "GET",
        url: server.baseURL.appendingPathComponent("huge-error"),
        timeout: .seconds(10),
      ))
    #expect(stream.statusCode == 500)
    var errorBody = Data()
    for try await chunk in stream.chunks {
      errorBody.append(chunk)
    }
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

  @Test("Configured maxErrorBodyBytes propagates through ModelDiscoveryClient for both smaller and larger bounds")
  func maxErrorBodyBytesPropagatesThroughClient() async throws {
    let padding = String(repeating: "x", count: 72_000)
    let largeErrorJSON = Data(
      #"{"error":{"message":"\#(padding)","code":"oversized_structured_error"}}"#.utf8
    )
    #expect(largeErrorJSON.count > 65_536)

    let server = try await LoopbackHTTPServer.start { _, connection in
      try? await connection.sendResponse(
        statusCode: 500,
        statusText: "Internal Server Error",
        headers: [("Content-Type", "application/json")],
        body: largeErrorJSON,
      )
    }
    defer { server.stop() }

    // 1. Larger maxErrorBodyBytes (128 KiB) preserves structured provider code beyond default 64 KiB cap,
    // including when wrapped in an HTTPTransport decorator forwarding maxErrorBodyBytes.
    let largeTransport = URLSessionHTTPTransport(configuration: .init(maxErrorBodyBytes: 131_072))
    defer { largeTransport.invalidateAndCancel() }
    let decoratedClient = ModelDiscoveryClient(
      transport: ForwardingTransportDecorator(wrapped: largeTransport),
      retryPolicy: .disabled,
    )
    do {
      _ = try await decoratedClient.listModels(
        baseURL: server.baseURL,
        protocol: .openAICompatible,
        authentication: .none,
      )
      Issue.record("Expected serverError with decoded providerCode")
    } catch let error as RemoteModelError {
      #expect(error.statusCode == 500)
      #expect(error.providerCode == "oversized_structured_error")
    }

    // 2. Smaller maxErrorBodyBytes (2048) truncates error body so raw error payload stays bounded.
    let smallTransport = URLSessionHTTPTransport(configuration: .init(maxErrorBodyBytes: 2048))
    defer { smallTransport.invalidateAndCancel() }
    let smallClient = ModelDiscoveryClient(transport: smallTransport, retryPolicy: .disabled)
    do {
      _ = try await smallClient.listModels(
        baseURL: server.baseURL,
        protocol: .openAICompatible,
        authentication: .none,
      )
      Issue.record("Expected serverError")
    } catch let error as RemoteModelError {
      #expect(error.statusCode == 500)
      #expect(error.providerCode == nil)
    }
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

  @Test("configureSession customizes URLSessionConfiguration including headers and opt-in URLCache policy")
  func configureSessionCustomizesHeadersAndCachePolicy() async throws {
    let hitCounter = Mutex<Int>(0)
    let seenSessionHeaders = Mutex<[String?]>([])
    let server = try await LoopbackHTTPServer.start { request, connection in
      let hit = hitCounter.withLock { n -> Int in
        n += 1; return n
      }
      seenSessionHeaders.withLock { $0.append(request.header("X-Session-Tag")) }
      try? await connection.sendResponse(
        statusCode: 200,
        headers: [
          ("Content-Type", "text/plain"),
          ("Cache-Control", "public, max-age=3600"),
        ],
        body: Data("hit-\(hit)".utf8),
      )
    }
    defer { server.stop() }

    let cache = URLCache(memoryCapacity: 4 * 1024 * 1024, diskCapacity: 0)
    let transportBox = Mutex<URLSessionHTTPTransport?>(nil)
    let transport = URLSessionHTTPTransport(
      configuration: .init(
        configureSession: { config in
          // Re-entering the transport during session creation must not deadlock.
          transportBox.withLock { $0 }?.invalidateAndCancel()
          config.httpAdditionalHeaders = ["X-Session-Tag": "custom-pool"]
          config.urlCache = cache
          config.requestCachePolicy = .returnCacheDataElseLoad
        }
      )
    )
    transportBox.withLock { $0 = transport }
    defer {
      transportBox.withLock { $0 = nil }
      transport.invalidateAndCancel()
    }

    let url = server.baseURL.appendingPathComponent("cacheable")
    let r1 = try await transport.data(for: HTTPRequest(url: url))
    let r2 = try await transport.data(for: HTTPRequest(url: url))

    #expect(String(decoding: r1.body, as: UTF8.self) == "hit-1")
    #expect(String(decoding: r2.body, as: UTF8.self) == "hit-1")
    #expect(hitCounter.withLock { $0 } == 1)
    #expect(seenSessionHeaders.withLock { $0 } == ["custom-pool"])
  }

  @Test("authenticationChallengeHandler handles HTTP Basic challenges for useCredential and cancel dispositions")
  func authenticationChallengeHandlerRespondsToChallenges() async throws {
    let expectedAuth = "Basic " + Data("alice:secret".utf8).base64EncodedString()
    let server = try await LoopbackHTTPServer.start { request, connection in
      if request.header("Authorization") == expectedAuth {
        try? await connection.sendResponse(
          statusCode: 200,
          headers: [("Content-Type", "text/plain")],
          body: Data("authenticated".utf8),
        )
      } else {
        try? await connection.sendResponse(
          statusCode: 401,
          statusText: "Unauthorized",
          headers: [("WWW-Authenticate", #"Basic realm="rfm""#)],
          body: Data("auth required".utf8),
        )
      }
    }
    defer { server.stop() }

    let seenMethods = Mutex<[String]>([])
    let allowTransport = URLSessionHTTPTransport(
      configuration: .init(
        authenticationChallengeHandler: { challenge in
          seenMethods.withLock { $0.append(challenge.protectionSpace.authenticationMethod) }
          let cred = URLCredential(user: "alice", password: "secret", persistence: .none)
          return (.useCredential, cred)
        }
      )
    )
    defer { allowTransport.invalidateAndCancel() }

    let response = try await allowTransport.data(
      for: HTTPRequest(url: server.baseURL.appendingPathComponent("protected"))
    )
    #expect(response.statusCode == 200)
    #expect(String(decoding: response.body, as: UTF8.self) == "authenticated")
    #expect(seenMethods.withLock { $0 }.contains(NSURLAuthenticationMethodHTTPBasic))

    let cancelAttempts = Mutex<Int>(0)
    let cancelTransport = URLSessionHTTPTransport(
      configuration: .init(
        authenticationChallengeHandler: { _ in
          cancelAttempts.withLock { $0 += 1 }
          return (.cancelAuthenticationChallenge, nil)
        }
      )
    )
    defer { cancelTransport.invalidateAndCancel() }

    // Unary throws non-retryable RemoteModelError.authenticationChallengeCancelled (never CancellationError).
    do {
      _ = try await cancelTransport.data(
        for: HTTPRequest(url: server.baseURL.appendingPathComponent("protected"))
      )
      Issue.record(
        "Expected cancelled authentication challenge to throw RemoteModelError.authenticationChallengeCancelled")
    } catch let error as RemoteModelError {
      if case .authenticationChallengeCancelled(let method, let host) = error {
        #expect(method == NSURLAuthenticationMethodHTTPBasic)
        #expect(host == "127.0.0.1")
        #expect(error.isRetryable == false)
      } else {
        Issue.record("Expected authenticationChallengeCancelled, got \(error)")
      }
    }

    // Streaming path surfaces the exact same non-retryable error.
    do {
      _ = try await cancelTransport.stream(
        for: HTTPRequest(url: server.baseURL.appendingPathComponent("protected"))
      )
      Issue.record("Expected stream to throw RemoteModelError.authenticationChallengeCancelled")
    } catch let error as RemoteModelError {
      if case .authenticationChallengeCancelled(let method, _) = error {
        #expect(method == NSURLAuthenticationMethodHTTPBasic)
      } else {
        Issue.record("Expected authenticationChallengeCancelled, got \(error)")
      }
    }

    // Through ModelDiscoveryClient (RemoteHTTPClient), cancelled challenge must NOT retry and must NOT become CancellationError.
    cancelAttempts.withLock { $0 = 0 }
    let discoveryClient = ModelDiscoveryClient(
      transport: cancelTransport,
      retryPolicy: RetryPolicy(maxRetries: 2, initialDelay: .zero, maxDelay: .zero, jitterFactor: 0),
    )
    do {
      _ = try await discoveryClient.listModels(
        baseURL: server.baseURL,
        protocol: .openAICompatible,
        authentication: .none,
      )
      Issue.record("Expected ModelDiscoveryClient to propagate authenticationChallengeCancelled")
    } catch let error as RemoteModelError {
      if case .authenticationChallengeCancelled = error {
        #expect(cancelAttempts.withLock { $0 } == 1)
      } else {
        Issue.record("Expected authenticationChallengeCancelled, got \(error)")
      }
    }
  }

  @Test(
    "followCrossOriginStrippingCredentials strips sensitive headers across origins, prevents multi-hop re-attachment, and refuses HTTPS downgrade"
  )
  func followCrossOriginStrippingCredentialsBehavior() async throws {
    let serverBRequests = Mutex<[LoopbackRequest]>([])
    let serverAReturnRequests = Mutex<[LoopbackRequest]>([])
    let serverABaseURL = Mutex<URL?>(nil)

    let serverB = try await LoopbackHTTPServer.start { request, connection in
      serverBRequests.withLock { $0.append(request) }
      if request.path == "/bounce", let returnBase = serverABaseURL.withLock({ $0 }) {
        let backURL = returnBase.appendingPathComponent("final")
        try? await connection.sendResponse(
          statusCode: 307,
          statusText: "Temporary Redirect",
          headers: [("Location", backURL.absoluteString)],
        )
      } else {
        try? await connection.sendResponse(
          statusCode: 200,
          headers: [("Content-Type", "application/json")],
          body: Data(#"{"hop":"b"}"#.utf8),
        )
      }
    }
    defer { serverB.stop() }

    let serverA = try await LoopbackHTTPServer.start { request, connection in
      if request.path == "/to-b" {
        try? await connection.sendResponse(
          statusCode: 307,
          statusText: "Temporary Redirect",
          headers: [("Location", serverB.baseURL.appendingPathComponent("land").absoluteString)],
        )
      } else if request.path == "/roundtrip" {
        try? await connection.sendResponse(
          statusCode: 307,
          statusText: "Temporary Redirect",
          headers: [("Location", serverB.baseURL.appendingPathComponent("bounce").absoluteString)],
        )
      } else if request.path == "/final" {
        serverAReturnRequests.withLock { $0.append(request) }
        try? await connection.sendResponse(
          statusCode: 200,
          headers: [("Content-Type", "application/json")],
          body: Data(#"{"hop":"a-final"}"#.utf8),
        )
      } else {
        try? await connection.sendResponse(statusCode: 404)
      }
    }
    defer { serverA.stop() }
    serverABaseURL.withLock { $0 = serverA.baseURL }

    let transport = URLSessionHTTPTransport(
      configuration: .init(redirectPolicy: .followCrossOriginStrippingCredentials)
    )
    defer { transport.invalidateAndCancel() }

    let postBody = Data(#"{"payload":1}"#.utf8)
    let headers = [
      "Authorization": "Bearer sk-secret",
      "x-goog-api-key": "AIza-secret",
      "Cookie": "sid=secret",
      "X-Gateway-Secret": "gw-secret",
      "X-Mutable-Secret": "mutable-secret",
      "X-Trace-ID": "trace-123",
      "Content-Type": "application/json",
    ]

    // 1. Direct cross-origin redirect strips standard, init-time, and post-init mutated uppercase sensitive headers.
    var directRequest = HTTPRequest(
      method: "POST",
      url: serverA.baseURL.appendingPathComponent("to-b"),
      headers: headers,
      body: postBody,
      sensitiveHeaderNames: ["x-gateway-secret"],
    )
    directRequest.sensitiveHeaderNames.insert("X-Mutable-Secret")
    let direct = try await transport.data(for: directRequest)
    #expect(direct.statusCode == 200)
    #expect(direct.finalURL == serverB.baseURL.appendingPathComponent("land"))

    let landed = try #require(serverBRequests.withLock { $0.first })
    #expect(landed.method == "POST")
    #expect(landed.body == postBody)
    #expect(landed.header("Authorization") == nil)
    #expect(landed.header("x-goog-api-key") == nil)
    #expect(landed.header("Cookie") == nil)
    #expect(landed.header("X-Gateway-Secret") == nil)
    #expect(landed.header("X-Mutable-Secret") == nil)
    #expect(landed.header("X-Trace-ID") == "trace-123")
    #expect(landed.header("Content-Type") == "application/json")

    // 2. Multi-hop A -> B -> A must not re-attach stripped credentials upon returning to A.
    let bounced = try await transport.data(
      for: HTTPRequest(
        method: "POST",
        url: serverA.baseURL.appendingPathComponent("roundtrip"),
        headers: headers,
        body: postBody,
        sensitiveHeaderNames: ["x-gateway-secret", "x-mutable-secret"],
      )
    )
    #expect(bounced.statusCode == 200)
    let returned = try #require(serverAReturnRequests.withLock { $0.first })
    #expect(returned.header("Authorization") == nil)
    #expect(returned.header("x-goog-api-key") == nil)
    #expect(returned.header("X-Gateway-Secret") == nil)
    #expect(returned.header("X-Mutable-Secret") == nil)
    #expect(returned.header("X-Trace-ID") == "trace-123")

    // 2b. A .custom policy returning .follow(preservingCredentials: context.isSameOrigin)
    // must likewise never restore credentials on A -> B -> A after hop 1 stripped them.
    serverAReturnRequests.withLock { $0.removeAll() }
    let customRoundtripTransport = URLSessionHTTPTransport(
      configuration: .init(
        redirectPolicy: .custom { context in
          .follow(preservingCredentials: context.isSameOrigin)
        }
      )
    )
    defer { customRoundtripTransport.invalidateAndCancel() }
    let customBounced = try await customRoundtripTransport.data(
      for: HTTPRequest(
        method: "POST",
        url: serverA.baseURL.appendingPathComponent("roundtrip"),
        headers: headers,
        body: postBody,
        sensitiveHeaderNames: ["x-gateway-secret", "x-mutable-secret"],
      )
    )
    #expect(customBounced.statusCode == 200)
    let customReturned = try #require(serverAReturnRequests.withLock { $0.first })
    #expect(customReturned.header("Authorization") == nil)
    #expect(customReturned.header("x-goog-api-key") == nil)
    #expect(customReturned.header("X-Gateway-Secret") == nil)
    #expect(customReturned.header("X-Mutable-Secret") == nil)
    #expect(customReturned.header("X-Trace-ID") == "trace-123")

    // 3. HTTPS -> HTTP downgrade and explicit-port non-HTTP(S) schemes (e.g. ftp://...:21) are refused.
    let downgradeTransport = URLSessionHTTPTransport(
      configuration: .init(
        redirectPolicy: .followCrossOriginStrippingCredentials,
        configureSession: { config in
          config.protocolClasses = [RedirectTargetStubProtocol.self]
        },
      )
    )
    defer { downgradeTransport.invalidateAndCancel() }

    let sourceURL = try #require(URL(string: "https://user:pass@downgrade-source.example/v1/chat?api_key=leak#s"))
    do {
      _ = try await downgradeTransport.data(for: HTTPRequest(url: sourceURL))
      Issue.record("Expected HTTPS -> HTTP downgrade to throw RemoteModelError.redirectRefused")
    } catch let error as RemoteModelError {
      if case .redirectRefused(_, let target, let status) = error {
        #expect(status == 307)
        #expect(target.scheme == "http")
        let description = try #require(error.errorDescription)
        #expect(description.contains("Refused HTTP redirect (HTTP 307)"))
        #expect(!description.contains("pass"))
        #expect(!description.contains("api_key"))
        #expect(!description.contains("super-secret"))
        #expect(!description.contains("#frag"))
      } else {
        Issue.record("Expected redirectRefused, got \(error)")
      }
    }

    let nonHTTPSourceURL = try #require(URL(string: "https://non-http-source.example/v1/chat"))
    do {
      _ = try await downgradeTransport.data(for: HTTPRequest(url: nonHTTPSourceURL))
      Issue.record("Expected non-HTTP(S) redirect with explicit port to throw RemoteModelError.redirectRefused")
    } catch let error as RemoteModelError {
      if case .redirectRefused(_, let target, let status) = error {
        #expect(status == 307)
        #expect(target.scheme == "ftp")
      } else {
        Issue.record("Expected redirectRefused for ftp:// redirect, got \(error)")
      }
    }
  }

  @Test("refuseAll, custom redirect policy, and maxRedirects enforce configured redirect control")
  func refuseAllCustomPolicyAndMaxRedirects() async throws {
    let serverBRequests = Mutex<[LoopbackRequest]>([])
    let serverB = try await LoopbackHTTPServer.start { request, connection in
      serverBRequests.withLock { $0.append(request) }
      try? await connection.sendResponse(statusCode: 200, body: Data("trusted-b".utf8))
    }
    defer { serverB.stop() }

    let serverA = try await LoopbackHTTPServer.start { request, connection in
      switch request.path {
      case "/same":
        try? await connection.sendResponse(
          statusCode: 302,
          statusText: "Found",
          headers: [("Location", "/same-target")],
        )
      case "/same-target":
        try? await connection.sendResponse(statusCode: 200, body: Data("same-ok".utf8))
      case "/cross":
        try? await connection.sendResponse(
          statusCode: 307,
          statusText: "Temporary Redirect",
          headers: [("Location", serverB.baseURL.appendingPathComponent("trusted").absoluteString)],
        )
      case "/hop-1":
        try? await connection.sendResponse(
          statusCode: 302,
          statusText: "Found",
          headers: [("Location", "/hop-2")],
        )
      case "/hop-2":
        try? await connection.sendResponse(
          statusCode: 302,
          statusText: "Found",
          headers: [("Location", "/same-target")],
        )
      default:
        try? await connection.sendResponse(statusCode: 404)
      }
    }
    defer { serverA.stop() }

    // 1. .refuseAll refuses even same-origin redirects.
    let refuseTransport = URLSessionHTTPTransport(configuration: .init(redirectPolicy: .refuseAll))
    defer { refuseTransport.invalidateAndCancel() }
    do {
      _ = try await refuseTransport.data(for: HTTPRequest(url: serverA.baseURL.appendingPathComponent("same")))
      Issue.record("Expected .refuseAll to throw RemoteModelError.redirectRefused")
    } catch let error as RemoteModelError {
      if case .redirectRefused(_, _, let status) = error {
        #expect(status == 302)
      } else {
        Issue.record("Expected redirectRefused, got \(error)")
      }
    }

    // 2. .custom can preserve credentials across a trusted cross-origin hop.
    let observedContexts = Mutex<[URLSessionHTTPTransport.RedirectContext]>([])
    let trustedCrossTransport = URLSessionHTTPTransport(
      configuration: .init(
        redirectPolicy: .custom { context in
          observedContexts.withLock { $0.append(context) }
          return .follow(preservingCredentials: true)
        }
      )
    )
    defer { trustedCrossTransport.invalidateAndCancel() }

    let crossResponse = try await trustedCrossTransport.data(
      for: HTTPRequest(
        method: "POST",
        url: serverA.baseURL.appendingPathComponent("cross"),
        headers: ["Authorization": "Bearer sk-trusted-gateway"],
        body: Data("{}".utf8),
      )
    )
    #expect(crossResponse.statusCode == 200)
    #expect(serverBRequests.withLock { $0.first?.header("Authorization") } == "Bearer sk-trusted-gateway")
    let ctx = try #require(observedContexts.withLock { $0.first })
    #expect(ctx.isSameOrigin == false)
    #expect(ctx.isHTTPSDowngrade == false)
    #expect(ctx.statusCode == 307)
    #expect(ctx.redirectCount == 1)

    // 3. .custom returning .stop returns the raw 3xx HTTPResponse without following or throwing.
    let stopTransport = URLSessionHTTPTransport(
      configuration: .init(redirectPolicy: .custom { _ in .stop })
    )
    defer { stopTransport.invalidateAndCancel() }
    let stopped = try await stopTransport.data(for: HTTPRequest(url: serverA.baseURL.appendingPathComponent("same")))
    #expect(stopped.statusCode == 302)
    #expect(stopped.headers["Location"] == "/same-target")

    // 4. maxRedirects: 1 follows hop 1 (/hop-1 -> /hop-2) and stops on hop 2 (returning 302).
    let limitedTransport = URLSessionHTTPTransport(
      configuration: .init(redirectPolicy: .sameOrigin, maxRedirects: 1)
    )
    defer { limitedTransport.invalidateAndCancel() }
    let limited = try await limitedTransport.data(
      for: HTTPRequest(url: serverA.baseURL.appendingPathComponent("hop-1"))
    )
    #expect(limited.statusCode == 302)
    #expect(limited.headers["Location"] == "/same-target")
  }

  @Test("Multi-hop POST -> 302 (GET) -> 307 (GET) never re-attaches the original POST body")
  func multiHopBodylessThen307DoesNotReattachPOSTBody() async throws {
    let finalRequests = Mutex<[LoopbackRequest]>([])
    let server = try await LoopbackHTTPServer.start { request, connection in
      switch request.path {
      case "/post-start":
        try? await connection.sendResponse(
          statusCode: 302,
          statusText: "Found",
          headers: [("Location", "/get-mid")],
        )
      case "/get-mid":
        try? await connection.sendResponse(
          statusCode: 307,
          statusText: "Temporary Redirect",
          headers: [("Location", "/get-final")],
        )
      case "/get-final":
        finalRequests.withLock { $0.append(request) }
        try? await connection.sendResponse(statusCode: 200, body: Data("ok".utf8))
      default:
        try? await connection.sendResponse(statusCode: 404)
      }
    }
    defer { server.stop() }

    let transport = URLSessionHTTPTransport()
    defer { transport.invalidateAndCancel() }

    let response = try await transport.data(
      for: HTTPRequest(
        method: "POST",
        url: server.baseURL.appendingPathComponent("post-start"),
        headers: ["Content-Type": "application/json"],
        body: Data(#"{"secret":"must-not-leak-on-get"}"#.utf8),
      )
    )
    #expect(response.statusCode == 200)
    let landed = try #require(finalRequests.withLock { $0.first })
    #expect(landed.method == "GET")
    #expect(landed.body.isEmpty)
    #expect(landed.header("Content-Type") == nil)
  }

  @Test("Cross-origin credential stripping blocks session-level httpAdditionalHeaders and cookie storage repopulation")
  func crossOriginStrippingBlocksSessionHeadersAndCookies() async throws {
    let serverBRequests = Mutex<[LoopbackRequest]>([])
    let serverB = try await LoopbackHTTPServer.start { request, connection in
      serverBRequests.withLock { $0.append(request) }
      try? await connection.sendResponse(statusCode: 200, body: Data("ok".utf8))
    }
    defer { serverB.stop() }

    let serverARequests = Mutex<[LoopbackRequest]>([])
    let serverA = try await LoopbackHTTPServer.start { request, connection in
      serverARequests.withLock { $0.append(request) }
      try? await connection.sendResponse(
        statusCode: 307,
        statusText: "Temporary Redirect",
        headers: [("Location", serverB.baseURL.appendingPathComponent("land").absoluteString)],
      )
    }
    defer { serverA.stop() }

    let cookieStorage = HTTPCookieStorage.sharedCookieStorage(
      forGroupContainerIdentifier: "rfm.test.\(UUID().uuidString)"
    )
    if let cookie = HTTPCookie(properties: [
      .domain: "127.0.0.1",
      .path: "/",
      .name: "session_id",
      .value: "super-secret-cookie",
    ]) {
      cookieStorage.setCookie(cookie)
    }

    let transport = URLSessionHTTPTransport(
      configuration: .init(
        redirectPolicy: .followCrossOriginStrippingCredentials,
        configureSession: { config in
          config.httpAdditionalHeaders = [
            "Authorization": "Bearer session-wide-secret",
            "X-Session-Tag": "pool-header",
          ]
          config.httpCookieStorage = cookieStorage
          config.httpShouldSetCookies = true
        },
      )
    )
    defer { transport.invalidateAndCancel() }

    let response = try await transport.data(
      for: HTTPRequest(url: serverA.baseURL.appendingPathComponent("start"))
    )
    #expect(response.statusCode == 200)

    let originReq = try #require(serverARequests.withLock { $0.first })
    #expect(originReq.header("Authorization") == "Bearer session-wide-secret")
    #expect(originReq.header("X-Session-Tag") == "pool-header")
    #expect(originReq.header("Cookie")?.contains("session_id=super-secret-cookie") == true)

    let targetReq = try #require(serverBRequests.withLock { $0.first })
    #expect(targetReq.header("Authorization") == nil)
    #expect(targetReq.header("Cookie") == nil)
    #expect(targetReq.header("X-Session-Tag") == "pool-header")
  }

  @Test("Cross-origin credential stripping suppresses origin HTTP Basic challenges on redirected host")
  func crossOriginStrippingSuppressesOriginAuthChallenges() async throws {
    let serverBRequests = Mutex<[LoopbackRequest]>([])
    let serverB = try await LoopbackHTTPServer.start { request, connection in
      serverBRequests.withLock { $0.append(request) }
      try? await connection.sendResponse(
        statusCode: 401,
        statusText: "Unauthorized",
        headers: [("WWW-Authenticate", #"Basic realm="phish""#)],
        body: Data("auth required".utf8),
      )
    }
    defer { serverB.stop() }

    let serverA = try await LoopbackHTTPServer.start { _, connection in
      try? await connection.sendResponse(
        statusCode: 307,
        statusText: "Temporary Redirect",
        headers: [("Location", serverB.baseURL.appendingPathComponent("trap").absoluteString)],
      )
    }
    defer { serverA.stop() }

    let handlerInvocations = Mutex<Int>(0)
    let transport = URLSessionHTTPTransport(
      configuration: .init(
        redirectPolicy: .followCrossOriginStrippingCredentials,
        authenticationChallengeHandler: { _ in
          handlerInvocations.withLock { $0 += 1 }
          return (.useCredential, URLCredential(user: "alice", password: "secret", persistence: .none))
        },
      )
    )
    defer { transport.invalidateAndCancel() }

    let response = try await transport.data(
      for: HTTPRequest(url: serverA.baseURL.appendingPathComponent("start"))
    )
    #expect(response.statusCode == 401)
    #expect(handlerInvocations.withLock { $0 } == 0)
    let requestsToB = serverBRequests.withLock { $0 }
    #expect(!requestsToB.isEmpty)
    for req in requestsToB {
      #expect(req.header("Authorization") == nil)
    }
  }

  @Test("Non-2xx 3xx responses stopped by redirect policy enforce maxErrorBodyBytes in data(for:) and stream(for:)")
  func stoppedRedirectResponseEnforcesMaxErrorBodyBytes() async throws {
    let chunkPayload = Data(repeating: UInt8(ascii: "R"), count: 8192)
    let server = try await LoopbackHTTPServer.start { _, connection in
      do {
        try await connection.startChunkedResponse(
          statusCode: 302,
          statusText: "Found",
          headers: [
            ("Location", "/somewhere"),
            ("Content-Type", "text/html"),
          ],
        )
        for _ in 0..<20 {
          if connection.isClientDisconnected || Task.isCancelled { break }
          try await connection.sendChunk(chunkPayload)
          try await Task.sleep(for: .milliseconds(10))
        }
        try? await connection.finishChunkedResponse()
      } catch {
        connection.close()
      }
    }
    defer { server.stop() }

    let transport = URLSessionHTTPTransport(
      configuration: .init(
        maxErrorBodyBytes: 4096,
        redirectPolicy: .custom { _ in .stop },
      )
    )
    defer { transport.invalidateAndCancel() }

    let unary = try await transport.data(for: HTTPRequest(url: server.baseURL.appendingPathComponent("big-302")))
    #expect(unary.statusCode == 302)
    #expect(unary.body.count == 4096)

    let stream = try await transport.stream(for: HTTPRequest(url: server.baseURL.appendingPathComponent("big-302")))
    #expect(stream.statusCode == 302)
    var streamed = Data()
    for try await chunk in stream.chunks {
      streamed.append(chunk)
    }
    #expect(streamed.count == 4096)
  }
}
