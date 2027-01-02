public import Foundation
public import FoundationModels
import ImageIO
public import RemoteFoundationModelsCore
import UniformTypeIdentifiers

extension OpenAIResponsesModel {
  /// Identifier of a server-executed hosted tool category supported by OpenAI Responses.
  @nonexhaustive
  public enum HostedToolKind: String, Sendable, Hashable, Codable, CaseIterable {
    /// Hosted image generation tool (`image_generation`).
    case imageGeneration = "image_generation"
    /// Hosted web search tool (`web_search`).
    case webSearch = "web_search"
    /// Legacy hosted web search preview (`web_search_preview`).
    case webSearchPreview = "web_search_preview"
    /// Hosted code interpreter container tool (`code_interpreter`).
    case codeInterpreter = "code_interpreter"
    /// Hosted vector-store file search tool (`file_search`).
    case fileSearch = "file_search"
    /// Hosted container shell tool (`shell`).
    case shell = "shell"
  }

  /// A server-executed built-in tool authorized for an ``OpenAIResponsesModel``.
  ///
  /// Hosted tools are configured in ``OpenAIResponsesModel/hostedTools`` rather than
  /// `LanguageModelSession(tools:)`, keeping `Transcript.Instructions.toolDefinitions` reserved
  /// for local Swift `Tool` implementations.
  @nonexhaustive
  public enum HostedTool: Sendable, Hashable {
    /// Extensible memory tier identifier for an auto-provisioned hosted container (`code_interpreter` or `shell`).
    public struct ContainerMemoryLimit: RawRepresentable, ExpressibleByStringLiteral, Sendable, Hashable, Codable {
      /// Wire container memory tier string (for example `"4g"`).
      public let rawValue: String

      /// Creates a container memory limit from its wire string.
      public init(rawValue: String) {
        self.rawValue = rawValue
      }

      /// Creates a container memory limit from a string literal.
      public init(stringLiteral value: String) {
        self.rawValue = value
      }

      /// 1 GiB container memory (`"1g"`).
      public static let oneGB = Self(rawValue: "1g")
      /// 4 GiB container memory (`"4g"`).
      public static let fourGB = Self(rawValue: "4g")
      /// 16 GiB container memory (`"16g"`).
      public static let sixteenGB = Self(rawValue: "16g")
      /// 64 GiB container memory (`"64g"`).
      public static let sixtyFourGB = Self(rawValue: "64g")
    }

    /// Keyless outbound network policy for an auto-provisioned hosted container (`code_interpreter` or `shell`).
    ///
    /// Secret-bearing `domain_secrets` are intentionally excluded to preserve keyless `Executor.Configuration`.
    @nonexhaustive
    public enum ContainerNetworkPolicy: Sendable, Hashable {
      /// Explicitly disable outbound network access (`{"type": "disabled"}`).
      case disabled
      /// Allow outbound network access only to the specified domains (`{"type": "allowlist", ...}`).
      case allowlist(allowedDomains: [String])

      func validate() throws {
        if case .allowlist(let domains) = self {
          guard !domains.isEmpty,
            domains.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
          else {
            throw RemoteModelError.invalidConfiguration(
              message: "ContainerNetworkPolicy.allowlist requires at least one non-empty domain."
            )
          }
        }
      }

      func encodeWire() -> JSONObject {
        switch self {
        case .disabled:
          return JSONObject([("type", .string("disabled"))])
        case .allowlist(let domains):
          return JSONObject([
            ("type", .string("allowlist")),
            ("allowed_domains", .array(domains.map(JSONValue.string))),
          ])
        }
      }
    }
    /// Hosted image generation (`type: "image_generation"`).
    public struct ImageGeneration: Sendable, Hashable {
      /// Generation mode (`generate`, `edit`, or `auto`).
      public enum Action: String, Sendable, Hashable, Codable {
        /// Let the model decide whether to generate or edit.
        case auto
        /// Generate a new image from scratch.
        case generate
        /// Edit an input image.
        case edit
      }

      /// Extensible image rendering quality tier identifier.
      public struct Quality: RawRepresentable, ExpressibleByStringLiteral, Sendable, Hashable, Codable {
        /// Wire quality string (for example `"high"` or `"auto"`).
        public let rawValue: String

        /// Creates an image quality tier from its wire string.
        public init(rawValue: String) {
          self.rawValue = rawValue
        }

        /// Creates an image quality tier from a string literal.
        public init(stringLiteral value: String) {
          self.rawValue = value
        }

