import Foundation
import Synchronization

/// A single dispatched Server-Sent Event frame.
package struct SSEEvent: Sendable, Equatable {
  package var event: String?
  package var data: String
  package var id: String?
  package var retry: Int?

  package init(event: String? = nil, data: String, id: String? = nil, retry: Int? = nil) {
    self.event = event
    self.data = data
    self.id = id
    self.retry = retry
  }

  package var isDoneSentinel: Bool {
    data.trimmingCharacters(in: .whitespacesAndNewlines) == "[DONE]"
  }

  package var isErrorEvent: Bool {
    let name = event?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return name == "error" || name == "response.failed"
  }

  package var explicitErrorPayload: JSONObject? {
    guard isErrorEvent else { return nil }
    let text = data.trimmingCharacters(in: .whitespacesAndNewlines)
    if let json = try? JSONValue.parse(text),
      let payload = json.objectValue ?? json.arrayValue?.first?.objectValue
    {
      return payload
    }
    // Truncated JSON can include request fields that normal error extraction omits.
    if text.contains("{") || text.hasPrefix("[") || text.hasPrefix("\"") {
      return ["message": "Malformed JSON in an error event."]
    }
    return ["message": .string(text)]
  }
}

extension RemoteHTTPClient {
  /// Byte-level line splitter conforming to WHATWG SSE end-of-line rules (`\r\n`, `\n`, `\r`).
  ///
  /// Preserves blank lines, handles split multi-byte UTF-8 sequences and split CRLF pairs across
  /// chunk boundaries, strips a leading UTF-8 BOM, and never splits on U+2028 / U+2029 inside JSON.
  private struct ByteLines: Sendable {
    private var buffer: [UInt8] = []
    private var pendingCR = false
    private var hasProcessedFirstLine = false

    mutating func feed(_ chunk: Data) -> [String] {
      var lines: [String] = []
      chunk.withUnsafeBytes { rawBuffer in
        let bytes = rawBuffer.bindMemory(to: UInt8.self)
        for byte in bytes {
          if pendingCR {
            pendingCR = false
            if byte == 0x0A {
              continue
            }
          }
          if byte == 0x0D {
            lines.append(emitCurrentBuffer())
            pendingCR = true
          } else if byte == 0x0A {
            lines.append(emitCurrentBuffer())
          } else {
            buffer.append(byte)
          }
        }
      }
      return lines
    }

    mutating func finish() -> String? {
      pendingCR = false
      guard !buffer.isEmpty else { return nil }
      return emitCurrentBuffer()
    }

    private mutating func emitCurrentBuffer() -> String {
      if !hasProcessedFirstLine {
        hasProcessedFirstLine = true
        if buffer.count >= 3, buffer[0] == 0xEF, buffer[1] == 0xBB, buffer[2] == 0xBF {
          buffer.removeFirst(3)
        }
      }
      let line = String(decoding: buffer, as: UTF8.self)
      buffer.removeAll(keepingCapacity: true)
      return line
    }
  }

  /// Incremental WHATWG Server-Sent Events parser operating over raw byte chunks.
  private struct SSEParser: Sendable {
    private var byteLines = ByteLines()
    private var currentEvent: String?
    private var dataLines: [String] = []
    private var currentID: String?
    private var currentRetry: Int?

    mutating func feed(_ chunk: Data) -> [SSEEvent] {
      let lines = byteLines.feed(chunk)
      var events: [SSEEvent] = []
      for line in lines {
        if let event = feedLine(line) {
          events.append(event)
        }
      }
      return events
    }

    mutating func feedLine(_ line: String) -> SSEEvent? {
      if line.isEmpty {
        return dispatchPendingEvent()
      }
      if line.first == ":" {
        return nil
      }

      let field: Substring
      var value: Substring
      if let colonIndex = line.firstIndex(of: ":") {
        field = line[..<colonIndex]
        let afterColon = line.index(after: colonIndex)
        value = line[afterColon...]
        if value.first == " " {
          value = value.dropFirst()
        }
      } else {
        field = line[...]
        value = ""
      }

      switch field {
      case "data":
        dataLines.append(String(value))
      case "event":
        currentEvent = String(value)
      case "id":
        if !value.contains("\0") {
          currentID = String(value)
        }
      case "retry":
        if !value.isEmpty, value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let ms = Int(value) {
          currentRetry = ms
        }
      default:
        break
      }
      return nil
    }

    mutating func finish() -> SSEEvent? {
      if let tailLine = byteLines.finish(), let event = feedLine(tailLine) {
        return event
      }
      return dispatchPendingEvent()
    }

