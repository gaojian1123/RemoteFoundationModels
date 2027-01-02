package import Foundation
import UniformTypeIdentifiers

extension ModelSupport {
  /// An audio format the adapter can encode inline in prompts or tool results on OS 27.2+.
  @nonexhaustive
  public enum AudioInputFormat: String, Sendable, Hashable, Codable, CaseIterable {
    /// RIFF WAVE audio (`audio/wav`).
    case wav
    /// MPEG Layer-3 audio (`audio/mpeg`).
    case mp3
    /// MPEG-4 audio container (`audio/mp4` / `.m4a`).
    case m4a
    /// Advanced Audio Coding (`audio/aac`).
    case aac
    /// Free Lossless Audio Codec (`audio/flac`).
    case flac
    /// Ogg audio container (`audio/ogg`).
    case ogg
    /// Opus audio in Ogg container (`audio/opus`).
    case opus
    /// WebM audio container (`audio/webm`).
    case webm
    /// Audio Interchange File Format (`audio/aiff`).
    case aiff
    /// Uncontainerized signed 16-bit little-endian linear PCM (`audio/pcm`).
    case linearPCM = "pcm"

    /// Wire MIME type sent for inline audio attachments.
    package var mimeType: String {
      switch self {
      case .wav: "audio/wav"
      case .mp3: "audio/mpeg"
      case .m4a: "audio/mp4"
      case .aac: "audio/aac"
      case .flac: "audio/flac"
      case .ogg: "audio/ogg"
      case .opus: "audio/opus"
      case .webm: "audio/webm"
      case .aiff: "audio/aiff"
      case .linearPCM: "audio/pcm"
      }
    }

    /// Chat Completions `input_audio.format` identifier, or `nil` when Chat doesn't support this format.
    package var chatCompletionsFormat: String? {
      switch self {
      case .wav: "wav"
      case .mp3: "mp3"
      case .m4a, .aac, .flac, .ogg, .opus, .webm, .aiff, .linearPCM: nil
      }
    }

    /// Resolves `type` against the declared audio formats in `fileInputs`.
    static func resolve(_ type: UTType, declaredIn fileInputs: Set<FileInput>) -> Self? {
      for candidate in candidates(for: type) where fileInputs.contains(.audio(candidate)) {
        return candidate
      }
      return nil
    }

    private static func candidates(for type: UTType) -> [Self] {
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *), type == .remoteLinearPCM {
        return [.linearPCM]
      }
      if type.conforms(to: .wav) { return [.wav] }
      if type.conforms(to: .mp3) { return [.mp3] }
      if type.conforms(to: .mpeg4Audio) { return [.m4a] }
      if type.conforms(to: .aiff) { return [.aiff] }
      switch type.identifier {
      case "public.aac-audio":
        return [.aac]
      case "org.xiph.flac":
        return [.flac]
      case "org.xiph.ogg-audio":
        // Apple maps both `.ogg` and `.opus` filename extensions to `org.xiph.ogg-audio`.
        return [.ogg, .opus]
      case "org.webmproject.webm":
        return [.webm]
      default:
        break
      }
      if let mime = type.preferredMIMEType?.lowercased() {
        switch mime {
        case "audio/wav", "audio/x-wav", "audio/wave": return [.wav]
        case "audio/mpeg", "audio/mp3": return [.mp3]
        case "audio/mp4", "audio/m4a", "audio/x-m4a": return [.m4a]
        case "audio/aac", "audio/x-aac": return [.aac]
        case "audio/flac", "audio/x-flac": return [.flac]
        case "audio/ogg": return [.ogg, .opus]
        case "audio/opus": return [.opus, .ogg]
        case "audio/webm": return [.webm]
        case "audio/aiff", "audio/x-aiff": return [.aiff]
        case "audio/pcm", "audio/l16": return [.linearPCM]
        default: break
        }
      }
      return []
    }

