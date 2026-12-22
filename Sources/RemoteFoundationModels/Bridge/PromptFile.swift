public import Foundation
public import FoundationModels
public import UniformTypeIdentifiers

/// In-memory file content for a data attachment in a user prompt.
///
/// `Attachment(data:contentType:)` and `Attachment(fileURL:)` create this value for you.
/// The model checks the type and ``AttachmentPolicy`` before sending the file.
@available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
public struct PromptFile: DataAttachmentRepresentable {
  /// The file as represented in the session transcript.
  public let transcriptRepresentation: Transcript.DataAttachment

  /// Restores a file from the transcript, preserving its metadata.
  public init(_ attachment: Transcript.DataAttachment) {
    self.transcriptRepresentation = attachment
  }
}

@available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
extension Attachment where Content == PromptFile {
  /// Creates a data attachment from raw bytes and their declared content type.
  public init(data: Data, contentType: UTType) {
    let attachment = Transcript.DataAttachment(contentType: contentType, content: data)
    self.init(PromptFile(attachment))
  }

  /// Reads a local file synchronously and infers its content type from the file's resource values.
  ///
  /// The attachment retains the bytes, not the URL or filename. For large files, read off the
  /// main actor; the model's byte budget applies when sending, not when reading the file.
  public init(fileURL: URL) throws {
    let host = fileURL.host(percentEncoded: false) ?? ""
    guard fileURL.isFileURL, host.isEmpty || host.lowercased() == "localhost",
      let readURL = EndpointURLResolver.credentialFreeComponents(fileURL)?.url
    else {
      throw CocoaError(.fileReadUnsupportedScheme)
    }
    // Keep the original security scope, but don't expose URL credentials in Foundation read errors.
    let scoped = fileURL.startAccessingSecurityScopedResource()
    defer {
      if scoped { fileURL.stopAccessingSecurityScopedResource() }
    }

    let values = try readURL.resourceValues(forKeys: [.isRegularFileKey, .contentTypeKey])
    guard values.isRegularFile == true, let type = values.contentType, !type.isDynamic, type != .data else {
      throw CocoaError(
        .fileReadUnknown,
        userInfo: [NSLocalizedDescriptionKey: "Expected a regular file with a known content type."],
      )
    }
    self.init(data: try Data(contentsOf: readURL), contentType: type)
  }
}