        /// Server-selected quality (`"auto"`).
        public static let auto = Self(rawValue: "auto")
        /// Low quality (`"low"`).
        public static let low = Self(rawValue: "low")
        /// Medium quality (`"medium"`).
        public static let medium = Self(rawValue: "medium")
        /// High quality (`"high"`).
        public static let high = Self(rawValue: "high")
        /// Extra-high quality (`"xhigh"`).
        public static let xhigh = Self(rawValue: "xhigh")
        /// Maximum quality (`"max"`).
        public static let max = Self(rawValue: "max")
      }

      /// Background transparency policy.
      public enum Background: String, Sendable, Hashable, Codable {
        /// Server-selected background.
        case auto
        /// Transparent background (requires PNG or WebP on supported models).
        case transparent
        /// Opaque background.
        case opaque
      }

      /// Image moderation level.
      public enum Moderation: String, Sendable, Hashable, Codable {
        /// Default moderation.
        case auto
        /// Less restrictive moderation where allowed.
        case low
      }

      /// Legacy input-image fidelity hint (omit on GPT Image 2 and later).
      public enum InputFidelity: String, Sendable, Hashable, Codable {
        /// Preserve fine details from input images.
        case high
        /// Standard input fidelity.
        case low
      }

      /// Complexity tier for supported image models.
      public enum Complexity: String, Sendable, Hashable, Codable {
        /// Low complexity.
        case low
        /// Medium complexity.
        case medium
        /// High complexity.
        case high
      }

      /// Optional nonblank image model override.
      public var model: String?
      /// Requested action (`auto`, `generate`, or `edit`).
      public var action: Action?
      /// Requested nonblank image dimensions string (for example `"1024x1024"` or `"auto"`).
      public var size: String?
      /// Requested rendering quality tier.
      public var quality: Quality?
      /// Requested background transparency mode.
      public var background: Background?
      /// Requested image format (`png`, `webp`, `jpeg`, `gif`, or `svg`).
      ///
      /// GIF excludes custom compression, progressive previews, and per-turn image masks.
      public var outputFormat: ModelSupport.ImageOutputFormat?
      /// Compression level (`0...100`) for lossy formats.
      public var outputCompression: Int?
      /// Content moderation policy.
      public var moderation: Moderation?
      /// Number of progressive preview images (`0...3`) emitted before the final image.
      public var partialImages: Int?
      /// Optional legacy input-image fidelity hint.
      public var inputFidelity: InputFidelity?
      /// Optional rendering complexity tier.
      public var complexity: Complexity?
      /// Optional frame count (`2...16`) for GIF output only.
      public var frameCount: Int?
      /// Optional frame duration in milliseconds (`20...2000`) for GIF output only.
      public var frameDurationMs: Int?

      /// Creates an OpenAI Responses `image_generation` hosted tool configuration.
      public init(
        model: String? = nil,
        action: Action? = nil,
        size: String? = nil,
        quality: Quality? = nil,
        background: Background? = nil,
        outputFormat: ModelSupport.ImageOutputFormat? = nil,
        outputCompression: Int? = nil,
        moderation: Moderation? = nil,
        partialImages: Int? = nil,
        inputFidelity: InputFidelity? = nil,
        complexity: Complexity? = nil,
        frameCount: Int? = nil,
        frameDurationMs: Int? = nil,
      ) {
        self.model = model
        self.action = action
        self.size = size
        self.quality = quality
        self.background = background
        self.outputFormat = outputFormat
        self.outputCompression = outputCompression
        self.moderation = moderation
        self.partialImages = partialImages
        self.inputFidelity = inputFidelity
        self.complexity = complexity
        self.frameCount = frameCount
        self.frameDurationMs = frameDurationMs
      }

