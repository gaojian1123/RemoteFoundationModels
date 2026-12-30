public import Foundation
public import UniformTypeIdentifiers

#if canImport(FoundationModels, _version: 2.1.14)
  public import FoundationModels
#endif

/// Typed attribute value used in vector-store file-search filters and returned file-search results.
public enum FileSearchAttributeValue: Sendable, Hashable, Codable {
  /// String attribute value.
  case string(String)
  /// Exact 64-bit integer attribute value (for example a Unix timestamp).
  case integer(Int64)
  /// Floating-point numeric attribute value.
  case double(Double)
  /// Boolean attribute value.
  case bool(Bool)
}

/// Activity and results from a server-executed hosted tool delivered through `Transcript.DataEntry`.
@available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
public struct HostedToolOutput: Sendable, Hashable {
  /// Dedicated `UTType` identifying serialized ``HostedToolOutput`` entries.
  public static let contentType: UTType = .remoteHostedToolOutput

  /// Web search activity and returned sources.
  public struct WebSearch: Sendable, Hashable, Codable {
    /// A single source returned by a hosted web search.
    public struct Source: Sendable, Hashable, Codable {
      /// Source URL.
      public var url: String
      /// Optional source title.
      public var title: String?
      /// Optional source category reported by the provider (for example `"url"`).
      public var type: String?

      /// Creates a web search source descriptor.
      public init(url: String, title: String? = nil, type: String? = nil) {
        self.url = url
        self.title = title
        self.type = type
      }
    }

    /// A raw webpage text result returned inside `web_search_call.results[]`.
    public struct TextResult: Sendable, Hashable, Codable {
      /// Webpage URL, if present.
      public var url: String?
      /// Webpage title, if present.
      public var title: String?
      /// Webpage text snippet, if present.
      public var snippet: String?

      /// Creates a web search text result record.
      public init(url: String? = nil, title: String? = nil, snippet: String? = nil) {
        self.url = url
        self.title = title
        self.snippet = snippet
      }
    }

    /// A raw image search result returned inside `web_search_call.results[]`.
    ///
    /// URL-only image results stay as references here without performing hidden downloads.
    public struct ImageResult: Sendable, Hashable, Codable {
      /// Canonical image URL for the result.
      public var imageURL: String
      /// Source page URL where the image was found, if present.
      public var sourceWebsiteURL: String?
      /// Thumbnail image URL, if present.
      public var thumbnailURL: String?
      /// Short image description or caption, if present.
      public var caption: String?
      /// Indexed original image width in pixels, if present.
      public var imageWidth: Int?
      /// Indexed original image height in pixels, if present.
      public var imageHeight: Int?
      /// Indexed thumbnail width in pixels, if present.
      public var thumbnailWidth: Int?
      /// Indexed thumbnail height in pixels, if present.
      public var thumbnailHeight: Int?

      /// Creates a web search image result record.
      public init(
        imageURL: String,
        sourceWebsiteURL: String? = nil,
        thumbnailURL: String? = nil,
        caption: String? = nil,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil,
        thumbnailWidth: Int? = nil,
        thumbnailHeight: Int? = nil,
      ) {
        self.imageURL = imageURL
        self.sourceWebsiteURL = sourceWebsiteURL
        self.thumbnailURL = thumbnailURL
        self.caption = caption
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.thumbnailWidth = thumbnailWidth
        self.thumbnailHeight = thumbnailHeight
      }
    }

    /// A raw text or image result returned when `"web_search_call.results"` is included.
    @nonexhaustive
    public enum Result: Sendable, Hashable, Codable {
      /// Webpage text search result (`type: "text_result"`).
      case text(TextResult)
      /// Web image search result (`type: "image_result"`).
      case image(ImageResult)
    }

