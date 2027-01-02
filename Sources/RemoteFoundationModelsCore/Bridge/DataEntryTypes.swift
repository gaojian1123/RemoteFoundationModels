public import Foundation
public import UniformTypeIdentifiers

#if canImport(FoundationModels, _version: 2.1.14)
  public import FoundationModels
#else
  package import FoundationModels
#endif

@available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
extension UTType {
  /// Uncontainerized signed 16-bit little-endian linear PCM audio payload.
  public static let remoteLinearPCM = UTType(
    exportedAs: "io.github.gaojian1123.remotefoundationmodels.linear-pcm",
    conformingTo: .audio,
  )

  /// Aggregated citations and annotations associated with a remote model response.
  public static let remoteResponseCitations = UTType(
    exportedAs: "io.github.gaojian1123.remotefoundationmodels.response-citations",
    conformingTo: .json,
  )

  /// Structured activity and output produced by a server-executed hosted tool.
  public static let remoteHostedToolOutput = UTType(
    exportedAs: "io.github.gaojian1123.remotefoundationmodels.hosted-tool-output",
    conformingTo: .json,
  )
}

/// Errors thrown when decoding a `Transcript.DataEntry` or converting generated media.
@available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
@nonexhaustive
public enum DataEntryDecodingError: Error, LocalizedError, CustomStringConvertible, Sendable, Hashable {
  /// The entry's `UTType` didn't match the expected type family.
  case unexpectedContentType(expected: String, actual: String)
  /// The entry's binary content or metadata couldn't be decoded.
  case invalidPayload(message: String)
  /// The audio content type can't be wrapped in a WAV container without transcoding.
  case unsupportedWAVConversion(contentType: String)

  /// Localized human-readable, content-free description of the decoding or conversion failure.
  public var errorDescription: String? { description }

  /// Content-free diagnostic summary of the decoding or conversion failure.
  public var description: String {
    switch self {
    case .unexpectedContentType:
      "Unexpected transcript data entry content type."
    case .invalidPayload:
      "Invalid transcript data entry payload."
    case .unsupportedWAVConversion:
      "Audio content type cannot be wrapped as WAV without transcoding."
    }
  }
}

/// Shared metadata serialization helper for dialect `TurnControls` types.
package enum TurnControlsCoding {
  package static func makeRequestMetadata<Controls: Encodable>(
    _ controls: Controls,
    metadataKey: String,
  ) -> [String: any ConvertibleToGeneratedContent] {
    var metadata: [String: any ConvertibleToGeneratedContent] = [:]
    applyMetadata(controls, metadataKey: metadataKey, to: &metadata)
    return metadata
  }

  package static func applyMetadata<Controls: Encodable>(
    _ controls: Controls,
    metadataKey: String,
    to metadata: inout [String: any ConvertibleToGeneratedContent],
  ) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let data = try? encoder.encode(controls),
      let json = String(data: data, encoding: .utf8)
    else { return }
    metadata[metadataKey] = json
  }

  package static func decodeMetadata<Controls: Decodable>(
    _ type: Controls.Type = Controls.self,
    from metadata: [String: GeneratedContent],
    metadataKey: String,
    invalidPayloadMessage: String,
  ) throws -> Controls? {
    guard let raw = metadata[metadataKey] else { return nil }
    let jsonString: String
    if let decodedString = try? raw.value(String.self) {
      jsonString = decodedString
    } else {
      jsonString = raw.jsonString
    }
    do {
      return try JSONDecoder().decode(Controls.self, from: Data(jsonString.utf8))
    } catch {
      throw RemoteModelError.invalidRequest(message: invalidPayloadMessage)
    }
  }

  package static func validateToolChoiceCompatibility(
    explicitMode: BridgedGenerationRequest.ToolCallingMode?,
    choiceMode: BridgedGenerationRequest.ToolCallingMode?,
  ) throws {
    guard let explicitMode, explicitMode != choiceMode else { return }
    throw RemoteModelError.invalidRequest(
      message: "TurnControls.toolChoice conflicts with GenerationOptions.toolCallingMode (.\(explicitMode.rawValue))."
    )
  }
}

