public import Foundation

public enum FixtureError: Error, LocalizedError, Sendable, Equatable {
    case notFound(name: String, subdirectory: String?)

    public var errorDescription: String? {
        switch self {
        case .notFound(let name, let subdirectory):
            if let subdirectory {
                return "Fixture '\(name)' not found in subdirectory '\(subdirectory)'."
            }
            return "Fixture '\(name)' not found in bundle."
        }
    }
}

public enum FixtureChunkingMode: Sendable, Equatable {
    /// Delivers the payload as a single chunk.
    case whole
    /// Delivers 1 byte per chunk to stress UTF-8 multi-byte and CRLF boundaries.
    case singleByte
    /// Delivers fixed-size chunks.
    case fixedBytes(Int)
    /// Explicitly cuts inside multi-byte UTF-8 sequences and between `\r` and `\n`.
    case splitUTF8AndCRLF
    /// Splits on SSE frame boundaries (`\r\n\r\n` or `\n\n`).
    case perFrame
}

public enum Fixtures {
    public static func loadData(named name: String, subdirectory: String? = nil) throws -> Data {
        let baseSubdirectory = subdirectory.map { "Fixtures/\($0)" } ?? "Fixtures"
        let nsName = name as NSString
        let resource = nsName.deletingPathExtension
        let ext = nsName.pathExtension.isEmpty ? nil : nsName.pathExtension

        if let url = Bundle.module.url(
            forResource: resource,
            withExtension: ext,
            subdirectory: baseSubdirectory
        ) {
            return try Data(contentsOf: url)
        }
        throw FixtureError.notFound(name: name, subdirectory: subdirectory)
    }

    public static func loadChunks(
        named name: String,
        subdirectory: String? = nil,
        chunking: FixtureChunkingMode
    ) throws -> [Data] {
        let data = try loadData(named: name, subdirectory: subdirectory)
        return chunk(data, mode: chunking)
    }

    public static func chunk(_ data: Data, mode: FixtureChunkingMode) -> [Data] {
        guard !data.isEmpty else { return [] }
        switch mode {
        case .whole:
            return [data]

        case .singleByte:
            return data.indices.map { idx in
                Data([data[idx]])
            }

        case .fixedBytes(let size):
            let step = max(1, size)
            var result: [Data] = []
            var offset = data.startIndex
            while offset < data.endIndex {
                let end = data.index(offset, offsetBy: step, limitedBy: data.endIndex) ?? data.endIndex
                result.append(Data(data[offset..<end]))
                offset = end
            }
            return result

        case .splitUTF8AndCRLF:
            // Cut immediately after '\r' when followed by '\n', and after the first byte of
            // any multi-byte UTF-8 lead byte (0xC0...0xF7).
            let bytes = Array(data)
            var result: [Data] = []
            var start = 0
            var i = 0
            while i < bytes.count {
                let b = bytes[i]
                if b == 0x0D, i + 1 < bytes.count, bytes[i + 1] == 0x0A {
                    result.append(Data(bytes[start...i]))
                    start = i + 1
                    i += 1
                    continue
                }
                if b >= 0xC0, i + 1 < bytes.count {
                    result.append(Data(bytes[start...i]))
                    start = i + 1
                    i += 1
                    continue
                }
                i += 1
            }
            if start < bytes.count {
                result.append(Data(bytes[start..<bytes.count]))
            }
            return result

        case .perFrame:
            let bytes = Array(data)
            var result: [Data] = []
            var start = 0
            var i = 0
            while i < bytes.count {
                if i + 3 < bytes.count,
                   bytes[i] == 0x0D, bytes[i + 1] == 0x0A,
                   bytes[i + 2] == 0x0D, bytes[i + 3] == 0x0A
                {
                    let end = i + 4
                    result.append(Data(bytes[start..<end]))
                    start = end
                    i = end
                    continue
                }
                if i + 1 < bytes.count, bytes[i] == 0x0A, bytes[i + 1] == 0x0A {
                    let end = i + 2
                    result.append(Data(bytes[start..<end]))
                    start = end
                    i = end
                    continue
                }
                i += 1
            }
            if start < bytes.count {
                result.append(Data(bytes[start..<bytes.count]))
            }
            return result
        }
    }
}
