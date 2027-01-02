import Foundation
public import FoundationModels
public import RemoteFoundationModelsCore

extension GeminiInteractionsModel {
  /// Identifier of a server-executed hosted tool category supported by Gemini Interactions.
  @nonexhaustive
  public enum HostedToolKind: String, Sendable, Hashable, Codable, CaseIterable {
    /// Hosted Google Search grounding (`google_search`).
    case googleSearch = "google_search"
    /// Hosted URL context fetching (`url_context`).
    case urlContext = "url_context"
    /// Hosted code execution sandbox (`code_execution`).
    case codeExecution = "code_execution"
    /// Hosted file-search store retrieval (`file_search`).
    case fileSearch = "file_search"
    /// Hosted Google Maps grounding (`google_maps`).
    case googleMaps = "google_maps"
  }

  /// A server-executed built-in tool authorized for a ``GeminiInteractionsModel``.
  ///
  /// Hosted tools are configured in ``GeminiInteractionsModel/hostedTools`` rather than
  /// `LanguageModelSession(tools:)`, keeping `Transcript.Instructions.toolDefinitions` reserved
  /// for local Swift `Tool` implementations.
  @nonexhaustive
  public enum HostedTool: Sendable, Hashable {
    /// Hosted Google Search grounding (`type: "google_search"`).
    public struct GoogleSearch: Sendable, Hashable {
      /// Search modalities enabled for Google Search grounding.
      public enum SearchType: String, Sendable, Hashable, Codable {
        /// Standard web search (`"web_search"`).
        case webSearch = "web_search"
        /// Web image search (`"image_search"`).
        case imageSearch = "image_search"
      }

      /// Optional search types filter (`search_types`), omitted for `nil` and sent as `[]` for an empty array.
      public var searchTypes: [SearchType]?

      /// Creates a Google Search hosted tool configuration.
      public init(searchTypes: [SearchType]? = nil) {
        self.searchTypes = searchTypes
      }

      func encodeWire() -> JSONObject {
        var obj = JSONObject([("type", .string("google_search"))])
        if let searchTypes {
          obj["search_types"] = .array(searchTypes.map { .string($0.rawValue) })
        }
        return obj
      }
    }

    /// Hosted Gemini file-search retrieval (`type: "file_search"`).
    public struct FileSearch: Sendable, Hashable {
      /// Resource names of Gemini file search stores (`fileSearchStores/...`).
      public var fileSearchStoreNames: [String]
      /// Maximum number of passages to retrieve (`top_k`).
      public var topK: Int?
      /// Optional metadata filter expression (`metadata_filter`).
      public var metadataFilter: String?

      /// Creates a Gemini `file_search` hosted tool configuration.
      public init(
        fileSearchStoreNames: [String],
        topK: Int? = nil,
        metadataFilter: String? = nil,
      ) {
        self.fileSearchStoreNames = fileSearchStoreNames
        self.topK = topK
        self.metadataFilter = metadataFilter
      }

      func validate() throws {
        guard !fileSearchStoreNames.isEmpty,
          fileSearchStoreNames.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else {
          throw RemoteModelError.invalidConfiguration(
            message: "Gemini FileSearch requires at least one non-empty fileSearchStoreName."
          )
        }
        if let topK, topK < 1 {
          throw RemoteModelError.invalidConfiguration(
            message: "Gemini FileSearch topK must be at least 1."
          )
        }
      }

      func encodeWire() -> JSONObject {
        var obj = JSONObject([
          ("type", .string("file_search")),
          ("file_search_store_names", .array(fileSearchStoreNames.map(JSONValue.string))),
        ])
        if let topK { obj["top_k"] = .integer(Int64(topK)) }
        if let metadataFilter {
          obj["metadata_filter"] = .string(metadataFilter)
        }
        return obj
      }
    }

    /// Hosted Google Maps grounding (`type: "google_maps"`).
    public struct GoogleMaps: Sendable, Hashable {
      /// Request Maps widget tokens in grounding results (`enable_widget`).
      public var enableWidget: Bool?
      /// Optional latitude in degrees, from -90 through 90.
      public var latitude: Double?
      /// Optional longitude in degrees, from -180 through 180.
      public var longitude: Double?

