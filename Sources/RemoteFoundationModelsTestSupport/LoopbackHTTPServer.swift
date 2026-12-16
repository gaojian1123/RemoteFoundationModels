import Dispatch
public import Foundation
import Network
import Synchronization

/// Parsed raw HTTP/1.1 request received by `LoopbackHTTPServer`.
public struct LoopbackRequest: Sendable, Equatable {
  /// HTTP method verb (for example `"GET"` or `"POST"`).
  public var method: String
  /// Request target path and query string.
  public var path: String
  /// Ordered HTTP header name/value pairs as received on the wire.
  public var headers: [(name: String, value: String)]
  /// Decoded HTTP request body bytes.
  public var body: Data

  /// Creates a parsed loopback HTTP request.
  public init(method: String, path: String, headers: [(name: String, value: String)], body: Data) {
    self.method = method
    self.path = path
    self.headers = headers
    self.body = body
  }

  /// Performs a case-insensitive lookup for the first header value matching `name`.
  public func header(_ name: String) -> String? {
    let needle = name.lowercased()
    return headers.first(where: { $0.name.lowercased() == needle })?.value
  }

  /// Returns whether two loopback requests have identical method, path, headers, and body.
  public static func == (lhs: LoopbackRequest, rhs: LoopbackRequest) -> Bool {
    lhs.method == rhs.method
      && lhs.path == rhs.path
      && lhs.body == rhs.body
      && lhs.headers.count == rhs.headers.count
      && zip(lhs.headers, rhs.headers).allSatisfy { $0.name == $1.name && $0.value == $1.value }
  }
}

/// Errors thrown by `LoopbackHTTPServer` and `LoopbackConnection`.
public enum LoopbackServerError: Error, LocalizedError, Sendable {
  /// The loopback listener failed to bind or enter the ready state.
  case failedToStart(String)
  /// The remote test client closed the connection before a write completed.
  case clientDisconnected

  /// Localized human-readable description of the loopback server error.
  public var errorDescription: String? {
    switch self {
    case .failedToStart(let reason):
      return "LoopbackHTTPServer failed to start: \(reason)"
    case .clientDisconnected:
      return "Loopback HTTP client disconnected."
    }
  }
}

/// Active TCP connection to a loopback HTTP client, supporting both unary and chunked/SSE streaming.
public final class LoopbackConnection: Sendable {
  private let connection: NWConnection
  private let disconnected = Mutex<Bool>(false)

  fileprivate init(connection: NWConnection) {
    self.connection = connection
  }

  /// Whether the connected loopback client has closed or errored the TCP stream.
  public var isClientDisconnected: Bool {
    disconnected.withLock { $0 }
  }

  fileprivate func markDisconnected() {
    disconnected.withLock { $0 = true }
  }

  fileprivate func startDisconnectMonitor() {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
      guard let self else { return }
      if isComplete || error != nil {
        self.markDisconnected()
        return
      }
      if !self.isClientDisconnected {
        self.startDisconnectMonitor()
      }
    }
  }

  /// Writes raw bytes directly to the underlying TCP connection.
  public func sendRaw(_ data: Data) async throws {
    if isClientDisconnected {
      throw LoopbackServerError.clientDisconnected
    }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      connection.send(
        content: data,
        completion: .contentProcessed { [weak self] error in
          if error != nil {
            self?.markDisconnected()
            continuation.resume(throwing: LoopbackServerError.clientDisconnected)
          } else {
            continuation.resume()
          }
        },
      )
    }
  }

  /// Sends a complete unary HTTP/1.1 response and closes the connection.
  public func sendResponse(
    statusCode: Int,
    statusText: String = "OK",
    headers: [(String, String)] = [],
    body: Data = Data(),
  ) async throws {
    var headerLines = "HTTP/1.1 \(statusCode) \(statusText)\r\n"
    var hasContentLength = false
    var hasConnection = false
    for (name, value) in headers {
      if name.lowercased() == "content-length" { hasContentLength = true }
      if name.lowercased() == "connection" { hasConnection = true }
      headerLines += "\(name): \(value)\r\n"
    }
    if !hasContentLength {
      headerLines += "Content-Length: \(body.count)\r\n"
    }
    if !hasConnection {
      headerLines += "Connection: close\r\n"
    }
    headerLines += "\r\n"

    var payload = Data(headerLines.utf8)
    payload.append(body)
    try await sendRaw(payload)
    close()
  }

  /// Sends HTTP/1.1 response headers with `Transfer-Encoding: chunked`.
  public func startChunkedResponse(
    statusCode: Int,
    statusText: String = "OK",
    headers: [(String, String)] = [],
  ) async throws {
    var headerLines = "HTTP/1.1 \(statusCode) \(statusText)\r\n"
    for (name, value) in headers {
      headerLines += "\(name): \(value)\r\n"
    }
    headerLines += "Transfer-Encoding: chunked\r\n"
    headerLines += "Connection: close\r\n\r\n"
    try await sendRaw(Data(headerLines.utf8))
  }

  /// Sends a single HTTP/1.1 chunked-encoding frame for `data`.
  public func sendChunk(_ data: Data) async throws {
    guard !data.isEmpty else { return }
    var frame = Data("\(String(data.count, radix: 16))\r\n".utf8)
    frame.append(data)
    frame.append(Data("\r\n".utf8))
    try await sendRaw(frame)
  }

  /// Writes the terminating zero-length chunk and closes the connection.
  public func finishChunkedResponse() async throws {
    try await sendRaw(Data("0\r\n\r\n".utf8))
    close()
  }

  /// Marks the connection disconnected and cancels the underlying `NWConnection`.
  public func close() {
    markDisconnected()
    connection.cancel()
  }
}