    /// Lightweight container magic/alignment check without unpacking or transcoding the audio bytes.
    func hasValidHeader(_ data: Data) -> Bool {
      guard !data.isEmpty else { return false }
      let bytes = [UInt8](data.prefix(12))
      switch self {
      case .wav:
        return bytes.count >= 12
          && bytes[0...3] == [0x52, 0x49, 0x46, 0x46]
          && bytes[8...11] == [0x57, 0x41, 0x56, 0x45]
      case .flac:
        return bytes.count >= 4 && bytes[0...3] == [0x66, 0x4C, 0x61, 0x43]
      case .ogg, .opus:
        return bytes.count >= 4 && bytes[0...3] == [0x4F, 0x67, 0x67, 0x53]
      case .aiff:
        return bytes.count >= 12
          && bytes[0...3] == [0x46, 0x4F, 0x52, 0x4D]
          && (bytes[8...11] == [0x41, 0x49, 0x46, 0x46] || bytes[8...11] == [0x41, 0x49, 0x46, 0x43])
      case .webm:
        return bytes.count >= 4 && bytes[0...3] == [0x1A, 0x45, 0xDF, 0xA3]
      case .m4a:
        return bytes.count >= 8 && bytes[4...7] == [0x66, 0x74, 0x79, 0x70]
      case .mp3:
        if bytes.count >= 3 && bytes[0...2] == [0x49, 0x44, 0x33] { return true }
        return bytes.count >= 2 && bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0
      case .aac:
        if bytes.count >= 2 && bytes[0] == 0xFF && (bytes[1] & 0xF0) == 0xF0 { return true }
        // Accept MP4/ADIF-wrapped AAC streams as well.
        if bytes.count >= 4 && bytes[0...3] == [0x41, 0x44, 0x49, 0x46] { return true }
        return bytes.count >= 8 && bytes[4...7] == [0x66, 0x74, 0x79, 0x70]
      case .linearPCM:
        return data.count >= 2 && data.count.isMultiple(of: 2)
      }
    }
  }
}

extension ModelSupport.AudioOutputFormat {
  /// Check fixed container signatures without guessing the format of an untyped stream.
  package func hasCompatibleHeader(_ data: Data) -> Bool {
    switch self {
    case .wav: ModelSupport.AudioInputFormat.wav.hasValidHeader(data)
    case .opus: ModelSupport.AudioInputFormat.ogg.hasValidHeader(data)
    case .flac: ModelSupport.AudioInputFormat.flac.hasValidHeader(data)
    case .mp3 where ModelSupport.AudioInputFormat.m4a.hasValidHeader(data):
      // MP4-wrapped AAC is supported, but an MP4 container is not an MP3 stream.
      false
    case .mp3, .aac, .m4a:
      // MPEG audio has no single required prefix. Reject only identifiable foreign containers.
      ![ModelSupport.AudioInputFormat.wav, .ogg, .flac, .aiff, .webm].contains { $0.hasValidHeader(data) }
    case .linearPCM: true
    }
  }
}

/// An inline audio payload ready for dialect-specific wire serialization.
package struct InlineAudio: Sendable, Equatable {
  package let format: ModelSupport.AudioInputFormat
  package let data: Data
  package let sampleRate: Int?

  package init(format: ModelSupport.AudioInputFormat, data: Data, sampleRate: Int? = nil) {
    self.format = format
    self.data = data
    self.sampleRate = sampleRate
  }

  package var base64String: String {
    data.base64EncodedString()
  }

  package var dataURI: String {
    "data:\(format.mimeType);base64,\(base64String)"
  }
}

/// Linear-time O(N) incremental Base64 decoder for streaming audio deltas.
///
/// Decodes complete 4-byte Base64 groups as they arrive (flushing immediately on any padded group
/// so independently padded frames split across chunk boundaries never truncate) and pads any
/// trailing 2- or 3-byte unpadded carry on `finalize()`.
package struct Base64AudioBuffer: Sendable {
  private var decoded = Data()
  private var carry: [UInt8] = []

  package init() {}

  package mutating func append(_ chunk: String) {
    guard !chunk.isEmpty else { return }
    var batch = carry
    carry.removeAll(keepingCapacity: true)
    batch.reserveCapacity(batch.count + chunk.utf8.count)

    for byte in chunk.utf8 where Self.isBase64ASCII(byte) {
      batch.append(byte)
    }

    var start = 0
    var cursor = 0
    let completeEnd = (batch.count / 4) * 4
    while cursor < completeEnd {
      let groupEnd = cursor + 4
      let endsWithPadding = batch[groupEnd - 1] == 0x3D
      if endsWithPadding {
        if let bytes = Data(base64Encoded: Data(batch[start..<groupEnd])) {
          decoded.append(bytes)
        }
        start = groupEnd
      }
      cursor = groupEnd
    }
    if start < completeEnd, let bytes = Data(base64Encoded: Data(batch[start..<completeEnd])) {
      decoded.append(bytes)
    }
    if completeEnd < batch.count {
      carry.append(contentsOf: batch[completeEnd...])
    }
  }

  package func finalize() -> Data {
    guard !carry.isEmpty else { return decoded }
    var combined = decoded
    if carry.count == 2 || carry.count == 3 {
      var padded = carry
      padded.append(contentsOf: repeatElement(UInt8(0x3D), count: 4 - carry.count))
      if let tail = Data(base64Encoded: Data(padded)) {
        combined.append(tail)
      }
    }
    return combined
  }

  private static func isBase64ASCII(_ byte: UInt8) -> Bool {
    (byte >= 0x41 && byte <= 0x5A)
      || (byte >= 0x61 && byte <= 0x7A)
      || (byte >= 0x30 && byte <= 0x39)
      || byte == 0x2B
      || byte == 0x2F
      || byte == 0x3D
  }
}