    /// Action performed by the search tool (for example `"search"`, `"open_page"`, `"find_in_page"`).
    public var action: String?
    /// Search queries executed during the call.
    public var queries: [String]
    /// Page URL inspected by `"open_page"` or `"find_in_page"`, if present.
    public var url: String?
    /// Pattern searched by `"find_in_page"`, if present.
    public var pattern: String?
    /// Sources returned when requested via `include` or provider grounding results.
    public var sources: [Source]
    /// Raw text and image results returned when `"web_search_call.results"` is included.
    public var results: [Result]
    /// Optional rendered search-suggestion markup (for example Google Search grounding widgets).
    public var searchSuggestions: String?

    /// Creates a hosted web search output record.
    public init(
      action: String? = nil,
      queries: [String] = [],
      url: String? = nil,
      pattern: String? = nil,
      sources: [Source] = [],
      results: [Result] = [],
      searchSuggestions: String? = nil,
    ) {
      self.action = action
      self.queries = queries
      self.url = url
      self.pattern = pattern
      self.sources = sources
      self.results = results
      self.searchSuggestions = searchSuggestions
    }

    private enum CodingKeys: String, CodingKey {
      case action, queries, url, pattern, sources, results, searchSuggestions
    }

    /// Decodes a web search output record, defaulting absent `results` to an empty array.
    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      self.action = try container.decodeIfPresent(String.self, forKey: .action)
      self.queries = try container.decodeIfPresent([String].self, forKey: .queries) ?? []
      self.url = try container.decodeIfPresent(String.self, forKey: .url)
      self.pattern = try container.decodeIfPresent(String.self, forKey: .pattern)
      self.sources = try container.decodeIfPresent([Source].self, forKey: .sources) ?? []
      self.results = try container.decodeIfPresent([Result].self, forKey: .results) ?? []
      self.searchSuggestions = try container.decodeIfPresent(String.self, forKey: .searchSuggestions)
    }
  }

  /// URL-context retrieval activity and per-URL status records.
  public struct URLContext: Sendable, Hashable, Codable {
    /// Retrieval outcome for one requested URL.
    public struct Entry: Sendable, Hashable, Codable {
      /// Requested URL.
      public var url: String
      /// Provider-reported retrieval status (for example `"success"`).
      public var status: String?

      /// Creates a URL-context retrieval entry.
      public init(url: String, status: String? = nil) {
        self.url = url
        self.status = status
      }
    }

    /// URLs passed to the URL-context tool.
    public var urls: [String]
    /// Per-URL retrieval results.
    public var entries: [Entry]

    /// Creates a URL-context output record.
    public init(urls: [String] = [], entries: [Entry] = []) {
      self.urls = urls
      self.entries = entries
    }
  }

  /// Hosted code-interpreter or code-execution run, including source code, logs, and URL-only image references.
  ///
  /// Inline image bytes produced by code execution are emitted as separate ``GeneratedImage`` entries;
  /// URL-only image references remain in ``imageURLs`` without performing hidden network downloads.
  public struct CodeExecution: Sendable, Hashable, Codable {
    /// Programming language reported by the runtime (for example `"python"`).
    public var language: String?
    /// Executed source code, if returned.
    public var code: String?
    /// Hosted container identifier (OpenAI Responses `code_interpreter`), if present.
    public var containerID: String?
    /// Captured standard output / execution log text blocks.
    public var logs: [String]
    /// Remote image URLs reported by the runtime without inline bytes.
    public var imageURLs: [String]

    /// Creates a hosted code execution output record.
    public init(
      language: String? = nil,
      code: String? = nil,
      containerID: String? = nil,
      logs: [String] = [],
      imageURLs: [String] = [],
    ) {
      self.language = language
      self.code = code
      self.containerID = containerID
      self.logs = logs
      self.imageURLs = imageURLs
    }
  }

  /// Hosted vector-store / file-search queries and matched passages.
  public struct FileSearch: Sendable, Hashable, Codable {
    /// Typed attribute value attached to a vector-store file result.
    public typealias AttributeValue = FileSearchAttributeValue

    /// A single matched document passage from file search.
    public struct Result: Sendable, Hashable, Codable {
      /// Provider file identifier, if present.
      public var fileID: String?
      /// Document filename or title, if present.
      public var filename: String?
      /// Matched text snippet, if present.
      public var text: String?
      /// Provider relevance score, if present.
      public var score: Double?
      /// File metadata attributes returned alongside the passage.
      public var attributes: [String: AttributeValue]

      /// Creates a file-search result record.
      public init(
        fileID: String? = nil,
        filename: String? = nil,
        text: String? = nil,
        score: Double? = nil,
        attributes: [String: AttributeValue] = [:],
      ) {
        self.fileID = fileID
        self.filename = filename
        self.text = text
        self.score = score
        self.attributes = attributes
      }

      private enum CodingKeys: String, CodingKey {
        case fileID, filename, text, score, attributes
      }

      /// Decodes a file-search result record, defaulting absent `attributes` to empty.
      public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.fileID = try container.decodeIfPresent(String.self, forKey: .fileID)
        self.filename = try container.decodeIfPresent(String.self, forKey: .filename)
        self.text = try container.decodeIfPresent(String.self, forKey: .text)
        self.score = try container.decodeIfPresent(Double.self, forKey: .score)
        self.attributes = try container.decodeIfPresent([String: AttributeValue].self, forKey: .attributes) ?? [:]
      }
    }

    /// Queries issued against configured file stores.
    public var queries: [String]
    /// Matched passages returned by the server.
    public var results: [Result]

    /// Creates a hosted file-search output record.
    public init(queries: [String] = [], results: [Result] = []) {
      self.queries = queries
      self.results = results
    }
  }

  /// Hosted container shell commands and captured execution outputs.
  public struct Shell: Sendable, Hashable, Codable {
    /// Termination outcome reported for a shell command output chunk.
    @nonexhaustive
    public enum Outcome: Sendable, Hashable, Codable {
      /// Command process exited with the given status code.
      case exit(Int)
      /// Command execution exceeded its configured timeout.
      case timeout
    }

    /// Captured stdout, stderr, and termination outcome for one shell command execution.
    public struct CommandOutput: Sendable, Hashable, Codable {
      /// Captured standard output text.
      public var stdout: String
      /// Captured standard error text.
      public var stderr: String
      /// Process exit or timeout outcome, if reported.
      public var outcome: Outcome?

      /// Creates a shell command output record.
      public init(stdout: String = "", stderr: String = "", outcome: Outcome? = nil) {
        self.stdout = stdout
        self.stderr = stderr
        self.outcome = outcome
      }
    }

    /// Ordered shell commands executed in the container.
    public var commands: [String]
    /// Hosted container identifier reported by the server, if present.
    public var containerID: String?
    /// Requested wall-clock timeout in milliseconds, if reported.
    public var timeoutMs: Int?
    /// Maximum captured UTF-8 output character limit, if reported.
    public var maxOutputLength: Int?
    /// Captured command outputs in execution order.
    public var outputs: [CommandOutput]

    /// Creates a hosted shell output record.
    public init(
      commands: [String] = [],
      containerID: String? = nil,
      timeoutMs: Int? = nil,
      maxOutputLength: Int? = nil,
      outputs: [CommandOutput] = [],
    ) {
      self.commands = commands
      self.containerID = containerID
      self.timeoutMs = timeoutMs
      self.maxOutputLength = maxOutputLength
      self.outputs = outputs
    }
  }

  /// Hosted Google Maps grounding queries and returned places.
  public struct GoogleMaps: Sendable, Hashable, Codable {
    /// A place returned by Google Maps grounding.
    public struct Place: Sendable, Hashable, Codable {
      /// Place display name, if present.
      public var title: String?
      /// Maps URL for the place, if present.
      public var url: String?
      /// Google Maps place identifier, if present.
      public var placeID: String?

      /// Creates a Google Maps place record.
      public init(title: String? = nil, url: String? = nil, placeID: String? = nil) {
        self.title = title
        self.url = url
        self.placeID = placeID
      }
    }

    /// Queries issued to Google Maps grounding.
    public var queries: [String]
    /// Places returned by grounding.
    public var places: [Place]
    /// Optional widget context token when Maps widgets are enabled.
    public var widgetContextToken: String?

    /// Creates a hosted Google Maps grounding output record.
    public init(queries: [String] = [], places: [Place] = [], widgetContextToken: String? = nil) {
      self.queries = queries
      self.places = places
      self.widgetContextToken = widgetContextToken
    }
  }

  /// Discriminated payload describing the hosted tool category.
  @nonexhaustive
  public enum Kind: Sendable, Hashable, Codable {
    /// Hosted web search (OpenAI `web_search` or Gemini `google_search`).
    case webSearch(WebSearch)
    /// Hosted URL context fetch (Gemini `url_context`).
    case urlContext(URLContext)
    /// Hosted code execution (OpenAI `code_interpreter` or Gemini `code_execution`).
    case codeExecution(CodeExecution)
    /// Hosted file or vector-store search (OpenAI `file_search` or Gemini `file_search`).
    case fileSearch(FileSearch)
    /// Hosted container shell execution (OpenAI `shell`).
    case shell(Shell)
    /// Hosted Google Maps grounding (Gemini `google_maps`).
    case googleMaps(GoogleMaps)

    var kindTag: String {
      switch self {
      case .webSearch: "web_search"
      case .urlContext: "url_context"
      case .codeExecution: "code_execution"
      case .fileSearch: "file_search"
      case .shell: "shell"
      case .googleMaps: "google_maps"
      }
    }
  }

  private struct Payload: Codable {
    var callID: String?
    var status: String?
    var isError: Bool
    var kind: Kind
  }

  /// Stable identifier of the underlying transcript data entry.
  public var id: String
  /// Provider call or item identifier, if present.
  public var callID: String?
  /// Provider-reported status string (for example `"completed"`), if present.
  public var status: String?
  /// Whether the hosted tool execution reported an error.
  public var isError: Bool
  /// Typed tool payload.
  public var kind: Kind

  private var preservedInternalMetadata: JSONObject

  /// Creates a hosted tool output value.
  public init(
    id: String = UUID().uuidString,
    callID: String? = nil,
    status: String? = nil,
    isError: Bool = false,
    kind: Kind,
  ) {
    self.id = id
    self.callID = callID
    self.status = status
    self.isError = isError
    self.kind = kind
    self.preservedInternalMetadata = JSONObject()
  }

  /// Compares public hosted-tool output fields, ignoring hidden internal replay metadata.
  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id
      && lhs.callID == rhs.callID
      && lhs.status == rhs.status
      && lhs.isError == rhs.isError
      && lhs.kind == rhs.kind
  }

  /// Hashes public hosted-tool output fields, ignoring hidden internal replay metadata.
  public func hash(into hasher: inout Hasher) {
    hasher.combine(id)
    hasher.combine(callID)
    hasher.combine(status)
    hasher.combine(isError)
    hasher.combine(kind)
  }

  package var capturedDataEntry: CapturedDataEntry {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let payload = Payload(callID: callID, status: status, isError: isError, kind: kind)
    let encoded = (try? encoder.encode(payload)) ?? Data("{}".utf8)
    var meta = preservedInternalMetadata
    meta["toolKind"] = .string(kind.kindTag)
    if let status, !status.isEmpty { meta["status"] = .string(status) }
    if isError { meta["isError"] = .bool(true) }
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
  extension HostedToolOutput: DataEntryRepresentable {
    /// Rehydrates a hosted tool output from a `Transcript.DataEntry`.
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
        throw DataEntryDecodingError.invalidPayload(message: "Failed to decode HostedToolOutput JSON.")
      }
      let meta = (try? JSONObject.parse(entry.metadata.jsonString)) ?? JSONObject()
      self.id = entry.id
      self.callID = payload.callID
      self.status = payload.status
      self.isError = payload.isError
      self.kind = payload.kind
      self.preservedInternalMetadata = DataEntryMetadataCodec.extractInternalKeys(from: meta)
    }

    /// Transcript representation encoding the tool output as portable JSON.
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
