// FoundationModels 2.1.14 ships with Xcode 27.2, the first SDK with DataAttachmentRepresentable.
#if canImport(FoundationModels, _version: 2.1.14)
  public import Foundation
  public import FoundationModels
  public import UniformTypeIdentifiers

  /// In-memory file content for a data attachment in a prompt or tool result.
  ///
  /// `Attachment(data:contentType:)` and `Attachment(fileURL:)` create this value for you.
  /// The adapter checks ``ModelSupport`` and the message role before sending the file.
  @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
  public struct PromptFile: DataAttachmentRepresentable {
    /// The file as represented in the session transcript.
    public let transcriptRepresentation: Transcript.DataAttachment

    /// Restores a file from the transcript, preserving its metadata.
    public init(_ attachment: Transcript.DataAttachment) {
      self.transcriptRepresentation = attachment
    }
  }

  @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
  extension Attachment where Content == PromptFile {
    /// Creates a data attachment from raw bytes and their declared content type.
    public init(data: Data, contentType: UTType) {
      let attachment = Transcript.DataAttachment(contentType: contentType, content: data)
      self.init(PromptFile(attachment))
    }

    /// Creates an image attachment from a previously generated image, stripping internal replay metadata.
    public init(_ image: GeneratedImage) {
      let attachment = Transcript.DataAttachment(contentType: image.contentType, content: image.data)
      self.init(PromptFile(attachment))
    }

    /// Creates an audio attachment from a previously generated audio entry, stripping internal replay
    /// metadata and preserving PCM layout (`sampleRate`, `channels`, `bitsPerSample`) for uncontainerized PCM.
    public init(_ audio: GeneratedAudio) {
      var meta = JSONObject()
      if audio.contentType == .remoteLinearPCM {
        if let sampleRate = audio.sampleRate { meta["sampleRate"] = .integer(Int64(sampleRate)) }
        if let channels = audio.channels { meta["channels"] = .integer(Int64(channels)) }
        if let bitsPerSample = audio.bitsPerSample { meta["bitsPerSample"] = .integer(Int64(bitsPerSample)) }
      }
      let attachment = Transcript.DataAttachment(
        contentType: audio.contentType,
        content: audio.data,
        metadata: DataEntryMetadataCodec.generatedContent(from: meta),
      )
      self.init(PromptFile(attachment))
    }

    /// Creates an uncontainerized mono 16-bit little-endian linear PCM audio attachment with its sample rate.
    public init(linearPCMData: Data, sampleRate: Int) {
      let metadata = DataEntryMetadataCodec.generatedContent(from: ["sampleRate": .integer(Int64(sampleRate))])
      let attachment = Transcript.DataAttachment(
        contentType: .remoteLinearPCM,
        content: linearPCMData,
        metadata: metadata,
      )
      self.init(PromptFile(attachment))
    }

    /// Reads a local file synchronously and infers its content type from the file's resource values.
    ///
    /// The attachment retains the bytes, not the URL or filename. Check your app's size
    /// limits before reading, and read large files off the main actor.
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
#endif
