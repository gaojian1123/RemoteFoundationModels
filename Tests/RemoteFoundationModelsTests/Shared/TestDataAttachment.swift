import Foundation
import FoundationModels
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Testing
import UniformTypeIdentifiers

/// Verifies disabled, malformed, over-budget, and tool-output PDFs fail before dispatch.
@available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
func assertPDFRejectionsDispatchZeroRequests<Model: LanguageModel>(
  pdfA: Data,
  pdfB: Data,
  makeModel: (FileAttachmentOptions?, any HTTPTransport) throws -> Model,
  sourceLocation: SourceLocation = #_sourceLocation,
) async throws {
  let rejectTransport = StubHTTPTransport()
  let pdfPrompt = Prompt { Attachment(data: pdfA, contentType: .pdf) }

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

  let rejectCases: [(Model, Transcript?, Prompt)] = try [
    (makeModel(nil, rejectTransport), nil, pdfPrompt),
    (
      makeModel(.default, rejectTransport),
      nil,
      Prompt { Attachment(data: Data("not-a-pdf".utf8), contentType: .pdf) },
    ),
    (
      makeModel(.init(maxTotalBytes: pdfA.count + pdfB.count - 1), rejectTransport),
      nil,
      Prompt {
        Attachment(data: pdfA, contentType: .pdf)
        Attachment(data: pdfB, contentType: .pdf)
      },
    ),
    (makeModel(.default, rejectTransport), pairedToolTranscript, Prompt("Continue")),
  ]

  for (modelCase, transcriptCase, promptCase) in rejectCases {
    let session =
      if let transcriptCase {
        LanguageModelSession(model: modelCase, transcript: transcriptCase)
      } else {
        LanguageModelSession(model: modelCase)
      }
    do {
      try await session.respond(to: promptCase)
      Issue.record("Expected LanguageModelError.unsupportedTranscriptContent", sourceLocation: sourceLocation)
    } catch LanguageModelError.unsupportedTranscriptContent(let details) {
      #expect(details.unsupportedContent.count == 1, sourceLocation: sourceLocation)
    }
  }
  #expect(rejectTransport.recordedRequests.isEmpty, sourceLocation: sourceLocation)
}
