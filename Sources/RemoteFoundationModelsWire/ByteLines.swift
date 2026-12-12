package import Foundation

/// Byte-level line splitter conforming to WHATWG SSE end-of-line rules (`\r\n`, `\n`, `\r`).
/// Unlike `URLSession.AsyncBytes.lines`, this preserves blank lines, handles split multi-byte
/// UTF-8 sequences and split CRLF pairs across chunk boundaries, strips a leading UTF-8 BOM,
/// and never splits on Unicode U+2028 / U+2029 inside JSON payloads.
package struct ByteLines: Sendable {
    private var buffer: [UInt8] = []
    private var pendingCR = false
    private var hasProcessedFirstLine = false

    package init() {}

    package mutating func feed(_ chunk: Data) -> [String] {
        var lines: [String] = []
        chunk.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            for byte in bytes {
                if pendingCR {
                    pendingCR = false
                    if byte == 0x0A {
                        // Complete CRLF pair; line was already emitted on CR.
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

    package mutating func finish() -> String? {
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