/// Zero-dependency localhost TCP HTTP/1.1 server built on `Network.framework` (`NWListener`)
/// for testing real `URLSessionHTTPTransport` redirects, SSE idle watchdogs, and stream cancellation.
public final class LoopbackHTTPServer: Sendable {
  /// Asynchronous callback handling each accepted loopback HTTP request.
  public typealias RequestHandler = @Sendable (LoopbackRequest, LoopbackConnection) async -> Void

  private struct State: Sendable {
    var connections: [ObjectIdentifier: NWConnection] = [:]
    var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    var port: UInt16 = 0
    var stopped = false
  }

  private let listener: NWListener
  private let queue: DispatchQueue
  private let handler: RequestHandler
  private let state = Mutex<State>(State())

  /// Ephemeral TCP port bound by this loopback server.
  public var port: UInt16 {
    state.withLock { $0.port }
  }

  /// Base HTTP URL pointing to this server on `127.0.0.1`.
  public var baseURL: URL {
    guard let url = URL(string: "http://127.0.0.1:\(port)") else {
      preconditionFailure("Failed to construct loopback URL for port \(port).")
    }
    return url
  }

  private init(listener: NWListener, queue: DispatchQueue, handler: @escaping RequestHandler) {
    self.listener = listener
    self.queue = queue
    self.handler = handler
  }

  private func setPort(_ port: UInt16) {
    state.withLock { $0.port = port }
  }

  /// Starts a new loopback HTTP/1.1 server bound to an ephemeral local TCP port.
  public static func start(handler: @escaping RequestHandler) async throws -> LoopbackHTTPServer {
    let params = NWParameters.tcp
    params.allowLocalEndpointReuse = true
    params.acceptLocalOnly = true

    let listener = try NWListener(using: params, on: .any)
    let queue = DispatchQueue(label: "remote-foundation-models.loopback-server.\(UUID().uuidString)")
    let server = LoopbackHTTPServer(listener: listener, queue: queue, handler: handler)
    listener.newConnectionHandler = { [weak server] connection in
      server?.handleIncomingConnection(connection)
    }

    let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
      let resumed = Mutex<Bool>(false)
      listener.stateUpdateHandler = { state in
        switch state {
        case .ready:
          let alreadyResumed = resumed.withLock { flag -> Bool in
            if flag { return true }
            flag = true
            return false
          }
          guard !alreadyResumed else { return }
          if let port = listener.port?.rawValue {
            continuation.resume(returning: port)
          } else {
            continuation.resume(throwing: LoopbackServerError.failedToStart("No bound port reported."))
          }
        case .failed(let error):
          let alreadyResumed = resumed.withLock { flag -> Bool in
            if flag { return true }
            flag = true
            return false
          }
          guard !alreadyResumed else { return }
          continuation.resume(throwing: LoopbackServerError.failedToStart(error.localizedDescription))
        case .cancelled:
          let alreadyResumed = resumed.withLock { flag -> Bool in
            if flag { return true }
            flag = true
            return false
          }
          guard !alreadyResumed else { return }
          continuation.resume(throwing: LoopbackServerError.failedToStart("Listener cancelled before ready."))
        default:
          break
        }
      }
      listener.start(queue: queue)
    }