      /// Creates a Google Maps hosted tool configuration.
      public init(enableWidget: Bool? = nil, latitude: Double? = nil, longitude: Double? = nil) {
        self.enableWidget = enableWidget
        self.latitude = latitude
        self.longitude = longitude
      }

      func validate() throws {
        if let latitude, !latitude.isFinite || !(-90...90).contains(latitude) {
          throw RemoteModelError.invalidConfiguration(message: "GoogleMaps.latitude must be in -90...90.")
        }
        if let longitude, !longitude.isFinite || !(-180...180).contains(longitude) {
          throw RemoteModelError.invalidConfiguration(message: "GoogleMaps.longitude must be in -180...180.")
        }
      }

      func encodeWire() -> JSONObject {
        var obj = JSONObject([("type", .string("google_maps"))])
        if let enableWidget { obj["enable_widget"] = .bool(enableWidget) }
        if let latitude { obj["latitude"] = .double(latitude) }
        if let longitude { obj["longitude"] = .double(longitude) }
        return obj
      }
    }

    /// Authorize hosted Google Search grounding.
    case googleSearch(GoogleSearch = .init())
    /// Authorize hosted URL context retrieval (`{"type":"url_context"}`).
    case urlContext
    /// Authorize hosted code execution (`{"type":"code_execution"}`).
    case codeExecution
    /// Authorize hosted file-search store retrieval.
    case fileSearch(FileSearch)
    /// Authorize hosted Google Maps grounding.
    case googleMaps(GoogleMaps = .init())

    /// Category identifier of this hosted tool.
    public var kind: HostedToolKind {
      switch self {
      case .googleSearch: .googleSearch
      case .urlContext: .urlContext
      case .codeExecution: .codeExecution
      case .fileSearch: .fileSearch
      case .googleMaps: .googleMaps
      }
    }

    func validate() throws {
      switch self {
      case .fileSearch(let config):
        try config.validate()
      case .googleMaps(let config):
        try config.validate()
      case .googleSearch, .urlContext, .codeExecution:
        break
      }
    }

    func encodeWire() -> JSONObject {
      switch self {
      case .googleSearch(let config):
        config.encodeWire()
      case .urlContext:
        JSONObject([("type", .string("url_context"))])
      case .codeExecution:
        JSONObject([("type", .string("code_execution"))])
      case .fileSearch(let config):
        config.encodeWire()
      case .googleMaps(let config):
        config.encodeWire()
      }
    }
  }

  /// Native output modality requested via top-level `response_format` in Gemini Interactions.
  @nonexhaustive
  public enum ResponseFormat: Sendable, Hashable, Codable {
    /// Extensible target image output resolution tier identifier (case-sensitive on the wire).
    public struct ImageSize: RawRepresentable, ExpressibleByStringLiteral, Sendable, Hashable, Codable {
      /// Wire image size string (for example `"1K"` or `"4K"`).
      public let rawValue: String

      /// Creates an image size tier from its wire string.
      public init(rawValue: String) {
        self.rawValue = rawValue
      }

      /// Creates an image size tier from a string literal.
      public init(stringLiteral value: String) {
        self.rawValue = value
      }

      /// 512 px image tier (`"512"`).
      public static let size512 = Self(rawValue: "512")
      /// 1K image tier (`"1K"`).
      public static let size1K = Self(rawValue: "1K")
      /// 2K image tier (`"2K"`).
      public static let size2K = Self(rawValue: "2K")
      /// 4K image tier (`"4K"`).
      public static let size4K = Self(rawValue: "4K")
      /// 8K image tier (`"8K"`).
      public static let size8K = Self(rawValue: "8K")
    }