      func validate() throws {
        try quality?.requireNonBlankRawValue(message: "ImageGeneration.quality must not be empty.")
        if let model, model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          throw RemoteModelError.invalidConfiguration(message: "ImageGeneration.model must not be blank.")
        }
        if let size, size.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          throw RemoteModelError.invalidConfiguration(message: "ImageGeneration.size must not be blank.")
        }
        if background == .transparent, let outputFormat, outputFormat != .png, outputFormat != .webp {
          throw RemoteModelError.invalidConfiguration(message: "Transparent backgrounds require PNG or WebP output.")
        }
        if let outputCompression, !(0...100).contains(outputCompression) {
          throw RemoteModelError.invalidConfiguration(message: "ImageGeneration.outputCompression must be in 0...100.")
        }
        if let partialImages, !(0...3).contains(partialImages) {
          throw RemoteModelError.invalidConfiguration(message: "ImageGeneration.partialImages must be in 0...3.")
        }
        guard outputFormat == .gif else {
          if frameCount != nil || frameDurationMs != nil {
            throw RemoteModelError.invalidConfiguration(
              message: "ImageGeneration.frameCount and frameDurationMs require GIF output."
            )
          }
          return
        }
        if let frameCount, !(2...16).contains(frameCount) {
          throw RemoteModelError.invalidConfiguration(message: "ImageGeneration.frameCount must be in 2...16.")
        }
        if let frameDurationMs, !(20...2000).contains(frameDurationMs) {
          throw RemoteModelError.invalidConfiguration(message: "ImageGeneration.frameDurationMs must be in 20...2000.")
        }
        if outputCompression != nil || (partialImages ?? 0) > 0 {
          throw RemoteModelError.invalidConfiguration(
            message: "GIF output does not support outputCompression or positive partialImages."
          )
        }
      }