    server.setPort(boundPort)
    return server
  }

  /// Stops listening and cancels all active client tasks and TCP connections.
  public func stop() {
    let (connections, tasks) = state.withLock { state -> ([NWConnection], [Task<Void, Never>]) in
      state.stopped = true
      let conns = Array(state.connections.values)
      let running = Array(state.activeTasks.values)
      state.connections.removeAll()
      state.activeTasks.removeAll()
      return (conns, running)
    }
    listener.cancel()
    for task in tasks {
      task.cancel()
    }
    for connection in connections {
      connection.cancel()
    }
  }

  deinit {
    stop()
  }

  private func handleIncomingConnection(_ connection: NWConnection) {
    let id = ObjectIdentifier(connection)
    let shouldStart = state.withLock { state -> Bool in
      guard !state.stopped else { return false }
      state.connections[id] = connection
      return true
    }
    guard shouldStart else {
      connection.cancel()
      return
    }

    let wrapper = LoopbackConnection(connection: connection)
    connection.stateUpdateHandler = { [weak self, weak wrapper] newState in
      switch newState {
      case .failed, .cancelled:
        wrapper?.markDisconnected()
        _ = self?.state.withLock { state in
          state.connections.removeValue(forKey: id)
        }
      default:
        break
      }
    }
    connection.start(queue: queue)

    let task = Task { [weak self] in
      defer {
        self?.state.withLock { state in
          state.activeTasks.removeValue(forKey: id)
          state.connections.removeValue(forKey: id)
        }
      }
      guard let request = await Self.readHTTPRequest(from: connection) else {
        connection.cancel()
        return
      }
      wrapper.startDisconnectMonitor()
      await self?.handler(request, wrapper)
    }
    state.withLock { state in
      state.activeTasks[id] = task
    }
  }

  private static func readHTTPRequest(from connection: NWConnection) async -> LoopbackRequest? {
    var buffer = Data()
    let delimiter = Data("\r\n\r\n".utf8)
    var headerEndRange: Range<Data.Index>?

    while headerEndRange == nil {
      guard let chunk = await receiveSome(from: connection), !chunk.isEmpty else {
        return nil
      }
      buffer.append(chunk)
      headerEndRange = buffer.range(of: delimiter)
    }

    guard let range = headerEndRange else { return nil }
    let headerData = buffer[..<range.lowerBound]
    var bodyData = Data(buffer[range.upperBound...])

    guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
    let lines = headerText.components(separatedBy: "\r\n")
    guard let requestLine = lines.first else { return nil }
    let parts = requestLine.split(separator: " ", maxSplits: 2)
    guard parts.count >= 2 else { return nil }
    let method = String(parts[0])
    let path = String(parts[1])

    var headers: [(name: String, value: String)] = []
    var contentLength: Int?
    var isChunked = false

    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
      let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
      headers.append((name: name, value: value))
      let lower = name.lowercased()
      if lower == "content-length", let len = Int(value) {
        contentLength = len
      } else if lower == "transfer-encoding", value.lowercased().contains("chunked") {
        isChunked = true
      }
    }

    if let expectedLength = contentLength {
      while bodyData.count < expectedLength {
        guard let more = await receiveSome(from: connection), !more.isEmpty else {
          break
        }
        bodyData.append(more)
      }
      if bodyData.count > expectedLength {
        bodyData = Data(bodyData.prefix(expectedLength))
      }
    } else if isChunked {
      while !bodyData.containsChunkedTerminator() {
        guard let more = await receiveSome(from: connection), !more.isEmpty else {
          break
        }
        bodyData.append(more)
      }
      bodyData = decodeChunkedBody(bodyData)
    }

    return LoopbackRequest(method: method, path: path, headers: headers, body: bodyData)
  }

  private static func receiveSome(from connection: NWConnection) async -> Data? {
    await withCheckedContinuation { continuation in
      connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
        if let data, !data.isEmpty {
          continuation.resume(returning: data)
        } else if isComplete || error != nil {
          continuation.resume(returning: nil)
        } else {
          continuation.resume(returning: nil)
        }
      }
    }
  }

  private static func decodeChunkedBody(_ raw: Data) -> Data {
    var result = Data()
    var cursor = raw.startIndex
    let crlf = Data("\r\n".utf8)
    while cursor < raw.endIndex {
      guard let lineEnd = raw[cursor...].range(of: crlf) else { break }
      let sizeStr =
        String(decoding: raw[cursor..<lineEnd.lowerBound], as: UTF8.self)
        .split(separator: ";").first
        .map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
      guard let chunkSize = Int(sizeStr, radix: 16) else { break }
      cursor = lineEnd.upperBound
      if chunkSize == 0 {
        break
      }
      guard let dataEnd = raw.index(cursor, offsetBy: chunkSize, limitedBy: raw.endIndex) else {
        break
      }
      result.append(raw[cursor..<dataEnd])
      cursor = raw.index(dataEnd, offsetBy: 2, limitedBy: raw.endIndex) ?? raw.endIndex
    }
    return result
  }
}

private extension Data {
  func containsChunkedTerminator() -> Bool {
    range(of: Data("0\r\n\r\n".utf8)) != nil
  }
}
