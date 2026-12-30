public import FoundationModels
package import UniformTypeIdentifiers

/// The caller's description of a remote model's features, file inputs, and data outputs.
///
/// Each adapter uses its protocol preset when you omit `support`, including for custom
/// endpoints. Passing a value replaces the entire preset. Model discovery never changes it.
public struct ModelSupport: Sendable, Hashable {
  /// How a non-image file is presented to the model on OS 27.2 or later.
  @nonexhaustive
  public enum FileInput: Sendable, Hashable {
    /// Decode a supported UTF-8 file into text parts.
    case utf8Text
    /// Send a document of the specified format inline, without modifying its contents.
    case document(DocumentFormat)
    /// Send an audio payload of the specified format inline, without transcoding its bytes.
    case audio(AudioInputFormat)
  }

  /// Image format a model may emit as a `Transcript.DataEntry` on OS 27.2 or later.
  @nonexhaustive
  public enum ImageOutputFormat: String, Sendable, Hashable, Codable, CaseIterable {
    /// Portable Network Graphics (`image/png`).
    case png
    /// JPEG image (`image/jpeg`).
    case jpeg
    /// WebP image (`image/webp`).
    case webp
    /// Graphics Interchange Format (`image/gif`).
    case gif
    /// Scalable Vector Graphics (`image/svg+xml`).
    case svg

    /// Canonical Apple `UTType` representing this image output format.
    package var utType: UTType {
      switch self {
      case .png: .png
      case .jpeg: .jpeg
      case .webp: .webP
      case .gif: .gif
      case .svg: .svg
      }
    }

    /// Resolves a provider format name or MIME type into a known image output format.
    package static func resolve(wireFormatOrMIME raw: String) -> Self? {
      let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let base = normalized.split(separator: ";", maxSplits: 1).first.map(String.init) ?? normalized
      switch base {
      case "png", "image/png": return .png
      case "jpeg", "jpg", "image/jpeg", "image/jpg": return .jpeg
      case "webp", "image/webp": return .webp
      case "gif", "image/gif": return .gif
      case "svg", "image/svg+xml": return .svg
      default: return nil
      }
    }

    /// Resolves a `UTType` into a known image output format.
    package static func resolve(_ type: UTType) -> Self? {
      if type.conforms(to: .png) { return .png }
      if type.conforms(to: .jpeg) { return .jpeg }
      if type.conforms(to: .webP) { return .webp }
      if type.conforms(to: .gif) { return .gif }
      if type.conforms(to: .svg) { return .svg }
      return nil
    }
  }

  /// Audio format a model may emit as a `Transcript.DataEntry` on OS 27.2 or later.
  @nonexhaustive
  public enum AudioOutputFormat: String, Sendable, Hashable, Codable, CaseIterable {
    /// RIFF WAVE audio (`audio/wav`).
    case wav
    /// MPEG Layer-3 audio (`audio/mpeg`).
    case mp3
    /// Free Lossless Audio Codec (`audio/flac`).
    case flac
    /// Opus audio in Ogg container (`audio/opus` / `org.xiph.ogg-audio`).
    case opus
    /// Advanced Audio Coding (`audio/aac`).
    case aac
    /// MPEG-4 audio container (`audio/mp4` / `.m4a`).
    case m4a
    /// Uncontainerized signed 16-bit little-endian linear PCM.
    case linearPCM = "pcm"

    /// Canonical `UTType` identifier representing this audio output format.
    package var utTypeIdentifier: String {
      switch self {
      case .wav: UTType.wav.identifier
      case .mp3: UTType.mp3.identifier
      case .flac: "org.xiph.flac"
      case .opus: "org.xiph.ogg-audio"
      case .aac: "public.aac-audio"
      case .m4a: UTType.mpeg4Audio.identifier
      case .linearPCM: "io.github.gaojian1123.remotefoundationmodels.linear-pcm"
      }
    }

    /// Resolves a provider format name or MIME type into a known audio output format.
    package static func resolve(wireFormatOrMIME raw: String) -> Self? {
      let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let base = normalized.split(separator: ";", maxSplits: 1).first.map(String.init) ?? normalized
      switch base {
      case "wav", "audio/wav", "audio/x-wav", "audio/wave": return .wav
      case "mp3", "mpeg", "audio/mpeg", "audio/mp3": return .mp3
      case "flac", "audio/flac", "audio/x-flac": return .flac
      case "opus", "ogg", "audio/opus", "audio/ogg": return .opus
      case "aac", "audio/aac", "audio/x-aac": return .aac
      case "m4a", "mp4", "audio/mp4", "audio/m4a", "audio/x-m4a": return .m4a
      case "pcm", "pcm16", "l16", "audio/pcm", "audio/l16": return .linearPCM
      default: return nil
      }
    }