/// Internal OS-27.0-available carrier for `Transcript.DataEntry` values across the bridge,
/// allowing the package to keep its OS 27.0 minimum deployment target.
package struct CapturedDataEntry: Sendable, Equatable {
  package let id: String
  /// `nil` for an explicitly unsupported wire format, so delivery fails with the attempt's HTTP status.
  package let contentTypeIdentifier: String?
  package let content: Data
  package let metadataJSON: String

  package init(
    id: String,
    contentTypeIdentifier: String?,
    content: Data,
    metadataJSON: String = "{}",
  ) {
    self.id = id
    self.contentTypeIdentifier = contentTypeIdentifier
    self.content = content
    self.metadataJSON = metadataJSON
  }

  #if canImport(FoundationModels, _version: 2.1.14)
    @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
    package init(_ entry: Transcript.DataEntry) {
      self.id = entry.id
      self.contentTypeIdentifier = entry.contentType.identifier
      self.content = entry.content
      self.metadataJSON = entry.metadata.jsonString
    }
  #endif

  @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
  package var resolvedContentType: UTType? {
    guard let contentTypeIdentifier else { return nil }
    switch contentTypeIdentifier {
    case UTType.remoteLinearPCM.identifier:
      return .remoteLinearPCM
    case UTType.remoteResponseCitations.identifier:
      return .remoteResponseCitations
    case UTType.remoteHostedToolOutput.identifier:
      return .remoteHostedToolOutput
    default:
      return UTType(contentTypeIdentifier)
    }
  }

  package var metadataObject: JSONObject? {
    try? JSONObject.parse(metadataJSON)
  }
}

/// A model-generated image delivered through `Transcript.DataEntry`.
///
/// Stores verbatim image bytes under a standard image `UTType` (`.png`, `.jpeg`, `.webP`, `.gif`,
/// or `.svg`) so consumers can decode `data` directly or inspect typed generation metadata.
@available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
public struct GeneratedImage: Sendable, Hashable {
  /// Where the image originated during the inference turn.
  @nonexhaustive
  public enum Source: String, Sendable, Hashable, Codable {
    /// Produced by an image-generation hosted tool (for example OpenAI Responses `image_generation`).
    case imageGeneration = "image_generation"
    /// Produced as a native model output modality (for example Gemini `model_output` image).
    case modelOutput = "model_output"
    /// Produced inline by a hosted code-execution tool.
    case codeExecution = "code_execution"
  }

  /// Stable identifier of the underlying transcript data entry.
  public var id: String
  /// Standard image `UTType` based on the declared format, not a guarantee that ``data`` can be displayed.
  public var contentType: UTType
  /// Verbatim encoded image bytes.
  public var data: Data
  /// Revised prompt reported by the remote image generator, if present.
  public var revisedPrompt: String?
  /// `true` for an intermediate progressive preview frame before the final image arrives.
  public var isPartial: Bool
  /// Zero-based index of a progressive preview frame, when ``isPartial`` is `true`.
  public var partialIndex: Int?
  /// Reported image dimensions string (for example `"1024x1024"`), if provided.
  public var size: String?
  /// Reported image quality tier, if provided.
  public var quality: String?
  /// Reported background setting (for example `"transparent"` or `"opaque"`), if provided.
  public var background: String?
  /// Reported generator action (for example `"generate"` or `"edit"`), if provided.
  public var action: String?
  /// Origin of the image within the turn, if known.
  public var source: Source?

  private var preservedInternalMetadata: JSONObject

  /// Creates a generated image value backed by verbatim encoded image bytes.
  public init(
    id: String = UUID().uuidString,
    contentType: UTType,
    data: Data,
    revisedPrompt: String? = nil,
    isPartial: Bool = false,
    partialIndex: Int? = nil,
    size: String? = nil,
    quality: String? = nil,
    background: String? = nil,
    action: String? = nil,
    source: Source? = nil,
  ) {
    self.id = id
    self.contentType = contentType
    self.data = data
    self.revisedPrompt = revisedPrompt
    self.isPartial = isPartial
    self.partialIndex = partialIndex
    self.size = size
    self.quality = quality
    self.background = background
    self.action = action
    self.source = source
    self.preservedInternalMetadata = JSONObject()
  }

