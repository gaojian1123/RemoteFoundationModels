#if canImport(FoundationModels, _version: 2.1.14)
  import Foundation
  import FoundationModels
  import UniformTypeIdentifiers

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
#endif