    /// Resolves a `UTType` into a known audio output format.
    @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
    package static func resolve(_ type: UTType) -> Self? {
      if type == .remoteLinearPCM { return .linearPCM }
      if type.conforms(to: .wav) { return .wav }
      if type.conforms(to: .mp3) { return .mp3 }
      if type.conforms(to: .mpeg4Audio) { return .m4a }
      switch type.identifier {
      case "org.xiph.flac": return .flac
      case "org.xiph.ogg-audio": return .opus
      case "public.aac-audio": return .aac
      default: break
      }
      if let mime = type.preferredMIMEType {
        return resolve(wireFormatOrMIME: mime)
      }
      return nil
    }
  }

  /// A non-text model output delivered through `Transcript.DataEntry` on OS 27.2 or later.
  @nonexhaustive
  public enum DataOutput: Sendable, Hashable {
    /// Model-generated image bytes in the specified format.
    case image(ImageOutputFormat)
    /// Model-generated audio bytes in the specified format.
    case audio(AudioOutputFormat)
    /// Aggregated response citations (``ResponseCitations``).
    case citations
    /// Server-executed hosted tool activity and outputs (``HostedToolOutput``).
    case hostedToolOutputs

    /// Convenience set covering every ``ImageOutputFormat``.
    public static let allImages: Set<DataOutput> = Set(ImageOutputFormat.allCases.map(DataOutput.image))

    /// Convenience set covering every ``AudioOutputFormat``.
    public static let allAudio: Set<DataOutput> = Set(AudioOutputFormat.allCases.map(DataOutput.audio))
  }

  /// Features declared to `FoundationModels`, including `.vision` for all image inputs.
  public var capabilities: Set<LanguageModelCapabilities.Capability>

  /// Non-image file and audio inputs the model accepts.
  ///
  /// For example, `[.utf8Text, .document(.pdf), .audio(.wav)]` declares text files, PDFs, and WAV audio.
  /// All adapters can encode every ``DocumentFormat``; audio formats are checked against each dialect's
  /// wire grammar before sending. The server may reject a declared format.
  public var fileInputs: Set<FileInput>

  /// Data entry outputs the model accepts on OS 27.2 or later (`LanguageModel.supportsDataEntryType(_:)`).
  ///
  /// Declaring a data output does not authorize hosted tools or verify server support.
  public var dataOutputs: Set<DataOutput>

  /// Protocol-neutral support for vision, guided generation, reasoning, and tool calling
  /// without file inputs or data outputs.
  public static let `default` = ModelSupport()

  /// Describes model support without a protocol preset, with no file inputs or data outputs unless specified.
  public init(
    capabilities: Set<LanguageModelCapabilities.Capability> = [.vision, .guidedGeneration, .reasoning, .toolCalling],
    fileInputs: Set<FileInput> = [],
    dataOutputs: Set<DataOutput> = [],
  ) {
    self.capabilities = capabilities
    self.fileInputs = fileInputs
    self.dataOutputs = dataOutputs
  }

  package var declaredCapabilities: LanguageModelCapabilities {
    LanguageModelCapabilities(Array(capabilities))
  }

  package func require(_ capability: LanguageModelCapabilities.Capability, for feature: String) throws {
    guard capabilities.contains(capability) else {
      throw LanguageModelError.unsupportedCapability(
        .init(capability: capability, debugDescription: "The model doesn't declare support for \(feature).")
      )
    }
  }

  /// Reports whether this declared support permits emitting a `Transcript.DataEntry` of `type`.
  @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
  package func supportsDataEntryType(_ type: UTType) -> Bool {
    if type == .remoteResponseCitations {
      return dataOutputs.contains(.citations)
    }
    if type == .remoteHostedToolOutput {
      return dataOutputs.contains(.hostedToolOutputs)
    }
    if let imageFormat = ImageOutputFormat.resolve(type) {
      return dataOutputs.contains(.image(imageFormat))
    }
    if let audioFormat = AudioOutputFormat.resolve(type) {
      return dataOutputs.contains(.audio(audioFormat))
    }
    return false
  }
}
