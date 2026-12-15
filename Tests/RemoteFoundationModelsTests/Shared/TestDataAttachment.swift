import Foundation
import FoundationModels
import Testing
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
#if canImport(FoundationModels, _version: 2.1.14)
  import UniformTypeIdentifiers
#endif

/// Verifies legacy JSON missing `pdfAttachments` or encoding `null` decodes as `nil`,
/// and that an explicit `PDFAttachmentOptions` value round-trips intact.
func assertLegacyPDFAttachmentsDecoding<Options: Codable & Equatable>(
  defaultOptions: Options,
  withPDFOptions: Options,
  extractPDF: (Options) -> PDFAttachmentOptions?,
  expectedRoundTripped: PDFAttachmentOptions,
  sourceLocation: SourceLocation = #_sourceLocation,
) throws {
  let encodedDefault = try JSONEncoder().encode(defaultOptions)
  var jsonObject = try JSONObject.parse(encodedDefault)
  jsonObject.removeValue(forKey: "pdfAttachments")
  let missingDecoded = try JSONDecoder().decode(Options.self, from: jsonObject.encodedData())
  #expect(extractPDF(missingDecoded) == nil, sourceLocation: sourceLocation)

  jsonObject["pdfAttachments"] = .null
  let nullDecoded = try JSONDecoder().decode(Options.self, from: jsonObject.encodedData())
  #expect(extractPDF(nullDecoded) == nil, sourceLocation: sourceLocation)

  let roundTripped = try JSONDecoder().decode(Options.self, from: try JSONEncoder().encode(withPDFOptions))
  #expect(extractPDF(roundTripped) == expectedRoundTripped, sourceLocation: sourceLocation)
}

#if canImport(FoundationModels, _version: 2.1.14)
  @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
  struct TestDataAttachment: DataAttachmentRepresentable {
    let contentType: UTType
    let data: Data

    init(contentType: UTType, data: Data) {
      self.contentType = contentType
      self.data = data
    }

    init(_ attachment: Transcript.DataAttachment) throws {
      self.contentType = attachment.contentType
      self.data = attachment.content
    }

    var transcriptRepresentation: Transcript.DataAttachment {
      Transcript.DataAttachment(contentType: contentType, content: data)
    }
  }

  /// Exercises the five mandatory PDF rejection cases (disabled, missing `.vision`, invalid header,
  /// multi-PDF over-limit, paired `.toolOutput`) against an adapter and asserts zero HTTP requests.
  @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
  func assertPDFRejectionsDispatchZeroRequests<Model: LanguageModel>(
    pdfA: Data,
    pdfB: Data,
    makeModel: (PDFAttachmentOptions?, LanguageModelCapabilities, any HTTPTransport) -> Model,
    sourceLocation: SourceLocation = #_sourceLocation,
  ) async throws {
    let rejectTransport = StubHTTPTransport()
    let defaultCaps = LanguageModelCapabilities([.vision, .guidedGeneration, .reasoning, .toolCalling])
    let noVisionCaps = LanguageModelCapabilities([.guidedGeneration, .toolCalling])
    let pdfPrompt = Prompt { Attachment(TestDataAttachment(contentType: .pdf, data: pdfA)) }

    let pairedToolTranscript = Transcript(entries: [
      .prompt(.init(segments: [.text(.init(content: "Fetch"))])),
      .toolCalls(
        .init([
          .init(id: "call_pdf_reject", toolName: "fetch_pdf", arguments: try GeneratedContent(json: #"{"id":"1"}"#))
        ])),
      .toolOutput(
        .init(
          id: "call_pdf_reject",
          toolName: "fetch_pdf",
          segments: [.attachment(.init(content: .data(.init(contentType: .pdf, content: pdfA))))],
        )),
    ])

    let rejectCases: [(Model, Transcript?, Prompt)] = [
      (makeModel(nil, defaultCaps, rejectTransport), nil, pdfPrompt),
      (makeModel(.default, noVisionCaps, rejectTransport), nil, pdfPrompt),
      (
        makeModel(.default, defaultCaps, rejectTransport),
        nil,
        Prompt { Attachment(TestDataAttachment(contentType: .pdf, data: Data("not-a-pdf".utf8))) },
      ),
      (
        makeModel(.init(maxTotalBytes: pdfA.count + pdfB.count - 1), defaultCaps, rejectTransport),
        nil,
        Prompt {
          Attachment(TestDataAttachment(contentType: .pdf, data: pdfA))
          Attachment(TestDataAttachment(contentType: .pdf, data: pdfB))
        },
      ),
      (makeModel(.default, defaultCaps, rejectTransport), pairedToolTranscript, Prompt("Continue")),
    ]

    for (modelCase, transcriptCase, promptCase) in rejectCases {
      let session =
        if let transcriptCase {
          LanguageModelSession(model: modelCase, transcript: transcriptCase)
        } else {
          LanguageModelSession(model: modelCase)
        }
      do {
        _ = try await session.respond(to: promptCase)
        Issue.record("Expected LanguageModelError.unsupportedTranscriptContent", sourceLocation: sourceLocation)
      } catch LanguageModelError.unsupportedTranscriptContent(let details) {
        #expect(details.unsupportedContent.count == 1, sourceLocation: sourceLocation)
      }
    }
    #expect(rejectTransport.recordedRequests.isEmpty, sourceLocation: sourceLocation)
  }
#endif