    /// Image output configuration inside `response_format: { "type": "image", ... }`.
    public struct ImageConfig: Sendable, Hashable, Codable {
      /// Requested aspect ratio (for example `"16:9"`, `"1:1"`, `"3:4"`).
      public var aspectRatio: String?
      /// Requested resolution tier (`512`, `1K`, `2K`, `4K`, `8K`, or custom wire tier).
      public var imageSize: ImageSize?
      /// Requested nonblank image MIME type (for example `"image/png"` or `"image/jpeg"`).
      public var mimeType: String?

      /// Creates a Gemini image output format configuration.
      public init(
        aspectRatio: String? = nil,
        imageSize: ImageSize? = nil,
        mimeType: String? = nil,
      ) {
        self.aspectRatio = aspectRatio
        self.imageSize = imageSize
        self.mimeType = mimeType
      }

      func encodeWire() -> JSONObject {
        var obj = JSONObject([("type", .string("image"))])
        if let aspectRatio { obj["aspect_ratio"] = .string(aspectRatio) }
        if let imageSize {
          obj["image_size"] = .string(imageSize.rawValue)
        }
        if let mimeType { obj["mime_type"] = .string(mimeType) }
        return obj
      }
    }

    /// Native text output (`{"type":"text"}`).
    case text
    /// Native image output (`{"type":"image", ...}`).
    case image(ImageConfig = .init())
    /// Native audio output (`{"type":"audio"}`).
    case audio

    var isText: Bool {
      if case .text = self { return true }
      return false
    }

    func validate(asRequestError: Bool = false) throws {
      guard case .image(let config) = self else { return }
      let message: String
      if let imageSize = config.imageSize, imageSize.trimmedRawValue.isEmpty {
        message = "Gemini ResponseFormat.ImageConfig.imageSize must not be empty."
      } else if let mimeType = config.mimeType, mimeType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        message = "Gemini ResponseFormat.ImageConfig.mimeType must not be blank."
      } else {
        return
      }
      throw asRequestError
        ? RemoteModelError.invalidRequest(message: message)
        : RemoteModelError.invalidConfiguration(message: message)
    }

