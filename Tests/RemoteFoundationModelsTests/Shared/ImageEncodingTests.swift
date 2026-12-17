import Foundation
import FoundationModels
import Testing
import UniformTypeIdentifiers
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport

@Suite("ImageEncoding Public API")
struct ImageEncodingTests {
  @Test("ImageEncoding clamps invalid bounds across init, mutation, and Codable")
  func clampingAndCodableRoundTrip() throws {
    #expect(ImageEncoding.Format.jpeg().mimeType == "image/jpeg")
    #expect(ImageEncoding.Format.png.mimeType == "image/png")

    let unclampedHigh = ImageEncoding(format: .jpeg(quality: 5.0), maxLongEdge: 0)
    #expect(unclampedHigh == ImageEncoding(format: .jpeg(quality: 1.0), maxLongEdge: 1))

    let unclampedLow = ImageEncoding(format: .jpeg(quality: -0.5), maxLongEdge: -42)
    #expect(unclampedLow == ImageEncoding(format: .jpeg(quality: 0.0), maxLongEdge: 1))

    let negZero = ImageEncoding(format: .jpeg(quality: -0.0))
    if case .jpeg(let quality) = negZero.format {
      #expect(quality.bitPattern == (0.0).bitPattern)
    } else {
      Issue.record("Expected JPEG format")
    }

    for nonFinite in [Double.nan, .infinity, -.infinity] {
      #expect(ImageEncoding(format: .jpeg(quality: nonFinite)) == ImageEncoding(format: .jpeg(quality: 0.85)))
    }

    // Property mutation clamping via didSet.
    var mutable = ImageEncoding.default
    mutable.format = .jpeg(quality: 2.5)
    mutable.maxLongEdge = 0
    #expect(mutable.format == .jpeg(quality: 1.0))
    #expect(mutable.maxLongEdge == 1)

    mutable.format = .jpeg(quality: .nan)
    mutable.maxLongEdge = -10
    #expect(mutable.format == .jpeg(quality: 0.85))
    #expect(mutable.maxLongEdge == 1)

    mutable.format = .png
    mutable.maxLongEdge = nil
    #expect(mutable == ImageEncoding(format: .png, maxLongEdge: nil))

    let policies: [ImageEncoding] = [
      .default,
      .losslessPNG,
      ImageEncoding(format: .jpeg(quality: 0.72), maxLongEdge: 1024),
      ImageEncoding(format: .png, maxLongEdge: nil),
    ]
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    for policy in policies {
      let encoded = try encoder.encode(policy)
      let decoded = try decoder.decode(ImageEncoding.self, from: encoded)
      #expect(decoded == policy)
    }

    // Codable decoding sanitizes out-of-range quality and maxLongEdge.
    let rawHighJSON = Data(#"{"format":{"jpeg":{"quality":5.0}},"maxLongEdge":0}"#.utf8)
    let decodedHigh = try decoder.decode(ImageEncoding.self, from: rawHighJSON)
    #expect(decodedHigh == ImageEncoding(format: .jpeg(quality: 1.0), maxLongEdge: 1))

    let rawLowJSON = Data(#"{"format":{"jpeg":{"quality":-1.0}},"maxLongEdge":-9}"#.utf8)
    let decodedLow = try decoder.decode(ImageEncoding.self, from: rawLowJSON)
    #expect(decodedLow == ImageEncoding(format: .jpeg(quality: 0.0), maxLongEdge: 1))
  }

  @Test("ImageEncodingError provides descriptions and surfaces unreadable image attachments before network dispatch")
  func imageEncodingErrorDescriptionsAndSessionPropagation() async throws {
    let errors: Set<ImageEncodingError> = [
      .unreadableImageData,
      .contextCreationFailed,
      .encodingFailed(mimeType: "image/jpeg"),
    ]
    #expect(errors.count == 3)
    for error in errors {
      #expect(error.errorDescription?.isEmpty == false)
    }

    if #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) {
      let transport = StubHTTPTransport()
      let model = OpenAIResponsesModel(
        baseURL: OpenAIResponsesModel.defaultBaseURL,
        modelID: "gpt-5",
        authentication: .apiKey("sk-test"),
        transport: transport,
      )
      let session = LanguageModelSession(model: model)
      let badPrompt = Prompt {
        Attachment(TestDataAttachment(contentType: .jpeg, data: Data("not-an-image".utf8)))
      }
      await #expect(throws: ImageEncodingError.unreadableImageData) {
        _ = try await session.respond(to: badPrompt)
      }
      #expect(transport.recordedRequests.isEmpty)
    }
  }
}
