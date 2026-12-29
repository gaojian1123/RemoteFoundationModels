import Foundation
public import FoundationModels
import RemoteFoundationModelsCore

extension OpenAIChatCompletionsModel {
  /// Native audio output configuration for OpenAI Chat Completions (`modalities: ["text", "audio"]`).
  public struct AudioOutput: Sendable, Hashable, Codable {
    /// Wire audio format requested in `audio.format`.
    public enum Format: String, Sendable, Hashable, Codable, CaseIterable {
      /// RIFF WAVE container (`"wav"`).
      case wav
      /// MPEG Layer-3 (`"mp3"`).
      case mp3
      /// Free Lossless Audio Codec (`"flac"`).
      case flac
      /// Opus in Ogg container (`"opus"`).
      case opus
      /// Advanced Audio Coding (`"aac"`).
      case aac
      /// Uncontainerized signed 16-bit little-endian linear PCM (`"pcm16"`).
      case pcm16

      var outputFormat: ModelSupport.AudioOutputFormat {
        switch self {
        case .wav: .wav
        case .mp3: .mp3
        case .flac: .flac
        case .opus: .opus
        case .aac: .aac
        case .pcm16: .linearPCM
        }
      }
    }

    /// Voice name requested from the endpoint (for example `"alloy"`).
    public var voice: String
    /// Encoded or raw PCM output format (default `.wav`).
    public var format: Format

    /// Creates a Chat Completions native audio output configuration.
    public init(voice: String, format: Format = .wav) {
      self.voice = voice
      self.format = format
    }
  }

  /// Controls how historical assistant audio from Chat Completions is replayed on later turns.
  public enum AudioReplay: String, Sendable, Hashable, Codable {
    /// Always replay only the spoken transcript text (completely stateless; default).
    case transcriptOnly
    /// Replay same-origin `{"role":"assistant","audio":{"id":...}}` while unexpired, falling back to
    /// transcript text once expired or across origins.
    case serverIDWhenUnexpired

    /// Stateless transcript-only audio replay (`.transcriptOnly`).
    public static let `default`: AudioReplay = .transcriptOnly
  }

  /// Chat Completions `web_search_options` configuration for search-capable models.
  public struct WebSearchOptions: Sendable, Hashable {
    /// Search context size hint.
    public enum SearchContextSize: String, Sendable, Hashable, Codable {
      /// Compact search context.
      case low
      /// Balanced search context.
      case medium
      /// Extensive search context.
      case high
    }

    /// Approximate user location hint nested under `user_location.approximate`.
    public struct UserLocation: Sendable, Hashable, Codable {
      /// City name.
      public var city: String?
      /// Two-letter ISO country code.
      public var country: String?
      /// Region or state name.
      public var region: String?
      /// IANA timezone identifier.
      public var timezone: String?

      /// Creates an approximate user location hint.
      public init(
        city: String? = nil,
        country: String? = nil,
        region: String? = nil,
        timezone: String? = nil,
      ) {
        self.city = city
        self.country = country
        self.region = region
        self.timezone = timezone
      }

      var wireObject: JSONObject {
        var approximate = JSONObject()
        if let city, !city.isEmpty { approximate["city"] = .string(city) }
        if let country, !country.isEmpty { approximate["country"] = .string(country) }
        if let region, !region.isEmpty { approximate["region"] = .string(region) }
        if let timezone, !timezone.isEmpty { approximate["timezone"] = .string(timezone) }
        return JSONObject([
          ("type", .string("approximate")),
          ("approximate", .object(approximate)),
        ])
      }
    }

    /// Optional search context size hint.
    public var searchContextSize: SearchContextSize?
    /// Optional approximate user location hint.
    public var userLocation: UserLocation?

    /// Creates a Chat Completions `web_search_options` value.
    public init(searchContextSize: SearchContextSize? = nil, userLocation: UserLocation? = nil) {
      self.searchContextSize = searchContextSize
      self.userLocation = userLocation
    }

    func encodeWire() -> JSONObject {
      var obj = JSONObject()
      if let searchContextSize { obj["search_context_size"] = .string(searchContextSize.rawValue) }
      if let userLocation { obj["user_location"] = .object(userLocation.wireObject) }
      return obj
    }
  }

  /// Per-turn policy overrides passed via `LanguageModelSession.respond(..., metadata:)` or
  /// `streamResponse(..., metadata:)` for ``OpenAIChatCompletionsModel``.
  public struct TurnControls: Sendable, Hashable, Codable {
    static let metadataKey = "rfm.openai.chat.turn_controls"
    static let invalidPayloadMessage = "Invalid OpenAI Chat Completions TurnControls metadata payload."

    /// Mode used inside `tool_choice: { type: "allowed_tools", ... }`.
    public enum AllowedToolsMode: String, Sendable, Hashable, Codable {
      /// Allow the model to call any listed function or answer directly.
      case auto
      /// Require the model to call at least one listed function.
      case required
    }

    /// Per-turn `tool_choice` override for local function tools in Chat Completions.
    public enum ToolChoice: Sendable, Hashable, Codable {
      /// Allow the model to call any enabled function or answer directly (`"auto"`).
      case auto
      /// Require at least one function call (`"required"`).
      case required
      /// Disallow function calls (wire `"none"`).
      case disallowed
      /// Force a specific enabled local function tool.
      case function(String)
      /// Restrict selection to an explicit subset of enabled local function tools.
      case allowedTools(mode: AllowedToolsMode, functions: [String])
    }

    /// Explicit per-turn function `tool_choice`, or `nil` to follow `GenerationOptions.toolCallingMode`.
    public var toolChoice: ToolChoice?
    /// Omit configured ``OpenAIChatCompletionsModel/Options/audio`` for this turn.
    public var disablesAudio: Bool
    /// Omit configured ``OpenAIChatCompletionsModel/Options/webSearch`` for this turn.
    public var disablesWebSearch: Bool

    /// Creates per-turn Chat Completions controls.
    public init(
      toolChoice: ToolChoice? = nil,
      disablesAudio: Bool = false,
      disablesWebSearch: Bool = false,
    ) {
      self.toolChoice = toolChoice
      self.disablesAudio = disablesAudio
      self.disablesWebSearch = disablesWebSearch
    }

    /// Metadata dictionary ready for `LanguageModelSession.respond(..., metadata:)`.
    public var requestMetadata: [String: any ConvertibleToGeneratedContent] {
      TurnControlsCoding.makeRequestMetadata(self, metadataKey: Self.metadataKey)
    }

    /// Inserts these controls into an existing request metadata dictionary.
    public func applying(to metadata: inout [String: any ConvertibleToGeneratedContent]) {
      TurnControlsCoding.applyMetadata(self, metadataKey: Self.metadataKey, to: &metadata)
    }

    static func decode(from metadata: [String: GeneratedContent]) throws -> Self? {
      try TurnControlsCoding.decodeMetadata(
        from: metadata,
        metadataKey: Self.metadataKey,
        invalidPayloadMessage: Self.invalidPayloadMessage,
      )
    }
  }
}
