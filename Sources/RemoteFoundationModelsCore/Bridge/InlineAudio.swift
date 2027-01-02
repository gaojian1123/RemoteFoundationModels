package import Foundation
import UniformTypeIdentifiers

/// A container signature can rule out a declaration, but it cannot identify the codec on its own.
private enum AudioHeader {
  case wave, ogg, flac, mp4, adif, aiff, webm, unknown

  init(_ data: Data) {
    let bytes = data.prefix(12)
    if bytes.starts(with: "RIFF".utf8), bytes.dropFirst(8).starts(with: "WAVE".utf8) {
      self = .wave
    } else if bytes.starts(with: "OggS".utf8) {
      self = .ogg
    } else if bytes.starts(with: "fLaC".utf8) {
      self = .flac
    } else if bytes.starts(with: "ADIF".utf8) {
      self = .adif
    } else if bytes.starts(with: "FORM".utf8),
      bytes.dropFirst(8).starts(with: "AIFF".utf8) || bytes.dropFirst(8).starts(with: "AIFC".utf8)
    {
      self = .aiff
    } else if bytes.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) {
      self = .webm
    } else if bytes.dropFirst(4).starts(with: "ftyp".utf8) {
      self = .mp4
    } else {
      self = .unknown
    }
  }

  func matches(_ format: ModelSupport.AudioInputFormat) -> Bool {
    switch self {
    case .wave: format == .wav
    case .ogg: format == .ogg || format == .opus
    case .flac: format == .flac
    case .mp4: format == .m4a || format == .aac
    case .adif: format == .aac
    case .aiff: format == .aiff
    case .webm: format == .webm
    case .unknown: false
    }
  }
}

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
      if self == .linearPCM { return data.count.isMultiple(of: 2) }
      let header = AudioHeader(data)
      if header != .unknown { return header.matches(self) }

      // ID3 and overlapping frame sync prefixes are input hints, not definitive container signatures.
      if self == .mp3, data.starts(with: "ID3".utf8) { return true }
      guard data.first == 0xFF, let second = data.dropFirst().first else { return false }
      return (self == .mp3 && second & 0xE0 == 0xE0) || (self == .aac && second & 0xF0 == 0xF0)
    }
  }
}

extension ModelSupport.AudioOutputFormat {
  /// Check fixed container signatures without guessing the format of an untyped stream.
  package func hasCompatibleHeader(_ data: Data) -> Bool {
    let format: ModelSupport.AudioInputFormat
    switch self {
    case .wav: format = .wav
    case .opus: format = .opus
    case .flac: format = .flac
    case .mp3: format = .mp3
    case .aac: format = .aac
    case .m4a: format = .m4a
    case .linearPCM: return true
    }
    let header = AudioHeader(data)
    if header == .unknown { return self == .mp3 || self == .aac || self == .m4a }
    return header.matches(format)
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