    private mutating func dispatchPendingEvent() -> SSEEvent? {
      defer {
        currentEvent = nil
        dataLines.removeAll(keepingCapacity: true)
        currentID = nil
        currentRetry = nil
      }
      guard !dataLines.isEmpty else {
        return nil
      }
      let payload = dataLines.joined(separator: "\n")
      return SSEEvent(
        event: currentEvent,
        data: payload,
        id: currentID,
        retry: currentRetry,
      )
    }
  }

  /// Mutex-protected lifecycle coordinator for a single SSE stream attempt ensuring idempotent
  /// shutdown across reader, watchdog, `onTermination`, `withTaskCancellationHandler`, and `defer`.
  private final class SSEStreamController: Sendable {
    private struct State: Sendable {
      var lastFrameActivity: ContinuousClock.Instant
      var isFinished = false
      var didTimeOut = false
      var didCancelTransport = false
      var readerTask: Task<Void, Never>?
      var watchdogTask: Task<Void, Never>?
    }

    private let state: Mutex<State>
    private let clock: RemoteHTTPClientClock
    private let continuation: AsyncThrowingStream<SSEEvent, any Error>.Continuation
    private let cancelStreamResponse: @Sendable () -> Void

    init(
      clock: RemoteHTTPClientClock,
      continuation: AsyncThrowingStream<SSEEvent, any Error>.Continuation,
      cancelStreamResponse: @escaping @Sendable () -> Void,
    ) {
      self.clock = clock
      self.state = Mutex(State(lastFrameActivity: clock.monotonicNow()))
      self.continuation = continuation
      self.cancelStreamResponse = cancelStreamResponse
    }

    var didTimeOut: Bool {
      state.withLock { $0.didTimeOut }
    }

    func setTasks(reader: Task<Void, Never>, watchdog: Task<Void, Never>?) {
      let alreadyFinished = state.withLock { state -> Bool in
        if state.isFinished { return true }
        state.readerTask = reader
        state.watchdogTask = watchdog
        return false
      }
      if alreadyFinished {
        reader.cancel()
        watchdog?.cancel()
      }
    }

    func recordFrameActivity() {
      let instant = clock.monotonicNow()
      state.withLock { $0.lastFrameActivity = instant }
    }

    func lastActivity() -> ContinuousClock.Instant {
      state.withLock { $0.lastFrameActivity }
    }

    func yield(_ event: SSEEvent) {
      let active = state.withLock { !$0.isFinished }
      if active {
        continuation.yield(event)
      }
    }

    func finishNormally() {
      let watchdog = state.withLock { state -> Task<Void, Never>?? in
        guard !state.isFinished else { return nil }
        state.isFinished = true
        let task = state.watchdogTask
        state.readerTask = nil
        state.watchdogTask = nil
        return .some(task)
      }
      guard let watchdog else { return }
      watchdog?.cancel()
      continuation.finish()
    }

    func finishWithTimeout(idleTimeout: Duration) {
      let outcome = state.withLock {
        state -> (reader: Task<Void, Never>?, watchdog: Task<Void, Never>?, shouldCancelTransport: Bool)? in
        guard !state.isFinished else { return nil }
        state.isFinished = true
        state.didTimeOut = true
        let shouldCancel = !state.didCancelTransport
        state.didCancelTransport = true
        let reader = state.readerTask
        let watchdog = state.watchdogTask
        state.readerTask = nil
        state.watchdogTask = nil
        return (reader, watchdog, shouldCancel)
      }
      guard let outcome else { return }
      let message = RemoteHTTPClient.idleTimeoutMessage(idleTimeout)
      let failure = RemoteHTTPFailure(
        classification: .timeout(message: message),
        message: message,
        hadCommittedOutput: false,
      )
      continuation.finish(throwing: failure)
      outcome.watchdog?.cancel()
      outcome.reader?.cancel()
      if outcome.shouldCancelTransport {
        cancelStreamResponse()
      }
    }

    func finishWithError(_ error: any Error) {
      let outcome = state.withLock {
        state -> (reader: Task<Void, Never>?, watchdog: Task<Void, Never>?, shouldCancelTransport: Bool)? in
        guard !state.isFinished else { return nil }
        state.isFinished = true
        let shouldCancel = !state.didCancelTransport
        state.didCancelTransport = true
        let reader = state.readerTask
        let watchdog = state.watchdogTask
        state.readerTask = nil
        state.watchdogTask = nil
        return (reader, watchdog, shouldCancel)
      }
      guard let outcome else { return }
      continuation.finish(throwing: error)
      outcome.watchdog?.cancel()
      outcome.reader?.cancel()
      if outcome.shouldCancelTransport {
        cancelStreamResponse()
      }
    }