  /// Compares public image fields, ignoring hidden internal replay metadata.
  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id
      && lhs.contentType == rhs.contentType
      && lhs.data == rhs.data
      && lhs.revisedPrompt == rhs.revisedPrompt
      && lhs.isPartial == rhs.isPartial
      && lhs.partialIndex == rhs.partialIndex
      && lhs.size == rhs.size
      && lhs.quality == rhs.quality
      && lhs.background == rhs.background
      && lhs.action == rhs.action
      && lhs.source == rhs.source
  }

  /// Hashes public image fields in constant time, ignoring hidden internal replay metadata.
  public func hash(into hasher: inout Hasher) {
    hasher.combine(id)
    hasher.combine(contentType)
    hasher.combine(data.count)
    hasher.combine(data.prefix(64))
    hasher.combine(revisedPrompt)
    hasher.combine(isPartial)
    hasher.combine(partialIndex)
    hasher.combine(size)
    hasher.combine(quality)
    hasher.combine(background)
    hasher.combine(action)
    hasher.combine(source)
  }
}

#if canImport(FoundationModels, _version: 2.1.14)
  @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
  extension GeneratedImage: DataEntryRepresentable {
    /// Rehydrates a generated image from a `Transcript.DataEntry`.
    public init(_ entry: Transcript.DataEntry) throws {
      guard entry.contentType.conforms(to: .image) else {
        throw DataEntryDecodingError.unexpectedContentType(
          expected: "public.image",
          actual: entry.contentType.identifier,
        )
      }
      guard !entry.content.isEmpty else {
        throw DataEntryDecodingError.invalidPayload(message: "Image data entry content is empty.")
      }
      let meta = (try? JSONObject.parse(entry.metadata.jsonString)) ?? JSONObject()
      self.id = entry.id
      self.contentType = entry.contentType
      self.data = entry.content
      self.revisedPrompt = meta["revisedPrompt"]?.stringValue
      self.isPartial = meta["isPartial"]?.boolValue ?? false
      self.partialIndex = meta["partialIndex"]?.intValue
      self.size = meta["size"]?.stringValue
      self.quality = meta["quality"]?.stringValue
      self.background = meta["background"]?.stringValue
      self.action = meta["action"]?.stringValue
      self.source = meta["source"]?.stringValue.flatMap(Source.init(rawValue:))
      self.preservedInternalMetadata = DataEntryMetadataCodec.extractInternalKeys(from: meta)
    }

    /// Transcript representation preserving verbatim image bytes and metadata.
    public var transcriptRepresentation: Transcript.DataEntry {
      var meta = preservedInternalMetadata
      if let revisedPrompt, !revisedPrompt.isEmpty { meta["revisedPrompt"] = .string(revisedPrompt) }
      if isPartial { meta["isPartial"] = .bool(true) }
      if let partialIndex { meta["partialIndex"] = .integer(Int64(partialIndex)) }
      if let size, !size.isEmpty { meta["size"] = .string(size) }
      if let quality, !quality.isEmpty { meta["quality"] = .string(quality) }
      if let background, !background.isEmpty { meta["background"] = .string(background) }
      if let action, !action.isEmpty { meta["action"] = .string(action) }
      if let source { meta["source"] = .string(source.rawValue) }
      return Transcript.DataEntry(
        id: id,
        contentType: contentType,
        content: data,
        metadata: DataEntryMetadataCodec.generatedContent(from: meta),
      )
    }
  }
#endif

/// A model-generated audio payload delivered through `Transcript.DataEntry`.
///
/// Stores verbatim audio bytes under a standard audio `UTType` (`.wav`, `.mp3`, FLAC, Ogg/Opus,
/// `.mpeg4Audio`, or `.aac`), or ``linearPCMContentType`` for uncontainerized linear PCM.
@available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
public struct GeneratedAudio: Sendable, Hashable {
  /// Dedicated `UTType` used for uncontainerized linear PCM audio entries.
  public static let linearPCMContentType: UTType = .remoteLinearPCM

