package import Foundation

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
}

/// Incremental WHATWG Server-Sent Events parser operating over raw byte chunks.
package struct SSEParser: Sendable {
    private var byteLines = ByteLines()
    private var currentEvent: String?
    private var dataLines: [String] = []
    private var currentID: String?
    private var currentRetry: Int?
    package private(set) var lastEventID: String?

    package init() {}

    package mutating func feed(_ chunk: Data) -> [SSEEvent] {
        let lines = byteLines.feed(chunk)
        var events: [SSEEvent] = []
        for line in lines {
            if let event = feedLine(line) {
                events.append(event)
            }
        }
        return events
    }

    package mutating func feedLine(_ line: String) -> SSEEvent? {
        if line.isEmpty {
            return dispatchPendingEvent()
        }
        if line.first == ":" {
            // Comment line (e.g. `: keep-alive`) — ignored and never dispatches an event.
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
                let idString = String(value)
                currentID = idString
                lastEventID = idString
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

    package mutating func finish() -> SSEEvent? {
        if let tailLine = byteLines.finish() {
            if let event = feedLine(tailLine) {
                return event
            }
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
            retry: currentRetry
        )
    }
}