      func encodeWire(mask: JSONObject?) -> JSONObject {
        var obj = JSONObject()
        obj["type"] = .string("image_generation")
        if let model { obj["model"] = .string(model) }
        if let action { obj["action"] = .string(action.rawValue) }
        if let size { obj["size"] = .string(size) }
        if let quality { obj["quality"] = .string(quality.rawValue) }
        if let background { obj["background"] = .string(background.rawValue) }
        if let outputFormat { obj["output_format"] = .string(outputFormat.rawValue) }
        if let outputCompression { obj["output_compression"] = .integer(Int64(outputCompression)) }
        if let moderation { obj["moderation"] = .string(moderation.rawValue) }
        if let partialImages { obj["partial_images"] = .integer(Int64(partialImages)) }
        if let inputFidelity { obj["input_fidelity"] = .string(inputFidelity.rawValue) }
        if let complexity { obj["complexity"] = .string(complexity.rawValue) }
        if let frameCount { obj["frame_count"] = .integer(Int64(frameCount)) }
        if let frameDurationMs { obj["frame_duration_ms"] = .integer(Int64(frameDurationMs)) }
        if let mask { obj["input_image_mask"] = .object(mask) }
        return obj
      }
    }

    /// Standard Responses web search, including domain filters and image search.
    public struct WebSearch: Sendable, Hashable {
      /// Standard web search versions supported by the adapter.
      @nonexhaustive
      public enum WireType: String, Sendable, Hashable, Codable {
        /// Current standard web search tool.
        case webSearch = "web_search"
        /// Standard web search snapshot dated August 26, 2025.
        case webSearch20250826 = "web_search_2025_08_26"
      }

      /// Search context size hint.
      public enum SearchContextSize: String, Sendable, Hashable, Codable {
        /// Compact search context.
        case low
        /// Balanced search context.
        case medium
        /// Extensive search context.
        case high
      }

      /// Content types returned by web search.
      public enum SearchContentType: String, Sendable, Hashable, Codable {
        /// Web text results.
        case text
        /// Web image results.
        case image
      }

      /// Returned-token budget policy for Responses `web_search` on supported reasoning models.
      public enum ReturnTokenBudget: String, Sendable, Hashable, Codable {
        /// Standard returned-token budget (`"default"`).
        case `default`
        /// Remove the default returned-token cap for extended research runs (`"unlimited"`).
        case unlimited
      }

      /// Image-specific search settings (`image_settings`).
      public struct ImageSettings: Sendable, Hashable {
        /// Maximum number of image results to return (must be at least `1`).
        public var maxResults: Int?
        /// Whether to request short image captions when available.
        public var caption: Bool?

        /// Creates web-search image settings.
        public init(maxResults: Int? = nil, caption: Bool? = nil) {
          self.maxResults = maxResults
          self.caption = caption
        }

        func validate() throws {
          if let maxResults, maxResults < 1 {
            throw RemoteModelError.invalidConfiguration(
              message: "WebSearch.ImageSettings.maxResults must be at least 1."
            )
          }
        }

        func encodeWire() -> JSONObject {
          var obj = JSONObject()
          if let maxResults { obj["max_results"] = .integer(Int64(maxResults)) }
          if let caption { obj["caption"] = .bool(caption) }
          return obj
        }
      }

      /// Approximate user location hint for localized search results.
      public typealias UserLocation = RemoteFoundationModelsOpenAI.UserLocation

      /// Standard web search version (default `.webSearch`).
      public var wireType: WireType
      /// Whether live web access is enabled (`external_web_access`).
      public var externalWebAccess: Bool?
      /// Domain allowlist (`filters.allowed_domains`), up to 100 entries for `web_search`.
      /// `nil` omits the field; `[]` sends an empty array.
      public var allowedDomains: [String]?
      /// Domain blocklist (`filters.blocked_domains`), up to 100 entries for `web_search`.
      /// `nil` omits the field; `[]` sends an empty array.
      public var blockedDomains: [String]?
      /// Search context size hint.
      public var searchContextSize: SearchContextSize?
      /// Approximate user location for localized search.
      public var userLocation: UserLocation?
      /// Requested search result content types; must be nonempty when specified.
      public var searchContentTypes: [SearchContentType]?
      /// Image-specific search settings (`image_settings`).
      public var imageSettings: ImageSettings?
      /// Returned-token budget policy (`return_token_budget`).
      public var returnTokenBudget: ReturnTokenBudget?
      /// Automatically add `"web_search_call.action.sources"` to `include` (default `true`).
      public var includesSources: Bool
      /// Controls adding `"web_search_call.results"` to `include`.
      ///
      /// When `nil` (default), automatically enables `"web_search_call.results"` if
      /// ``searchContentTypes`` contains `.image` or ``imageSettings`` specifies a setting, and
      /// omits it for plain text search. Set explicitly to `true` or `false` to override.
      public var includesResults: Bool?

      /// Creates an OpenAI Responses `web_search` hosted tool configuration.
      public init(
        wireType: WireType = .webSearch,
        externalWebAccess: Bool? = nil,
        allowedDomains: [String]? = nil,
        blockedDomains: [String]? = nil,
        searchContextSize: SearchContextSize? = nil,
        userLocation: UserLocation? = nil,
        searchContentTypes: [SearchContentType]? = nil,
        imageSettings: ImageSettings? = nil,
        returnTokenBudget: ReturnTokenBudget? = nil,
        includesSources: Bool = true,
        includesResults: Bool? = nil,
      ) {
        self.wireType = wireType
        self.externalWebAccess = externalWebAccess
        self.allowedDomains = allowedDomains
        self.blockedDomains = blockedDomains
        self.searchContextSize = searchContextSize
        self.userLocation = userLocation
        self.searchContentTypes = searchContentTypes
        self.imageSettings = imageSettings
        self.returnTokenBudget = returnTokenBudget
        self.includesSources = includesSources
        self.includesResults = includesResults
      }

      var effectiveIncludesResults: Bool {
        includesResults
          ?? (searchContentTypes?.contains(.image) == true
            || imageSettings?.maxResults != nil || imageSettings?.caption != nil)
      }

      func validate() throws {
        if searchContentTypes?.isEmpty == true {
          throw RemoteModelError.invalidConfiguration(
            message: "WebSearch.searchContentTypes must contain at least one content type."
          )
        }
        for (name, domains) in [("allowedDomains", allowedDomains), ("blockedDomains", blockedDomains)] {
          guard let domains else { continue }
          if domains.count > 100 {
            throw RemoteModelError.invalidConfiguration(message: "WebSearch.\(name) supports at most 100 domains.")
          }
          for domain in domains {
            let normalized = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized.isEmpty {
              throw RemoteModelError.invalidConfiguration(message: "WebSearch.\(name) must not contain blank entries.")
            }
            if normalized.hasPrefix("http://") || normalized.hasPrefix("https://") {
              throw RemoteModelError.invalidConfiguration(
                message: "WebSearch.\(name) must omit HTTP and HTTPS prefixes.")
            }
          }
        }
        try imageSettings?.validate()
      }

      func encodeWire() -> JSONObject {
        var obj = HostedTool.searchFields(
          type: wireType.rawValue, contextSize: searchContextSize, location: userLocation,
        )
        if let externalWebAccess { obj["external_web_access"] = .bool(externalWebAccess) }
        var filters = JSONObject()
        if let allowedDomains {
          filters["allowed_domains"] = .array(allowedDomains.map(JSONValue.string))
        }
        if let blockedDomains {
          filters["blocked_domains"] = .array(blockedDomains.map(JSONValue.string))
        }
        if !filters.isEmpty { obj["filters"] = .object(filters) }
        if let searchContentTypes {
          obj["search_content_types"] = .array(searchContentTypes.map { .string($0.rawValue) })
        }
        if let imageSettings { obj["image_settings"] = .object(imageSettings.encodeWire()) }
        if let returnTokenBudget {
          obj["return_token_budget"] = .string(returnTokenBudget.rawValue)
        }
        return obj
      }
    }

    /// Legacy Responses web search preview.
    ///
    /// Use ``WebSearch`` for new integrations.
    public struct WebSearchPreview: Sendable, Hashable {
      /// Preview web search versions supported by the adapter.
      @nonexhaustive
      public enum WireType: String, Sendable, Hashable, Codable {
        /// Current preview web search tool.
        case webSearchPreview = "web_search_preview"
        /// Preview web search snapshot dated March 11, 2025.
        case webSearchPreview20250311 = "web_search_preview_2025_03_11"
      }

      /// Search context size hint shared with standard web search.
      public typealias SearchContextSize = WebSearch.SearchContextSize
      /// Approximate user location hint for localized search results.
      public typealias UserLocation = RemoteFoundationModelsOpenAI.UserLocation

      /// Preview web search version (default `.webSearchPreview`).
      public var wireType: WireType
      /// Search context size hint.
      public var searchContextSize: SearchContextSize?
      /// Approximate user location for localized search.
      public var userLocation: UserLocation?
      /// Add `"web_search_call.action.sources"` to the response `include` list (default `true`).
      public var includesSources: Bool
      /// Add `"web_search_call.results"` to the response `include` list (default `false`).
      public var includesResults: Bool

      /// Creates a preview search configuration without standard-only search parameters.
      public init(
        wireType: WireType = .webSearchPreview,
        searchContextSize: SearchContextSize? = nil,
        userLocation: UserLocation? = nil,
        includesSources: Bool = true,
        includesResults: Bool = false,
      ) {
        self.wireType = wireType
        self.searchContextSize = searchContextSize
        self.userLocation = userLocation
        self.includesSources = includesSources
        self.includesResults = includesResults
      }
    }

    private static func searchFields(
      type: String, contextSize: WebSearch.SearchContextSize?, location: UserLocation?,
    ) -> JSONObject {
      var obj = JSONObject([("type", .string(type))])
      if let contextSize { obj["search_context_size"] = .string(contextSize.rawValue) }
      if let location { obj["user_location"] = .object(location.responsesWireObject) }
      return obj
    }

    /// Hosted code interpreter (`type: "code_interpreter"`).
    public struct CodeInterpreter: Sendable, Hashable {
      /// Container selection for code execution.
      @nonexhaustive
      public enum Container: Sendable, Hashable {
        /// Provision an automatic container with optional preloaded files, memory tier, and network policy.
        ///
        /// `fileIDs` accepts up to 50 file identifiers. `nil` omits `file_ids`; `[]` sends an empty array.
        case auto(
          fileIDs: [String]? = nil,
          memoryLimit: ContainerMemoryLimit? = nil,
          networkPolicy: ContainerNetworkPolicy? = nil,
        )
        /// Reuse an existing hosted container by identifier.
        case existing(String)
      }

      /// Execution container configuration (default `.auto()`).
      public var container: Container
      /// Automatically add `"code_interpreter_call.outputs"` to `include` (default `true`).
      public var includesOutputs: Bool

      /// Creates an OpenAI Responses `code_interpreter` hosted tool configuration.
      public init(container: Container = .auto(), includesOutputs: Bool = true) {
        self.container = container
        self.includesOutputs = includesOutputs
      }

      func validate() throws {
        switch container {
        case .auto(let fileIDs, let memoryLimit, let networkPolicy):
          try OpenAIResponsesModel.HostedTool.validateAutoContainer(
            fileIDs: fileIDs,
            memoryLimit: memoryLimit,
            networkPolicy: networkPolicy,
            toolLabel: "CodeInterpreter",
          )
        case .existing(let id):
          try OpenAIResponsesModel.HostedTool.validateContainerID(id, toolLabel: "CodeInterpreter")
        }
      }

      func encodeWire() -> JSONObject {
        var obj = JSONObject([("type", .string("code_interpreter"))])
        switch container {
        case .auto(let fileIDs, let memoryLimit, let networkPolicy):
          obj["container"] = .object(
            OpenAIResponsesModel.HostedTool.encodeAutoContainer(
              type: "auto",
              fileIDs: fileIDs,
              memoryLimit: memoryLimit,
              networkPolicy: networkPolicy,
            ))
        case .existing(let id):
          obj["container"] = .string(id)
        }
        return obj
      }
    }

    /// Hosted Linux container shell (`type: "shell"`).
    ///
    /// Configures OpenAI-hosted container execution (`container_auto` or `container_reference`).
    /// Client-executed local shell loops (`environment: { type: "local" }`) are not hosted tools.
    public struct Shell: Sendable, Hashable {
      /// Skill bundle mounted in an auto-provisioned hosted shell container.
      @nonexhaustive
      public enum Skill: Sendable, Hashable {
        /// Reference a versioned skill created via `/v1/skills` (`type: "skill_reference"`).
        case reference(skillID: String, version: String? = nil)

        func validate() throws {
          switch self {
          case .reference(let skillID, let version):
            guard !skillID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
              throw RemoteModelError.invalidConfiguration(
                message: "Shell skill reference requires a non-empty skillID."
              )
            }
            if let version, version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
              throw RemoteModelError.invalidConfiguration(
                message: "Shell skill reference version must not be empty."
              )
            }
          }
        }

        func encodeWire() -> JSONObject {
          switch self {
          case .reference(let skillID, let version):
            var obj = JSONObject([
              ("type", .string("skill_reference")),
              ("skill_id", .string(skillID)),
            ])
            if let version {
              obj["version"] = .string(version)
            }
            return obj
          }
        }
      }

      /// Hosted container environment for shell execution.
      @nonexhaustive
      public enum Environment: Sendable, Hashable {
        /// Provision an automatic container (`type: "container_auto"`).
        ///
        /// Supply up to 50 file identifiers and 200 skill references. For each list independently,
        /// `nil` omits the field and `[]` sends an empty array.
        case auto(
          fileIDs: [String]? = nil,
          memoryLimit: ContainerMemoryLimit? = nil,
          networkPolicy: ContainerNetworkPolicy? = nil,
          skills: [Skill]? = nil,
        )
        /// Reuse an existing container created via `/v1/containers` (`type: "container_reference"`).
        case existing(String)
      }

      /// Hosted execution environment (default `.auto()`).
      public var environment: Environment

      /// Creates an OpenAI Responses hosted `shell` tool configuration.
      public init(environment: Environment = .auto()) {
        self.environment = environment
      }

      func validate() throws {
        switch environment {
        case .auto(let fileIDs, let memoryLimit, let networkPolicy, let skills):
          try OpenAIResponsesModel.HostedTool.validateAutoContainer(
            fileIDs: fileIDs,
            memoryLimit: memoryLimit,
            networkPolicy: networkPolicy,
            toolLabel: "Shell",
          )
          if let skills {
            guard skills.count <= 200 else {
              throw RemoteModelError.invalidConfiguration(message: "Shell supports at most 200 skills.")
            }
            for skill in skills {
              try skill.validate()
            }
          }
        case .existing(let id):
          try OpenAIResponsesModel.HostedTool.validateContainerID(id, toolLabel: "Shell")
        }
      }

      func encodeWire() -> JSONObject {
        let envObj: JSONObject
        switch environment {
        case .auto(let fileIDs, let memoryLimit, let networkPolicy, let skills):
          var obj = OpenAIResponsesModel.HostedTool.encodeAutoContainer(
            type: "container_auto",
            fileIDs: fileIDs,
            memoryLimit: memoryLimit,
            networkPolicy: networkPolicy,
          )
          if let skills {
            obj["skills"] = .array(skills.map { .object($0.encodeWire()) })
          }
          envObj = obj
        case .existing(let id):
          envObj = JSONObject([
            ("type", .string("container_reference")),
            ("container_id", .string(id)),
          ])
        }
        return JSONObject([
          ("type", .string("shell")),
          ("environment", .object(envObj)),
        ])
      }
    }

    /// Authorize hosted image generation.
    case imageGeneration(ImageGeneration = .init())
    /// Authorize standard web search.
    case webSearch(WebSearch = .init())
    /// Authorize legacy web search preview independently of standard web search.
    case webSearchPreview(WebSearchPreview = .init())
    /// Authorize hosted code interpreter execution.
    case codeInterpreter(CodeInterpreter = .init())
    /// Authorize hosted vector-store file search.
    case fileSearch(FileSearch)
    /// Authorize hosted container shell execution.
    case shell(Shell = .init())

    /// Category identifier of this hosted tool.
    public var kind: HostedToolKind {
      switch self {
      case .imageGeneration: .imageGeneration
      case .webSearch: .webSearch
      case .webSearchPreview: .webSearchPreview
      case .codeInterpreter: .codeInterpreter
      case .fileSearch: .fileSearch
      case .shell: .shell
      }
    }

    var forcedWireType: String {
      switch self {
      case .webSearch(let config): config.wireType.rawValue
      case .webSearchPreview(let config): config.wireType.rawValue
      case .imageGeneration, .codeInterpreter, .fileSearch, .shell: kind.rawValue
      }
    }

    var autoIncludeSelectors: [String] {
      func searchSelectors(sources: Bool, results: Bool) -> [String] {
        var selectors: [String] = []
        if sources { selectors.append("web_search_call.action.sources") }
        if results { selectors.append("web_search_call.results") }
        return selectors
      }

      switch self {
      case .imageGeneration, .shell:
        return []
      case .webSearch(let config):
        return searchSelectors(sources: config.includesSources, results: config.effectiveIncludesResults)
      case .webSearchPreview(let config):
        return searchSelectors(sources: config.includesSources, results: config.includesResults)
      case .codeInterpreter(let config):
        return config.includesOutputs ? ["code_interpreter_call.outputs"] : []
      case .fileSearch(let config):
        return config.includesResults ? ["file_search_call.results"] : []
      }
    }

    var hasSideEffectCapableContainer: Bool {
      switch self {
      case .shell(let config):
        switch config.environment {
        case .existing:
          return true
        case .auto(_, _, let networkPolicy, _):
          if case .allowlist = networkPolicy { return true }
          return false
        }
      case .codeInterpreter(let config):
        switch config.container {
        case .existing:
          return true
        case .auto(_, _, let networkPolicy):
          if case .allowlist = networkPolicy { return true }
          return false
        }
      case .imageGeneration, .webSearch, .webSearchPreview, .fileSearch:
        return false
      }
    }

    func validate() throws {
      switch self {
      case .imageGeneration(let config):
        try config.validate()
      case .webSearch(let config):
        try config.validate()
      case .webSearchPreview:
        break
      case .codeInterpreter(let config):
        try config.validate()
      case .fileSearch(let config):
        try config.validate()
      case .shell(let config):
        try config.validate()
      }
    }

    func encodeWire(imageGenerationMask: JSONObject?) -> JSONObject {
      switch self {
      case .imageGeneration(let config):
        config.encodeWire(mask: imageGenerationMask)
      case .webSearch(let config):
        config.encodeWire()
      case .webSearchPreview(let config):
        Self.searchFields(
          type: config.wireType.rawValue, contextSize: config.searchContextSize, location: config.userLocation,
        )
      case .codeInterpreter(let config):
        config.encodeWire()
      case .fileSearch(let config):
        config.encodeWire()
      case .shell(let config):
        config.encodeWire()
      }
    }

    static func validateAutoContainer(
      fileIDs: [String]?,
      memoryLimit: ContainerMemoryLimit?,
      networkPolicy: ContainerNetworkPolicy?,
      toolLabel: String,
    ) throws {
      if let fileIDs {
        guard fileIDs.count <= 50 else {
          throw RemoteModelError.invalidConfiguration(message: "\(toolLabel) supports at most 50 fileIDs.")
        }
        guard fileIDs.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
          throw RemoteModelError.invalidConfiguration(
            message: "\(toolLabel) container fileIDs must not contain empty values."
          )
        }
      }
      try memoryLimit?.requireNonBlankRawValue(message: "\(toolLabel) container memoryLimit must not be empty.")
      try networkPolicy?.validate()
    }

    static func validateContainerID(_ id: String, toolLabel: String) throws {
      guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw RemoteModelError.invalidConfiguration(
          message: "\(toolLabel) container ID must not be empty."
        )
      }
    }

    static func encodeAutoContainer(
      type: String,
      fileIDs: [String]?,
      memoryLimit: ContainerMemoryLimit?,
      networkPolicy: ContainerNetworkPolicy?,
    ) -> JSONObject {
      var obj = JSONObject([("type", .string(type))])
      if let fileIDs {
        obj["file_ids"] = .array(fileIDs.map(JSONValue.string))
      }
      if let memoryLimit {
        obj["memory_limit"] = .string(memoryLimit.rawValue)
      }
      if let networkPolicy {
        obj["network_policy"] = .object(networkPolicy.encodeWire())
      }
      return obj
    }
  }

  /// Per-turn policy overrides passed via `LanguageModelSession.respond(..., metadata:)` or
  /// `streamResponse(..., metadata:)` for ``OpenAIResponsesModel``.
  ///
  /// `TurnControls` narrows or selects among capabilities already authorized in
  /// ``OpenAIResponsesModel/hostedTools`` and local `Tool` definitions; referencing an
  /// unauthorized tool or contradicting an explicit `GenerationOptions.toolCallingMode` throws
  /// before network dispatch.
  public struct TurnControls: Sendable, Hashable, Codable {
    static let metadataKey = "rfm.openai.responses.turn_controls"
    static let invalidPayloadMessage = "Invalid OpenAI Responses TurnControls metadata payload."

    /// Mode used inside `tool_choice: { type: "allowed_tools", ... }`.
    public enum AllowedToolsMode: String, Sendable, Hashable, Codable {
      /// Allow the model to call any listed tool or answer directly.
      case auto
      /// Require the model to call at least one listed tool.
      case required
    }

    /// Reference to an enabled local function or authorized hosted tool.
    @nonexhaustive
    public enum ToolReference: Sendable, Hashable, Codable {
      /// Local Swift `Tool` identified by its `name`.
      case function(String)
      /// Authorized hosted tool identified by its ``HostedToolKind``.
      case hostedTool(HostedToolKind)
    }

    /// Per-turn `tool_choice` override for OpenAI Responses.
    @nonexhaustive
    public enum ToolChoice: Sendable, Hashable, Codable {
      /// Allow the model to call any active tool or respond directly (`"auto"`).
      case auto
      /// Require the model to call at least one active tool (`"required"`).
      case required
      /// Disallow all tools for this turn (wire `"none"`).
      case disallowed
      /// Force a specific enabled local function tool.
      case function(String)
      /// Force a specific authorized hosted tool.
      case hostedTool(HostedToolKind)
      /// Restrict tool selection to an explicit subset of active local and hosted tools.
      case allowedTools(mode: AllowedToolsMode, tools: [ToolReference])
    }

    /// Per-turn mask for hosted `image_generation` editing (`input_image_mask`).
    @nonexhaustive
    public enum ImageMask: Sendable, Hashable, Codable {
      /// Nonblank uploaded OpenAI file identifier.
      case fileID(String)
      /// Raw PNG mask bytes with an alpha channel, encoded inline as a data URI.
      ///
      /// The first input image must also be PNG and match the mask's pixel dimensions after encoding.
      case pngData(Data)

      func encodeWire(for input: EncodedImage) throws -> JSONObject {
        let byteLimit = 50_000_000
        guard input.data.count < byteLimit else {
          throw RemoteModelError.invalidRequest(
            message: "The first encoded image must be smaller than 50 MB for editing.")
        }
        switch self {
        case .fileID(let id):
          guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RemoteModelError.invalidRequest(message: "imageGenerationMask requires a nonblank file ID.")
          }
          return ["file_id": .string(id)]
        case .pngData(let data):
          guard data.count < byteLimit else {
            throw RemoteModelError.invalidRequest(message: "imageGenerationMask must be smaller than 50 MB.")
          }
          guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetType(source) as String? == UTType.png.identifier,
            CGImageSourceGetStatus(source) == .statusComplete,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
            properties[kCGImagePropertyHasAlpha as String] as? Bool == true
          else {
            throw RemoteModelError.invalidRequest(message: "imageGenerationMask requires a PNG with an alpha channel.")
          }
          guard input.mimeType == "image/png",
            properties[kCGImagePropertyPixelWidth as String] as? Int == input.pixelWidth,
            properties[kCGImagePropertyPixelHeight as String] as? Int == input.pixelHeight
          else {
            throw RemoteModelError.invalidRequest(
              message: "The first encoded input image must be a PNG matching the mask's pixel dimensions."
            )
          }
          return ["image_url": .string("data:image/png;base64,\(data.base64EncodedString())")]
        }
      }
    }

    /// Explicit per-turn `tool_choice`, or `nil` to follow `GenerationOptions.toolCallingMode`.
    public var toolChoice: ToolChoice?
    /// Authorized hosted tools to exclude from this turn's `tools` list.
    public var disabledHostedTools: Set<HostedToolKind>
    /// Optional editing mask requiring `.imageGeneration` to be active and permitted by ``toolChoice``.
    ///
    /// Provide an input image and use the automatic or edit action.
    public var imageGenerationMask: ImageMask?

    /// Creates per-turn Responses controls.
    public init(
      toolChoice: ToolChoice? = nil,
      disabledHostedTools: Set<HostedToolKind> = [],
      imageGenerationMask: ImageMask? = nil,
    ) {
      self.toolChoice = toolChoice
      self.disabledHostedTools = disabledHostedTools
      self.imageGenerationMask = imageGenerationMask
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