  /// Stable identifier of the underlying transcript data entry.
  public var id: String
  /// Declared audio `UTType` or ``linearPCMContentType``, not a guarantee that ``data`` can be played.
  public var contentType: UTType
  /// Verbatim encoded or raw PCM audio bytes.
  public var data: Data
  /// Spoken transcript accompanying the audio, if reported by the remote model.
  public var transcript: String?
  /// Audio sample rate in Hz (for example `24000`), if reported.
  public var sampleRate: Int?
  /// Number of audio channels (for example `1` for mono), if reported.
  public var channels: Int?
  /// Sample bit depth (for example `16` for 16-bit signed LE PCM), if reported.
  public var bitsPerSample: Int?
  /// Provider-assigned server audio identifier (Chat Completions), if reported.
  public var audioID: String?
  /// Expiration timestamp for ``audioID``, if reported.
  public var expiresAt: Date?
  /// Voice identifier used for generation, if known.
  public var voice: String?

  private var preservedInternalMetadata: JSONObject

  /// Creates a generated audio value backed by verbatim audio bytes.
  public init(
    id: String = UUID().uuidString,
    contentType: UTType,
    data: Data,
    transcript: String? = nil,
    sampleRate: Int? = nil,
    channels: Int? = nil,
    bitsPerSample: Int? = nil,
    audioID: String? = nil,
    expiresAt: Date? = nil,
    voice: String? = nil,
  ) {
    self.id = id
    self.contentType = contentType
    self.data = data
    self.transcript = transcript
    self.sampleRate = sampleRate
    self.channels = channels
    self.bitsPerSample = bitsPerSample
    self.audioID = audioID
    self.expiresAt = expiresAt
    self.voice = voice
    self.preservedInternalMetadata = JSONObject()
  }

  /// Compares public audio fields, ignoring hidden internal replay metadata.
  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id
      && lhs.contentType == rhs.contentType
      && lhs.data == rhs.data
      && lhs.transcript == rhs.transcript
      && lhs.sampleRate == rhs.sampleRate
      && lhs.channels == rhs.channels
      && lhs.bitsPerSample == rhs.bitsPerSample
      && lhs.audioID == rhs.audioID
      && lhs.expiresAt == rhs.expiresAt
      && lhs.voice == rhs.voice
  }

  /// Hashes public audio fields in constant time, ignoring hidden internal replay metadata.
  public func hash(into hasher: inout Hasher) {
    hasher.combine(id)
    hasher.combine(contentType)
    hasher.combine(data.count)
    hasher.combine(data.prefix(64))
    hasher.combine(transcript)
    hasher.combine(sampleRate)
    hasher.combine(channels)
    hasher.combine(bitsPerSample)
    hasher.combine(audioID)
    hasher.combine(expiresAt)
    hasher.combine(voice)
  }

  /// Returns WAV-containerized bytes for playback without modifying ``data``.
  ///
  /// When ``contentType`` is `.wav`, returns ``data`` directly. When ``contentType`` is
  /// ``linearPCMContentType``, prepends a 44-byte RIFF/WAVE header using ``sampleRate``
  /// (defaulting to `24_000`), ``channels`` (defaulting to `1`), and ``bitsPerSample``
  /// (defaulting to `16`).
  public func wavData() throws -> Data {
    if contentType == .wav {
      return data
    }
    guard contentType == .remoteLinearPCM else {
      throw DataEntryDecodingError.unsupportedWAVConversion(contentType: contentType.identifier)
    }
    let rawRate = sampleRate ?? 24_000
    let rawChannels = channels ?? 1
    let rawBitDepth = bitsPerSample ?? 16
    guard rawRate > 0, let rate = UInt32(exactly: rawRate),
      rawChannels > 0, let channelCount = UInt16(exactly: rawChannels),
      rawBitDepth >= 8, rawBitDepth.isMultiple(of: 8), let bitDepth = UInt16(exactly: rawBitDepth)
    else {
      throw DataEntryDecodingError.invalidPayload(message: "Invalid PCM parameters for WAV header.")
    }
    let bytesPerSample = bitDepth / 8
    let blockAlignResult = channelCount.multipliedReportingOverflow(by: bytesPerSample)
    guard !blockAlignResult.overflow else {
      throw DataEntryDecodingError.invalidPayload(message: "PCM block alignment exceeds WAV limits.")
    }
    let blockAlign = blockAlignResult.partialValue
    guard data.count.isMultiple(of: Int(blockAlign)) else {
      throw DataEntryDecodingError.invalidPayload(message: "PCM audio length is not aligned to whole sample frames.")
    }
    let byteRateResult = rate.multipliedReportingOverflow(by: UInt32(blockAlign))
    guard !byteRateResult.overflow else {
      throw DataEntryDecodingError.invalidPayload(message: "PCM byte rate exceeds WAV limits.")
    }
    let byteRate = byteRateResult.partialValue
    guard let payloadSize = UInt32(exactly: data.count),
      let riffSize = payloadSize.addingReportingOverflow(36).overflow ? nil : payloadSize + 36
    else {
      throw DataEntryDecodingError.invalidPayload(message: "PCM audio exceeds WAV 32-bit size limit.")
    }

    var wav = Data(capacity: 44 + data.count)
    wav.append(contentsOf: "RIFF".utf8)
    wav.appendLittleEndian(riffSize)
    wav.append(contentsOf: "WAVE".utf8)
    wav.append(contentsOf: "fmt ".utf8)
    wav.appendLittleEndian(UInt32(16))
    wav.appendLittleEndian(UInt16(1))
    wav.appendLittleEndian(channelCount)
    wav.appendLittleEndian(rate)
    wav.appendLittleEndian(byteRate)
    wav.appendLittleEndian(blockAlign)
    wav.appendLittleEndian(bitDepth)
    wav.append(contentsOf: "data".utf8)
    wav.appendLittleEndian(payloadSize)
    wav.append(data)
    return wav
  }
}

