import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

@Suite("GeminiInteractions Native Image Attachments")
struct GeminiInteractionsImageAttachmentTests {
  private func makeTestImage(width: Int, height: Int) throws -> CGImage {
    let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let ctx = try #require(
      CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
      ))
    ctx.setFillColor(red: 0.1, green: 0.5, blue: 0.8, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(ctx.makeImage())
  }

  @Test("Encodes Transcript.AttachmentSegment image as raw Base64 with label before image and configurable resolution")
  func encodesNativeImageAttachmentWithResolution() async throws {
    let transport = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
    ])

    let observedImageFlags = Mutex<[Bool]>([])
    let cg = try makeTestImage(width: 240, height: 120)

    // 1. Default resolution (.providerDefault) -> omit `resolution`
    let defaultModel = GeminiInteractionsModel(
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      options: GeminiInteractionsOptions(
        imageResolution: .providerDefault,
        imageEncoding: ImageEncoding(format: .jpeg(quality: 0.78), maxLongEdge: 120),
      ),
      transport: transport,
      outboundRequestObserver: { snapshot in
        observedImageFlags.withLock { $0.append(snapshot.hasImageAttachments) }
      },
    )
    let sessionDefault = LanguageModelSession(model: defaultModel)
    let prompt = Prompt {
      "Read the receipt total."
      Attachment(cg).label("Receipt front")
    }
    _ = try await sessionDefault.respond(to: prompt)

    // 2. Explicit resolution (.high) + cacheControl (.off)
    let highResModel = GeminiInteractionsModel(
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      options: GeminiInteractionsOptions(
        cacheControl: .off,
        thinkingLevel: .low,
        thinkingSummaries: .none,
        imageResolution: .high,
        imageEncoding: ImageEncoding(format: .jpeg(quality: 0.78), maxLongEdge: 120),
      ),
      transport: transport,
      outboundRequestObserver: { snapshot in
        observedImageFlags.withLock { $0.append(snapshot.hasImageAttachments) }
      },
    )
    let sessionHighRes = LanguageModelSession(model: highResModel)
    _ = try await sessionHighRes.respond(to: prompt)

    #expect(observedImageFlags.withLock { $0 } == [true, true])
    #expect(transport.recordedRequests.count == 2)

    let body1 = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    let content1 = try #require(body1["input"]?[0]?["content"]?.arrayValue)
    // Order: prompt text -> attachment label text -> image block
    #expect(content1.count == 3)
    #expect(content1[0]["type"] == .string("text"))
    #expect(content1[0]["text"] == .string("Read the receipt total."))
    #expect(content1[1]["type"] == .string("text"))
    #expect(content1[1]["text"] == .string("Receipt front"))

    let imageBlock1 = try #require(content1[2].objectValue)
    #expect(imageBlock1["type"] == .string("image"))
    #expect(imageBlock1["mime_type"] == .string("image/jpeg"))
    #expect(imageBlock1["resolution"] == nil)

    let base64 = try #require(imageBlock1["data"]?.stringValue)
    #expect(!base64.isEmpty)
    #expect(!base64.hasPrefix("data:"))
    let jpegData = try #require(Data(base64Encoded: base64))
    // JPEG SOI magic bytes 0xFF 0xD8
    #expect(jpegData.prefix(2) == Data([0xFF, 0xD8]))
    let source = try #require(CGImageSourceCreateWithData(jpegData as CFData, nil))
    let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    #expect((props[kCGImagePropertyPixelWidth] as? Int) == 120)
    #expect((props[kCGImagePropertyPixelHeight] as? Int) == 60)

    let body2 = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
    #expect(body2["cache_control"] == .string("off"))
    #expect(body2["generation_config"]?["thinking_level"] == .string("low"))
    #expect(body2["generation_config"]?["thinking_summaries"] == .string("none"))
    let content2 = try #require(body2["input"]?[0]?["content"]?.arrayValue)
    #expect(content2[2]["resolution"] == .string("high"))
  }

  @Test("Serializes lossless PNG image attachments with image/png mime_type")
  func encodesLosslessPNGAttachment() async throws {
    let transport = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole)
    ])
    let cg = try makeTestImage(width: 64, height: 32)
    let model = GeminiInteractionsModel(
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      options: GeminiInteractionsOptions(imageEncoding: .losslessPNG),
      transport: transport,
    )
    let session = LanguageModelSession(model: model)
    _ = try await session.respond(
      to: Prompt {
        "Inspect UI screenshot."
        Attachment(cg)
      })

    let body = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    let content = try #require(body["input"]?[0]?["content"]?.arrayValue)
    let imageBlock = try #require(content[1].objectValue)
    #expect(imageBlock["mime_type"] == .string("image/png"))
    let pngBase64 = try #require(imageBlock["data"]?.stringValue)
    let pngBytes = try #require(Data(base64Encoded: pngBase64))
    #expect(pngBytes.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
  }

  @Test("Trims attachment labels consistently and omits whitespace-only labels")
  func trimsWhitespaceAttachmentLabelsConsistently() async throws {
    let transport = StubHTTPTransport([
      try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole)
    ])
    let cg = try makeTestImage(width: 64, height: 64)
    let model = GeminiInteractionsModel(
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      transport: transport,
    )
    let session = LanguageModelSession(model: model)
    let prompt = Prompt {
      "Compare these receipts."
      Attachment(cg).label("   \n\t  ")
      Attachment(cg).label("  Receipt back  \n")
    }
    _ = try await session.respond(to: prompt)

    #expect(transport.recordedRequests.count == 1)
    let body = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
    let content = try #require(body["input"]?[0]?["content"]?.arrayValue)
    #expect(content.count == 4)
    #expect(content[0]["type"] == .string("text"))
    #expect(content[0]["text"] == .string("Compare these receipts."))
    #expect(content[1]["type"] == .string("image"))
    #expect(content[2]["type"] == .string("text"))
    #expect(content[2]["text"] == .string("Receipt back"))
    #expect(content[3]["type"] == .string("image"))
  }

  @Test("Rejects image attachments inside Transcript.Instructions with zero network calls")
  func rejectsImageInInstructions() async throws {
    let transport = StubHTTPTransport()
    let cg = try makeTestImage(width: 32, height: 32)
    let transcript = Transcript(entries: [
      .instructions(
        .init(
          segments: [
            .text(.init(content: "System")),
            .attachment(.init(content: .image(.init(cg)))),
          ],
          toolDefinitions: [],
        ))
    ])
    let model = GeminiInteractionsModel(
      modelID: "gemini-4-hydrogen",
      authentication: .apiKey("gm-key"),
      transport: transport,
    )
    let session = LanguageModelSession(model: model, transcript: transcript)

    do {
      _ = try await session.respond(to: Prompt("Hello"))
      Issue.record("Expected LanguageModelError.unsupportedTranscriptContent")
    } catch let error as LanguageModelError {
      if case .unsupportedTranscriptContent = error {
        // expected
      } else {
        Issue.record("Expected unsupportedTranscriptContent, got \(error)")
      }
    } catch {
      Issue.record("Expected LanguageModelError, got \(error)")
    }
    #expect(transport.recordedRequests.isEmpty)
  }

  #if canImport(FoundationModels, _version: 2.1.14)
    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    private struct PNGDataAttachment: DataAttachmentRepresentable {
      let data: Data

      init(data: Data) {
        self.data = data
      }

      init(_ attachment: Transcript.DataAttachment) throws {
        self.data = attachment.content
      }

      var transcriptRepresentation: Transcript.DataAttachment {
        Transcript.DataAttachment(contentType: .png, content: data)
      }
    }

    @Test("Supports OS 27.2 image DataAttachment encoding and reports supportsDataAttachmentType accurately")
    func supports27_2DataAttachment() async throws {
      guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
        return
      }

      let transport = StubHTTPTransport([
        try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole)
      ])
      let visionModel = GeminiInteractionsModel(
        modelID: "gemini-4-hydrogen",
        authentication: .apiKey("gm-key"),
        options: GeminiInteractionsOptions(imageResolution: .ultraHigh),
        transport: transport,
      )
      #expect(try await visionModel.supportsDataAttachmentType(.png) == true)
      #expect(try await visionModel.supportsDataAttachmentType(.jpeg) == true)
      #expect(try await visionModel.supportsDataAttachmentType(.pdf) == false)

      let textOnlyModel = GeminiInteractionsModel(
        modelID: "gemini-text-only",
        authentication: .apiKey("gm-key"),
        capabilities: LanguageModelCapabilities([.guidedGeneration, .reasoning]),
        transport: transport,
      )
      #expect(try await textOnlyModel.supportsDataAttachmentType(.png) == false)

      let cg = try makeTestImage(width: 64, height: 64)
      let pngData = NSMutableData()
      let dest = try #require(CGImageDestinationCreateWithData(pngData, UTType.png.identifier as CFString, 1, nil))
      CGImageDestinationAddImage(dest, cg, nil)
      #expect(CGImageDestinationFinalize(dest))

      let session = LanguageModelSession(model: visionModel)
      let prompt = Prompt {
        "Extract amount"
        Attachment(PNGDataAttachment(data: pngData as Data)).label("PNG invoice")
      }
      _ = try await session.respond(to: prompt)

      let body = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
      let content = try #require(body["input"]?[0]?["content"]?.arrayValue)
      #expect(content.count == 3)
      #expect(content[1]["text"] == .string("PNG invoice"))
      #expect(content[2]["type"] == .string("image"))
      #expect(content[2]["mime_type"] == .string("image/jpeg"))
      #expect(content[2]["resolution"] == .string("ultra_high"))
      let encodedB64 = try #require(content[2]["data"]?.stringValue)
      #expect(!encodedB64.hasPrefix("data:"))
    }

    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    private struct PDFDataAttachment: DataAttachmentRepresentable {
      let data: Data

      init(data: Data) {
        self.data = data
      }

      init(_ attachment: Transcript.DataAttachment) throws {
        self.data = attachment.content
      }

      var transcriptRepresentation: Transcript.DataAttachment {
        Transcript.DataAttachment(contentType: .pdf, content: data)
      }
    }

    @Test(
      "Encodes opt-in OS 27.2 PDF prompts as Gemini Interactions document blocks with raw Base64 and enforces rejections"
    )
    func supportsOptInPDFAttachments() async throws {
      guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
        return
      }

      let pdfA = Data("%PDF-1.7\ngemini-doc-A\n%%EOF".utf8)
      let pdfB = Data("%PDF-1.5\ngemini-doc-B".utf8)
      let transport = StubHTTPTransport([
        try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
        try StubHTTPResponse.sseFixture(named: "gemini-text-streaming.sse", chunking: .whole),
      ])
      let observed = Mutex<[OutboundRequestSnapshot]>([])
      let model = GeminiInteractionsModel(
        modelID: "gemini-2.5-flash",
        authentication: .apiKey("gm-key"),
        options: GeminiInteractionsOptions(
          imageResolution: .high,
          pdfAttachments: PDFAttachmentOptions(maxTotalBytes: pdfA.count + pdfB.count),
        ),
        transport: transport,
        outboundRequestObserver: { snap in
          observed.withLock { $0.append(snap) }
        },
      )
      #expect(try await model.supportsDataAttachmentType(.pdf) == true)

      let noVisionModel = GeminiInteractionsModel(
        modelID: "gemini-text-only",
        authentication: .apiKey("gm-key"),
        options: GeminiInteractionsOptions(pdfAttachments: .default),
        capabilities: LanguageModelCapabilities([.guidedGeneration]),
      )
      #expect(try await noVisionModel.supportsDataAttachmentType(.pdf) == false)

      let nonPositiveModel = GeminiInteractionsModel(
        modelID: "gemini-2.5-flash",
        authentication: .apiKey("gm-key"),
        options: GeminiInteractionsOptions(pdfAttachments: PDFAttachmentOptions(maxTotalBytes: 0)),
      )
      #expect(try await nonPositiveModel.supportsDataAttachmentType(.pdf) == false)

      // 1. PDF-only prompt emits document block with raw base64 and no resolution field.
      _ = try await LanguageModelSession(model: model).respond(
        to: Prompt {
          Attachment(PDFDataAttachment(data: pdfA))
        })

      // 2. Mixed prompt preserves text, label, PDF (without resolution), and image (with resolution).
      let cg = try makeTestImage(width: 48, height: 32)
      _ = try await LanguageModelSession(model: model).respond(
        to: Prompt {
          "Summarize documents."
          Attachment(PDFDataAttachment(data: pdfA)).label("Report A")
          Attachment(cg).label("Figure 1")
          Attachment(PDFDataAttachment(data: pdfB))
        })

      let snapshots = observed.withLock { $0 }
      #expect(snapshots.count == 2)
      #expect(snapshots[0].hasImageAttachments == false)
      #expect(snapshots[0].hasPDFAttachments == true)
      #expect(snapshots[1].hasImageAttachments == true)
      #expect(snapshots[1].hasPDFAttachments == true)

      let body1 = try JSONObject.parse(try #require(transport.recordedRequests[0].body))
      let content1 = try #require(body1["input"]?[0]?["content"]?.arrayValue)
      #expect(content1.count == 1)
      #expect(content1[0]["type"] == .string("document"))
      #expect(content1[0]["mime_type"] == .string("application/pdf"))
      #expect(content1[0]["resolution"] == nil)
      let rawB64 = try #require(content1[0]["data"]?.stringValue)
      #expect(!rawB64.hasPrefix("data:"))
      #expect(try #require(Data(base64Encoded: rawB64)) == pdfA)

      let body2 = try JSONObject.parse(try #require(transport.recordedRequests[1].body))
      let content2 = try #require(body2["input"]?[0]?["content"]?.arrayValue)
      #expect(content2.count == 6)
      #expect(content2[0] == .object(["type": .string("text"), "text": .string("Summarize documents.")]))
      #expect(content2[1] == .object(["type": .string("text"), "text": .string("Report A")]))
      #expect(content2[2]["type"] == .string("document"))
      #expect(content2[2]["resolution"] == nil)
      #expect(content2[3] == .object(["type": .string("text"), "text": .string("Figure 1")]))
      #expect(content2[4]["type"] == .string("image"))
      #expect(content2[4]["resolution"] == .string("high"))
      #expect(content2[5]["type"] == .string("document"))

      // 3. Rejections dispatch zero HTTP requests (disabled, non-vision, invalid header, over-limit, paired toolOutput).
      let rejectTransport = StubHTTPTransport()
      let disabledModel = GeminiInteractionsModel(
        modelID: "gemini-2.5-flash",
        authentication: .apiKey("gm-key"),
        transport: rejectTransport,
      )
      do {
        _ = try await LanguageModelSession(model: disabledModel).respond(
          to: Prompt { Attachment(PDFDataAttachment(data: pdfA)) })
        Issue.record("Expected unsupportedTranscriptContent when pdfAttachments is nil")
      } catch LanguageModelError.unsupportedTranscriptContent(let details) {
        #expect(details.unsupportedContent.count == 1)
      }

      let overLimitModel = GeminiInteractionsModel(
        modelID: "gemini-2.5-flash",
        authentication: .apiKey("gm-key"),
        options: GeminiInteractionsOptions(
          pdfAttachments: PDFAttachmentOptions(maxTotalBytes: pdfA.count + pdfB.count - 1)
        ),
        transport: rejectTransport,
      )
      do {
        _ = try await LanguageModelSession(model: overLimitModel).respond(
          to: Prompt {
            Attachment(PDFDataAttachment(data: pdfA))
            Attachment(PDFDataAttachment(data: pdfB))
          })
        Issue.record("Expected unsupportedTranscriptContent when aggregate PDF bytes exceed limit")
      } catch LanguageModelError.unsupportedTranscriptContent(let details) {
        #expect(details.unsupportedContent.count == 1)
      }

      let pairedToolTranscript = Transcript(entries: [
        .prompt(.init(segments: [.text(.init(content: "Fetch"))])),
        .toolCalls(
          .init([
            .init(id: "g_call_1", toolName: "fetch_pdf", arguments: try GeneratedContent(json: #"{"id":"1"}"#))
          ])),
        .toolOutput(
          .init(
            id: "g_call_1",
            toolName: "fetch_pdf",
            segments: [.attachment(.init(content: .data(.init(contentType: .pdf, content: pdfA))))],
          )),
      ])
      let enabledRejectModel = GeminiInteractionsModel(
        modelID: "gemini-2.5-flash",
        authentication: .apiKey("gm-key"),
        options: GeminiInteractionsOptions(pdfAttachments: .default),
        transport: rejectTransport,
      )
      do {
        _ = try await LanguageModelSession(model: enabledRejectModel, transcript: pairedToolTranscript).respond(
          to: Prompt("Summarize")
        )
        Issue.record("Expected unsupportedTranscriptContent for PDF in paired toolOutput")
      } catch LanguageModelError.unsupportedTranscriptContent(let details) {
        #expect(details.unsupportedContent.count == 1)
      }
      #expect(rejectTransport.recordedRequests.isEmpty)
    }
  #endif
}