    func encodeWire() -> JSONObject {
      switch self {
      case .text:
        JSONObject([("type", .string("text"))])
      case .image(let config):
        config.encodeWire()
      case .audio:
        JSONObject([("type", .string("audio"))])
      }
    }
  }

  /// Speech synthesis configuration serialized into `generation_config.speech_config`.
  @nonexhaustive
  public enum SpeechConfig: Sendable, Hashable, Codable {
    /// Single voice entry (`{"voice": "...", "language": "..."}`).
    public struct Voice: Sendable, Hashable, Codable {
      /// Gemini TTS voice name (for example `"Kore"` or `"Puck"`).
      public var voice: String
      /// Optional BCP-47 language code (for example `"en-US"`).
      public var language: String?

      /// Creates a Gemini voice entry.
      public init(voice: String, language: String? = nil) {
        self.voice = voice
        self.language = language
      }
    }

    /// Named speaker-to-voice mapping for multi-speaker synthesis.
    public struct Speaker: Sendable, Hashable, Codable {
      /// Speaker label used in the prompt (for example `"Joe"`).
      public var speaker: String
      /// Gemini TTS voice name assigned to ``speaker``.
      public var voice: String

      /// Creates a multi-speaker voice mapping.
      public init(speaker: String, voice: String) {
        self.speaker = speaker
        self.voice = voice
      }
    }

    /// Ordered voice settings (`[{"voice": ..., "language": ...}]`) with nonblank voice names.
    case voices([Voice])
    /// Mappings with nonblank speaker and voice names.
    case speakers([Speaker])

    func validate(asRequestError: Bool = false) throws {
      let message: String
      switch self {
      case .voices(let voices):
        guard voices.contains(where: { $0.voice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
          return
        }
        message = "SpeechConfig.voices requires nonblank voice names."
      case .speakers(let speakers):
        guard
          speakers.contains(where: {
            $0.speaker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              || $0.voice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          })
        else {
          return
        }
        message = "SpeechConfig.speakers requires nonblank speaker and voice names."
      }
      throw asRequestError
        ? RemoteModelError.invalidRequest(message: message)
        : RemoteModelError.invalidConfiguration(message: message)
    }

    func encodeWire() -> JSONValue {
      switch self {
      case .voices(let voices):
        return .array(
          voices.map { entry in
            var obj = JSONObject([("voice", .string(entry.voice))])
            if let language = entry.language {
              obj["language"] = .string(language)
            }
            return .object(obj)
          })
      case .speakers(let speakers):
        return .object(
          JSONObject([
            (
              "speakers",
              .array(
                speakers.map { entry in
                  .object(
                    JSONObject([
                      ("speaker", .string(entry.speaker)),
                      ("voice", .string(entry.voice)),
                    ]))
                }),
            )
          ]))
      }
    }
  }

  /// Controls whether same-origin generated media steps in `Transcript.DataEntry` are replayed
  /// on later stateless (`store: false`) Gemini Interactions turns.
  public enum MediaReplay: String, Sendable, Hashable, Codable {
    /// Replay all same-origin `model_output` media steps across turns (default; enables stateless image editing).
    case allTurns
    /// Omit historical `model_output` media bytes when encoding later turns.
    case disabled

    /// Default Gemini media replay policy (`.allTurns`).
    public static let `default`: MediaReplay = .allTurns
  }

  /// Per-turn policy overrides passed via `LanguageModelSession.respond(..., metadata:)` or
  /// `streamResponse(..., metadata:)` for ``GeminiInteractionsModel``.
  public struct TurnControls: Sendable, Hashable, Codable {
    static let metadataKey = "rfm.gemini.interactions.turn_controls"
    static let invalidPayloadMessage = "Invalid Gemini Interactions TurnControls metadata payload."

    /// Mode used inside `generation_config.tool_choice.allowed_tools`.
    public enum AllowedToolsMode: String, Sendable, Hashable, Codable {
      /// Automatic tool calling (`"auto"`).
      case auto
      /// Require calling one of the listed tools (`"any"`).
      case any
      /// Disallow tool calling (wire `"none"`).
      case disallowed = "none"
      /// Validated tool calling for combined function + hosted tool circulation (`"validated"`).
      case validated
    }

    /// Per-turn `generation_config.tool_choice` override for Gemini Interactions.
    @nonexhaustive
    public enum ToolChoice: Sendable, Hashable, Codable {
      /// Automatic (`"auto"`).
      case auto
      /// Require a tool call (`"any"`).
      case any
      /// Disallow tool calls (wire `"none"`).
      case disallowed
      /// Validated tool calling (`"validated"`).
      case validated
      /// Restrict tool selection to unambiguous names of active local functions or hosted tools.
      case allowedTools(mode: AllowedToolsMode, tools: [String])
    }

    /// Explicit per-turn `generation_config.tool_choice`, or `nil` for default resolution.
    public var toolChoice: ToolChoice?
    /// Authorized hosted tools to exclude for this turn.
    public var disabledHostedTools: Set<HostedToolKind>
    /// Inherit, omit, or replace ``Options/responseFormats`` for this turn.
    ///
    /// `.omit` ignores the model defaults but preserves a required structured-output schema.
    /// `.set([])` sends an empty array for unstructured output. Structured output requires `.text`
    /// in any explicit selection. Replacements can request new modalities without enabling hosted tools.
    public var responseFormats: TurnOverride<[ResponseFormat]>
    /// Inherit, omit, or replace ``Options/speechConfig`` without changing the requested output formats.
    ///
    /// An explicit replacement requires audio when a response format is specified.
    public var speechConfig: TurnOverride<SpeechConfig>

    /// Creates per-turn Gemini Interactions controls.
    public init(
      toolChoice: ToolChoice? = nil,
      disabledHostedTools: Set<HostedToolKind> = [],
      responseFormats: TurnOverride<[ResponseFormat]> = .inherit,
      speechConfig: TurnOverride<SpeechConfig> = .inherit,
    ) {
      self.toolChoice = toolChoice
      self.disabledHostedTools = disabledHostedTools
      self.responseFormats = responseFormats
      self.speechConfig = speechConfig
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