#if canImport(FoundationModels, _version: 2.1.14)
  @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
  extension GeneratedAudio: DataEntryRepresentable {
    /// Rehydrates a generated audio payload from a `Transcript.DataEntry`.
    public init(_ entry: Transcript.DataEntry) throws {
      let mime = entry.contentType.preferredMIMEType?.lowercased()
      let isAudio =
        entry.contentType == .remoteLinearPCM
        || entry.contentType.conforms(to: .audio)
        || entry.contentType.identifier == "org.webmproject.webm"
        || (mime?.hasPrefix("audio/") == true)
      guard isAudio else {
        throw DataEntryDecodingError.unexpectedContentType(
          expected: "public.audio or \(UTType.remoteLinearPCM.identifier)",
          actual: entry.contentType.identifier,
        )
      }
      guard !entry.content.isEmpty else {
        throw DataEntryDecodingError.invalidPayload(message: "Audio data entry content is empty.")
      }
      let meta = (try? JSONObject.parse(entry.metadata.jsonString)) ?? JSONObject()
      self.id = entry.id
      self.contentType = entry.contentType
      self.data = entry.content
      self.transcript = meta["transcript"]?.stringValue
      self.sampleRate = meta["sampleRate"]?.intValue
      self.channels = meta["channels"]?.intValue
      self.bitsPerSample = meta["bitsPerSample"]?.intValue
      self.audioID = meta["audioID"]?.stringValue
      if let epoch = meta["expiresAt"]?.doubleValue, epoch.isFinite {
        self.expiresAt = Date(timeIntervalSince1970: epoch)
      } else {
        self.expiresAt = nil
      }
      self.voice = meta["voice"]?.stringValue
      self.preservedInternalMetadata = DataEntryMetadataCodec.extractInternalKeys(from: meta)
    }

    /// Transcript representation preserving verbatim audio bytes and metadata.
    public var transcriptRepresentation: Transcript.DataEntry {
      var meta = preservedInternalMetadata
      if let transcript, !transcript.isEmpty { meta["transcript"] = .string(transcript) }
      if let sampleRate { meta["sampleRate"] = .integer(Int64(sampleRate)) }
      if let channels { meta["channels"] = .integer(Int64(channels)) }
      if let bitsPerSample { meta["bitsPerSample"] = .integer(Int64(bitsPerSample)) }
      if let audioID, !audioID.isEmpty { meta["audioID"] = .string(audioID) }
      if let expiresAt {
        let epoch = expiresAt.timeIntervalSince1970
        if epoch.isFinite, let exactEpoch = Int64(exactly: epoch.rounded(.towardZero)) {
          meta["expiresAt"] = .integer(exactEpoch)
        }
      }
      if let voice, !voice.isEmpty { meta["voice"] = .string(voice) }
      return Transcript.DataEntry(
        id: id,
        contentType: contentType,
        content: data,
        metadata: DataEntryMetadataCodec.generatedContent(from: meta),
      )
    }
  }
