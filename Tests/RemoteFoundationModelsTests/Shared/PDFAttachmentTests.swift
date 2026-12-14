import CoreGraphics
import Foundation
import FoundationModels
import Synchronization
import Testing
import UniformTypeIdentifiers
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

@Suite("Inline PDF attachments")
struct PDFAttachmentTests {
  @Test("Options written without the PDF field still decode with uploads disabled")
  func oldOptionsDecode() throws {
    func check<T: Codable & Equatable>(_ options: T) throws {
      let encoded = try JSONEncoder().encode(options)
      let object = try JSONObject.parse(encoded)
      #expect(object["pdfAttachments"] == nil)
      #expect(try JSONDecoder().decode(T.self, from: encoded) == options)
      // Preserve Duration's UInt64 words rather than round-tripping them through Double.
      let withNull = Data(#"{"pdfAttachments":null,"#.utf8) + encoded.dropFirst()
      #expect(try JSONDecoder().decode(T.self, from: withNull) == options)
    }
    try check(OpenAIChatCompletionsOptions())
    try check(OpenAIResponsesOptions())
    try check(GeminiInteractionsOptions())
    try check(AnthropicMessagesOptions())
  }

  #if canImport(FoundationModels, _version: 2.1.14)
    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    private struct PDF: DataAttachmentRepresentable {
      let transcriptRepresentation: Transcript.DataAttachment
      init(_ attachment: Transcript.DataAttachment) { transcriptRepresentation = attachment }
    }

    private func document() throws -> Data {
      let data = NSMutableData()
      let consumer = try #require(CGDataConsumer(data: data))
      var box = CGRect(x: 0, y: 0, width: 72, height: 72)
      let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
      context.beginPDFPage(nil)
      context.fill(box)
      context.endPDFPage()
      context.closePDF()
      return data as Data
    }

    enum Backend: CaseIterable, Sendable {
      case chat, responses, gemini, anthropic
    }

    @Test("OS 27.2 sends original PDF bytes in protocol-specific content blocks", arguments: Backend.allCases)
    func wireFormat(_ backend: Backend) async throws {
      guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let data = try document()
      let pdf = PDF(.init(contentType: .pdf, content: data))
      let options = PDFAttachmentOptions(maxTotalBytes: data.count)
      let snapshots = Mutex<[OutboundRequestSnapshot]>([])
      let observer: OutboundRequestObserver = { value in snapshots.withLock { $0.append(value) } }
      let url = URL(string: "https://example.org")!
      let session: LanguageModelSession
      switch backend {
      case .chat:
        let model = OpenAIChatCompletionsModel(
          baseURL: url, modelID: "test", authentication: .none,
          options: .init(pdfAttachments: options),
          transport: StubHTTPTransport([try .sseFixture(named: "openai-chat-basic-stream.sse")]),
          outboundRequestObserver: observer,
        )
        #expect(try await model.supportsDataAttachmentType(.pdf))
        session = LanguageModelSession(model: model)
      case .responses:
        let model = OpenAIResponsesModel(
          baseURL: url, modelID: "test", authentication: .none,
          options: .init(pdfAttachments: options),
          transport: StubHTTPTransport([try .sseFixture(named: "openai-responses-basic-stream.sse")]),
          outboundRequestObserver: observer,
        )
        #expect(try await model.supportsDataAttachmentType(.pdf))
        session = LanguageModelSession(model: model)
      case .gemini:
        let model = GeminiInteractionsModel(
          modelID: "test", authentication: .none, options: .init(pdfAttachments: options),
          transport: StubHTTPTransport([try .sseFixture(named: "gemini-text-streaming.sse")]),
          outboundRequestObserver: observer,
        )
        #expect(try await model.supportsDataAttachmentType(.pdf))
        session = LanguageModelSession(model: model)
      case .anthropic:
        let model = AnthropicMessagesModel(
          modelID: "test", authentication: .none, options: .init(pdfAttachments: options),
          transport: StubHTTPTransport([
            .json(body: #"{"content":[{"type":"text","text":"ok"}],"stop_reason":"end_turn"}"#)
          ]),
          outboundRequestObserver: observer,
        )
        #expect(try await model.supportsDataAttachmentType(.pdf))
        session = LanguageModelSession(model: model)
      }
      _ = try await session.respond(
        to: Prompt {
          "Read"
          Attachment(pdf).label("Receipt")
          "Summarize"
        })
      let snapshot = try #require(snapshots.withLock { $0.first })
      #expect(snapshot.hasPDFAttachments && !snapshot.hasImageAttachments)
      let body = try JSONObject.parse(#require(snapshot.bodyData))
      let items = body["input"] ?? body["messages"]
      let parts = try #require(items?[0]?["content"]?.arrayValue)
      try #require(parts.count == 4)
      #expect(parts[0]["text"] == "Read" && parts[1]["text"] == "Receipt" && parts[3]["text"] == "Summarize")
      let part = parts[2]
      let base64: String
      switch backend {
      case .chat, .responses:
        #expect(part["type"] == (backend == .chat ? "file" : "input_file"))
        let file = backend == .chat ? part["file"] : part
        #expect(file?["filename"] == "document.pdf")
        let uri = try #require(file?["file_data"]?.stringValue)
        let prefix = "data:application/pdf;base64,"
        #expect(uri.hasPrefix(prefix))
        base64 = String(uri.dropFirst(prefix.count))
      case .gemini:
        #expect(part["type"] == "document" && part["mime_type"] == "application/pdf")
        base64 = try #require(part["data"]?.stringValue)
      case .anthropic:
        #expect(part["type"] == "document" && part["source"]?["type"] == "base64")
        #expect(part["source"]?["media_type"] == "application/pdf")
        base64 = try #require(part["source"]?["data"]?.stringValue)
      }
      #expect(Data(base64Encoded: base64) == data)
    }

    @Test("PDF-only prompts stay multimodal; retained PDFs and new images set independent flags")
    func mixedAttachments() async throws {
      guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let pdf = PDF(.init(contentType: .pdf, content: try document()))
      let snapshots = Mutex<[OutboundRequestSnapshot]>([])
      let reply = try StubHTTPResponse.sseFixture(named: "openai-chat-basic-stream.sse")
      let model = OpenAIChatCompletionsModel(
        baseURL: URL(string: "https://example.org")!, modelID: "test",
        authentication: .none, options: .init(pdfAttachments: .init()), transport: StubHTTPTransport([reply, reply]),
        outboundRequestObserver: { snapshot in snapshots.withLock { $0.append(snapshot) } },
      )
      let session = LanguageModelSession(model: model)
      _ = try await session.respond(to: Prompt { Attachment(pdf) })
      let context = try #require(
        CGContext(
          data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ))
      let image = try #require(context.makeImage())
      _ = try await session.respond(to: Prompt { Attachment(image) })
      let requests = snapshots.withLock { $0 }
      try #require(requests.count == 2)
      #expect(requests.map(\.hasPDFAttachments) == [true, true])
      #expect(requests.map(\.hasImageAttachments) == [false, true])
      let body = try JSONObject.parse(#require(requests[0].bodyData))
      #expect(body["messages"]?[0]?["content"]?[0]?["type"] == "file")
    }

    @Test("PDF policy rejects disabled, invalid, non-vision, tool and over-budget input before dispatch")
    func rejectedAttachments() async throws {
      guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else { return }
      let data = try document()
      let transport = StubHTTPTransport([])
      func segment(_ bytes: Data) -> Transcript.Segment {
        .attachment(.init(content: .data(.init(contentType: .pdf, content: bytes))))
      }
      func reject(_ entries: [Transcript.Entry], options: PDFAttachmentOptions? = .init(), vision: Bool = true)
        async throws
      {
        let model = AnthropicMessagesModel(
          modelID: "test", authentication: .none, options: .init(pdfAttachments: options),
          capabilities: LanguageModelCapabilities(vision ? [.vision] : []), transport: transport,
        )
        #expect(try await model.supportsDataAttachmentType(.pdf) == (vision && (options?.maxTotalBytes ?? 0) > 0))
        do {
          _ = try await LanguageModelSession(model: model, transcript: Transcript(entries: entries)).respond(
            to: "inspect")
          Issue.record("Expected a PDF policy failure")
        } catch LanguageModelError.unsupportedTranscriptContent {}
      }
      let prompt = Transcript.Entry.prompt(.init(segments: [segment(data)]))
      try await reject([prompt], options: nil)
      try await reject([prompt], vision: false)
      try await reject([prompt], options: .init(maxTotalBytes: 0))
      try await reject([prompt, prompt], options: .init(maxTotalBytes: 2 * data.count - 1))
      for invalid in [Data(), Data("not a document".utf8)] {
        try await reject([.prompt(.init(segments: [segment(invalid)]))])
      }
      try await reject([
        .toolCalls(.init([.init(id: "t", toolName: "lookup", arguments: try GeneratedContent(json: "{}"))])),
        .toolOutput(.init(id: "t", toolName: "lookup", segments: [segment(data)])),
      ])
      #expect(transport.recordedRequests.isEmpty)
    }
  #endif
}