    func cancelAll() {
      let outcome = state.withLock {
        state -> (
          shouldFinish: Bool,
          shouldCancelTransport: Bool,
          reader: Task<Void, Never>?,
          watchdog: Task<Void, Never>?,
        ) in
        let shouldFinish = !state.isFinished
        state.isFinished = true
        let shouldCancel = !state.didCancelTransport
        state.didCancelTransport = true
        let reader = state.readerTask
        let watchdog = state.watchdogTask
        state.readerTask = nil
        state.watchdogTask = nil
        return (shouldFinish, shouldCancel, reader, watchdog)
      }
      if outcome.shouldFinish {
        continuation.finish(throwing: CancellationError())
      }
      outcome.watchdog?.cancel()
      outcome.reader?.cancel()
      if outcome.shouldCancelTransport {
        cancelStreamResponse()
      }
    }
  }

  /// Parses all SSE events from a buffered payload (used for SSE-framed HTTP error bodies).
  static func parseSSEEvents(from data: Data) -> [SSEEvent] {
    var parser = SSEParser()
    var events = parser.feed(data)
    if let tail = parser.finish() {
      events.append(tail)
    }
    return events
  }

  static func idleTimeoutMessage(_ idleTimeout: Duration?) -> String {
    if let idleTimeout {
      return "SSE stream timed out after \(idleTimeout) without receiving an event."
    }
    return "SSE stream timed out while idle."
  }

  func performSSEDelivery<Result>(
    streamResponse: HTTPResponse,
    idleTimeout: Duration?,
    attempt: RemoteHTTPAttempt,
    consume: (RemoteHTTPDelivery, RemoteHTTPAttempt) async throws -> Result,
  ) async throws -> Result {
    if Task.isCancelled {
      streamResponse.cancel()
      throw CancellationError()
    }

    let (eventStream, continuation) = AsyncThrowingStream<SSEEvent, any Error>.makeStream()
    let controller = SSEStreamController(
      clock: clock,
      continuation: continuation,
      cancelStreamResponse: { streamResponse.lifetime.stop() },
    )

    continuation.onTermination = { _ in
      controller.cancelAll()
    }

    let readerTask = Task.detached {
      var parser = SSEParser()
      do {
        for try await chunk in streamResponse.chunks {
          if Task.isCancelled {
            controller.finishWithError(CancellationError())
            return
          }
          let events = parser.feed(chunk)
          if !events.isEmpty {
            controller.recordFrameActivity()
            for event in events {
              controller.yield(event)
            }
          }
        }
        if Task.isCancelled {
          controller.finishWithError(CancellationError())
          return
        }
        if let tail = parser.finish() {
          controller.recordFrameActivity()
          controller.yield(tail)
        }
        controller.finishNormally()
      } catch {
        controller.finishWithError(attempt.transportError(error))
      }
    }

    let watchdogTask: Task<Void, Never>?
    if let idleTimeout, idleTimeout > .zero {
      let maxPoll = clock.maxWatchdogPollInterval > .zero ? clock.maxWatchdogPollInterval : .seconds(5)
      let localClock = clock
      // Detached to avoid inheriting caller actor isolation (e.g., @MainActor).
      watchdogTask = Task.detached {
        while !Task.isCancelled {
          let elapsed = localClock.monotonicNow() - controller.lastActivity()
          if elapsed >= idleTimeout {
            controller.finishWithTimeout(idleTimeout: idleTimeout)
            return
          }
          let remaining = idleTimeout - elapsed
          let waitStep = remaining < maxPoll ? remaining : maxPoll
          do {
            try await localClock.watchdogSleep(waitStep)
          } catch {
            return
          }
        }
      }
    } else {
      watchdogTask = nil
    }

    controller.setTasks(reader: readerTask, watchdog: watchdogTask)

    defer {
      controller.cancelAll()
    }

    do {
      return try await withTaskCancellationHandler {
        try await consume(.sse(streamResponse.lifetime.checked(eventStream)), attempt)
      } onCancel: {
        controller.cancelAll()
      }
    } catch {
      // Task cancellation always takes precedence over a concurrent watchdog timeout.
      if Task.isCancelled || error is CancellationError {
        throw CancellationError()
      }
      if controller.didTimeOut, var failure = error as? RemoteHTTPFailure {
        failure.hadCommittedOutput = attempt.isCommitted
        if case .timeout(let timeoutStatus, _, let code, let message) = failure.classification,
          let retryAfter = Self.extractRetryAfter(
            headers: streamResponse.headers,
            rpcRetryDelay: nil,
            now: clock.now(),
          )
        {
          failure.classification = .timeout(
            statusCode: timeoutStatus, retryAfter: retryAfter, providerCode: code, message: message,
          )
        }
        throw failure
      }
      throw error
    }
  }
}