#endif

/// Citations and annotations associated with a remote model response, aggregated into one
/// `Transcript.DataEntry`.
@available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
public struct ResponseCitations: Sendable, Hashable {
  /// Dedicated `UTType` identifying serialized ``ResponseCitations`` entries.
  public static let contentType: UTType = .remoteResponseCitations

  /// A single citation or source annotation anchored to a response text span or offset.
  public struct Citation: Sendable, Hashable, Codable {
    /// Source category carried by a citation.
    @nonexhaustive
    public enum Kind: Sendable, Hashable, Codable {
      /// A web URL citation.
      case url(url: String, title: String? = nil, imageURL: String? = nil)
      /// A file citation referencing a provider file identifier.
      case file(fileID: String, filename: String? = nil)
      /// A citation referencing a file inside a hosted container (for example OpenAI `code_interpreter` or `shell`).
      case containerFile(containerID: String, fileID: String, filename: String? = nil)
      /// A geographic place citation (for example Google Maps grounding).
      case place(title: String? = nil, url: String? = nil, placeID: String? = nil)
      /// A generated or referenced file path citation.
      case filePath(fileID: String)
    }

    /// Citation target and metadata.
    public var kind: Kind
    /// Lossless inclusive UTF-8 byte offset into the associated response text, if present.
    public var utf8StartIndex: Int?
    /// Lossless exclusive UTF-8 byte offset into the associated response text, if present.
    public var utf8EndIndex: Int?

    /// Creates a citation with optional normalized UTF-8 byte offsets.
    public init(kind: Kind, utf8StartIndex: Int? = nil, utf8EndIndex: Int? = nil) {
      self.kind = kind
      self.utf8StartIndex = utf8StartIndex
      self.utf8EndIndex = utf8EndIndex
    }

    /// Normalized UTF-8 byte range when both ``utf8StartIndex`` and ``utf8EndIndex`` are valid.
    public var utf8Range: Range<Int>? {
      guard let start = utf8StartIndex, let end = utf8EndIndex, start >= 0, start <= end else {
        return nil
      }
      return start..<end
    }

    /// Resolves ``utf8Range`` to a safe `Range<String.Index>` in `text`, returning `nil` if out of
    /// bounds or misaligned with scalar boundaries.
    public func range(in text: String) -> Range<String.Index>? {
      guard let byteRange = utf8Range else { return nil }
      let utf8 = text.utf8
      guard byteRange.upperBound <= utf8.count else { return nil }
      let start = utf8.index(utf8.startIndex, offsetBy: byteRange.lowerBound)
      let end = utf8.index(utf8.startIndex, offsetBy: byteRange.upperBound)
      guard let scalarStart = start.samePosition(in: text.unicodeScalars),
        let scalarEnd = end.samePosition(in: text.unicodeScalars)
      else {
        return nil
      }
      return scalarStart..<scalarEnd
    }

    /// Resolves ``utf8StartIndex`` to a safe `String.Index` in `text` for single-point citations.
    public func index(in text: String) -> String.Index? {
      guard let offset = utf8StartIndex, offset >= 0 else { return nil }
      let utf8 = text.utf8
      guard offset <= utf8.count else { return nil }
      let pos = utf8.index(utf8.startIndex, offsetBy: offset)
      return pos.samePosition(in: text.unicodeScalars)
    }
  }

  private struct Payload: Codable {
    var responseEntryID: String?
    var citations: [Citation]
  }

  /// Stable identifier of the underlying transcript data entry.
  public var id: String
  /// Identifier of the `.response` transcript entry these citations annotate, when available.
  public var responseEntryID: String?
  /// Ordered citations collected for the response.
  public var citations: [Citation]

  /// Creates an aggregated citations entry.
  public init(
    id: String = UUID().uuidString,
    responseEntryID: String? = nil,
    citations: [Citation],
  ) {
    self.id = id
    self.responseEntryID = responseEntryID
    self.citations = citations
  }

