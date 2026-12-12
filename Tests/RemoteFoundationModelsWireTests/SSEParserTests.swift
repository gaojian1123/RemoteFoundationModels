import Foundation
import Testing
import RemoteFoundationModelsWire
import RemoteFoundationModelsTestSupport

@Suite("ByteLines and WHATWG SSE Parser")
struct SSEParserTests {
    @Test("ByteLines handles CRLF, LF, bare CR, BOM, and never splits on U+2028/U+2029")
    func byteLinesEdgeCases() {
        let bom = Data([0xEF, 0xBB, 0xBF])
        let payload = "first\r\nsecond\nthird\rfourth\u{2028}same\u{2029}line\n\ntrailing"
        var full = bom
        full.append(Data(payload.utf8))

        let chunks = Fixtures.chunk(full, mode: .singleByte)
        var lineSplitter = ByteLines()
        var lines: [String] = []
        for chunk in chunks {
            lines.append(contentsOf: lineSplitter.feed(chunk))
        }
        if let tail = lineSplitter.finish() {
            lines.append(tail)
        }

        #expect(lines == [
            "first",
            "second",
            "third",
            "fourth\u{2028}same\u{2029}line",
            "",
            "trailing",
        ])
    }

    @Test("SSEParser decodes fixture identically across all chunking modes including split Chinese UTF-8 and CRLF")
    func decodesFixtureAcrossChunkingModes() throws {
        let raw = Data(": keep-alive\r\n\r\nevent: message\r\nid: 42\r\ndata: {\"text\":\"你好，世界 🚀\"}\r\ndata:  indented\r\n\r\ndata: [DONE]\r\n\r\n".utf8)

        let modes: [FixtureChunkingMode] = [
            .whole,
            .singleByte,
            .fixedBytes(2),
            .fixedBytes(3),
            .splitUTF8AndCRLF,
            .perFrame,
        ]

        for mode in modes {
            let chunks = Fixtures.chunk(raw, mode: mode)
            var parser = SSEParser()
            var events: [SSEEvent] = []
            for chunk in chunks {
                events.append(contentsOf: parser.feed(chunk))
            }
            if let last = parser.finish() {
                events.append(last)
            }

            #expect(events.count == 2)
            #expect(events[0].event == "message")
            #expect(events[0].id == "42")
            #expect(events[0].data == "{\"text\":\"你好，世界 🚀\"}\n indented")
            #expect(events[0].isDoneSentinel == false)
            #expect(events[1].event == nil)
            #expect(events[1].data == "[DONE]")
            #expect(events[1].isDoneSentinel == true)
        }
    }

    @Test("Loads bundled .sse fixtures via Bundle.module and ignores comments")
    func loadsBundledFixtureAndIgnoresComments() throws {
        let chunks = try Fixtures.loadChunks(named: "basic-utf8-chinese.sse", chunking: .splitUTF8AndCRLF)
        var parser = SSEParser()
        var events: [SSEEvent] = []
        for chunk in chunks {
            events.append(contentsOf: parser.feed(chunk))
        }
        if let tail = parser.finish() {
            events.append(tail)
        }

        #expect(events.count == 2)
        #expect(events[0].data == #"{"text":"你好，世界"}"#)
        #expect(events[1].isDoneSentinel == true)
    }

    @Test("Comments alone never dispatch events, while EOF flushes an unterminated data frame")
    func commentsNeverDispatchAndEOFFlushes() {
        var parser = SSEParser()
        let commentEvents = parser.feed(Data(": keep-alive\n\n: another comment\r\n\r\n".utf8))
        #expect(commentEvents.isEmpty)

        let partial = parser.feed(Data("event: custom\nretry: 1500\nid: has\0nul\ndata: final payload".utf8))
        #expect(partial.isEmpty)

        let flushed = parser.finish()
        #expect(flushed != nil)
        #expect(flushed?.event == "custom")
        #expect(flushed?.retry == 1500)
        #expect(flushed?.id == nil)
        #expect(flushed?.data == "final payload")
    }
}