  package var capturedDataEntry: CapturedDataEntry {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let payload = Payload(responseEntryID: responseEntryID, citations: citations)
    let encoded = (try? encoder.encode(payload)) ?? Data("{\"citations\":[]}".utf8)
    var meta = JSONObject()
    if let responseEntryID, !responseEntryID.isEmpty {
      meta["responseEntryID"] = .string(responseEntryID)
    }
    meta["count"] = .integer(Int64(citations.count))
    return CapturedDataEntry(
      id: id,
      contentTypeIdentifier: Self.contentType.identifier,
      content: encoded,
      metadataJSON: meta.encodedString(),
    )
  }
}

#if canImport(FoundationModels, _version: 2.1.14)
  @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
  extension ResponseCitations: DataEntryRepresentable {
    /// Rehydrates citations from a `Transcript.DataEntry`.
    public init(_ entry: Transcript.DataEntry) throws {
      guard entry.contentType == Self.contentType else {
        throw DataEntryDecodingError.unexpectedContentType(
          expected: Self.contentType.identifier,
          actual: entry.contentType.identifier,
        )
      }
      let payload: Payload
      do {
        payload = try JSONDecoder().decode(Payload.self, from: entry.content)
      } catch {
        throw DataEntryDecodingError.invalidPayload(message: "Failed to decode ResponseCitations JSON.")
      }
      self.id = entry.id
      self.responseEntryID = payload.responseEntryID
      self.citations = payload.citations
    }

    /// Transcript representation encoding citations as portable JSON.
    public var transcriptRepresentation: Transcript.DataEntry {
      let captured = capturedDataEntry
      let meta = (try? GeneratedContent(json: captured.metadataJSON)) ?? GeneratedContent(properties: [:])
      return Transcript.DataEntry(
        id: captured.id,
        contentType: Self.contentType,
        content: captured.content,
        metadata: meta,
      )
    }
  }
#endif

/// Shared internal helpers for `DataEntry` metadata separation and citation offset conversion.
package enum DataEntryMetadataCodec {
  package static func isInternalKey(_ key: String) -> Bool {
    key.hasPrefix("rfm.") || key.hasPrefix("gemini.")
  }

  package static func extractInternalKeys(from object: JSONObject) -> JSONObject {
    var result = JSONObject()
    for (key, value) in object where isInternalKey(key) {
      result[key] = value
    }
    return result
  }

  package static func generatedContent(from object: JSONObject) -> GeneratedContent {
    guard !object.isEmpty, let content = try? GeneratedContent(json: object.encodedString()) else {
      return GeneratedContent(properties: [:])
    }
    return content
  }

  /// Converts a Unicode scalar offset (used by OpenAI annotations) into a UTF-8 byte offset in `text`.
  package static func utf8Offset(fromUnicodeScalarOffset scalarOffset: Int, in text: String) -> Int? {
    guard scalarOffset >= 0 else { return nil }
    let scalars = text.unicodeScalars
    guard let scalarIndex = scalars.index(scalars.startIndex, offsetBy: scalarOffset, limitedBy: scalars.endIndex)
    else {
      return nil
    }
    return text.utf8.distance(from: text.utf8.startIndex, to: scalarIndex)
  }

  /// Validates a UTF-8 byte offset (used by Gemini annotations) against `text`.
  package static func validatedUTF8Offset(_ byteOffset: Int, in text: String) -> Int? {
    guard byteOffset >= 0, byteOffset <= text.utf8.count else { return nil }
    return byteOffset
  }
}

extension Data {
  /// Check only the last quartet for padding that Foundation would silently discard.
  package init?(base64Media bytes: some BidirectionalCollection<UInt8>) {
    guard !bytes.isEmpty, bytes.count.isMultiple(of: 4) else { return nil }
    self.init(base64Encoded: Data(bytes))
    if let padding = bytes.firstIndex(of: 0x3D) {
      let count = bytes[padding...].count
      guard count <= 2, suffix(3 - count).base64EncodedData().elementsEqual(bytes.suffix(4)) else { return nil }
    }
  }

  fileprivate mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
    var le = value.littleEndian
    Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
  }
}
