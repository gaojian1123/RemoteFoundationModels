public import RemoteFoundationModelsCore

extension ModelSupport {
  /// Default support for ``OpenAIChatCompletionsModel``, including UTF-8 text, PDF, WAV/MP3 audio
  /// inputs, and Chat Completions audio and citation data outputs.
  public static let openAIChatCompletions = ModelSupport(
    fileInputs: [.utf8Text, .document(.pdf), .audio(.wav), .audio(.mp3)],
    dataOutputs: [
      .audio(.wav), .audio(.mp3), .audio(.flac), .audio(.opus), .audio(.aac), .audio(.linearPCM),
      .citations,
    ],
  )

  /// Default support for ``OpenAIResponsesModel``, including text, PDFs, Office/ODT documents,
  /// Responses audio inputs, and image, citation, and hosted-tool data outputs.
  public static let openAIResponses = ModelSupport(
    fileInputs: [
      .utf8Text, .document(.pdf), .document(.doc), .document(.docx), .document(.xls),
      .document(.xlsx), .document(.ppt), .document(.pptx), .document(.odt),
      .audio(.wav), .audio(.mp3), .audio(.m4a), .audio(.ogg), .audio(.webm), .audio(.linearPCM),
    ],
    dataOutputs: DataOutput.allImages.union([.citations, .hostedToolOutputs]),
  )
}

/// JSON Schema settings for an OpenAI structured answer or a function's parameters.
public struct OpenAIJSONSchemaOptions: Sendable, Hashable {
  /// Request strict adherence to the schema.
  ///
  /// Strict schemas close every object and require optional properties to appear, allowing `null`
  /// for absent values. With `false`, optional properties may be omitted.
  public var strict: Bool

  /// Strict adherence with value constraints expressed as keywords.
  public static let `default` = Self()

  /// Configures the schema sent to the server without changing local validation.
  public init(strict: Bool = true) {
    self.strict = strict
  }

  var coreEncoding: PreparedGenerationSchema.Encoding {
    .jsonSchema(strict: strict, constraintEncoding: .keywords)
  }
}

/// How Chat Completions and Responses request a structured answer, independent of function tools.
@nonexhaustive
public enum OpenAIStructuredOutput: Sendable, Hashable {
  /// Send a `json_schema` response format with the specified schema settings.
  ///
  /// Strict scalar and array answers travel in a closed object with one required `value` property
  /// on the wire and unwrap before delivery to Swift.
  case jsonSchema(OpenAIJSONSchemaOptions = .default)

  /// Request `json_object` with a keyword-based schema in the prompt, not in the format field.
  ///
  /// Hold the answer until validation and strip one outer Markdown code fence if present.
  case jsonObject

  /// Strict JSON Schema with value constraints expressed as keywords.
  public static let `default`: Self = .jsonSchema()

  var coreEncoding: PreparedGenerationSchema.Encoding {
    switch self {
    case .jsonSchema(let options):
      options.coreEncoding
    case .jsonObject:
      .jsonObject
    }
  }

  var wrapsNonObjectRoots: Bool {
    switch self {
    case .jsonSchema:
      true
    case .jsonObject:
      false
    }
  }
}

/// Approximate user location hint for localized OpenAI web search results.
public struct UserLocation: Sendable, Hashable {
  /// City name (for example `"Tokyo"`).
  public var city: String?
  /// Two-letter ISO country code (for example `"JP"`).
  public var country: String?
  /// Region or state name.
  public var region: String?
  /// IANA timezone identifier (for example `"Asia/Tokyo"`).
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

  /// Chat Completions nests fields inside `user_location.approximate`.
  var chatWireObject: JSONObject {
    var approximate = JSONObject()
    appendFields(to: &approximate)
    return JSONObject([
      ("type", .string("approximate")),
      ("approximate", .object(approximate)),
    ])
  }

  /// Responses encodes fields directly alongside `"type": "approximate"`.
  var responsesWireObject: JSONObject {
    var obj = JSONObject([("type", .string("approximate"))])
    appendFields(to: &obj)
    return obj
  }

  private func appendFields(to object: inout JSONObject) {
    if let city, !city.isEmpty { object["city"] = .string(city) }
    if let country, !country.isEmpty { object["country"] = .string(country) }
    if let region, !region.isEmpty { object["region"] = .string(region) }
    if let timezone, !timezone.isEmpty { object["timezone"] = .string(timezone) }
  }
}

/// Server-side function settings shared by Chat Completions and Responses.
public struct OpenAIToolOptions: Sendable, Hashable {
  /// Settings for function parameters, independent of the structured answer.
  ///
  /// When `schema.strict` is `false`, Chat omits `strict` and Responses sends `false`.
  public var schema: OpenAIJSONSchemaOptions
  /// Whether the model may request multiple tools at once, or `nil` to omit `parallel_tool_calls`.
  public var parallelToolCalls: Bool?

  /// Request strict tools and leave parallelism to the server.
  public static let `default` = OpenAIToolOptions()

  /// Configures tool generation, independently of the local validation of arguments.
  public init(schema: OpenAIJSONSchemaOptions = .default, parallelToolCalls: Bool? = nil) {
    self.schema = schema
    self.parallelToolCalls = parallelToolCalls
  }
}

/// Shared protocol adopted by OpenAI Chat Completions and OpenAI Responses options types.
///
/// Extends `RemoteModelOptions` with structured-output and function-tool settings shared by
/// both OpenAI wire dialects, allowing a single generic helper to configure Chat Completions
/// and Responses models across official and gateway endpoints.
public protocol OpenAIModelOptions: RemoteModelOptions {
  /// Format and schema constraints for structured answers.
  var structuredOutput: OpenAIStructuredOutput { get set }
  /// Function parameters, strictness, and parallelism.
  var tools: OpenAIToolOptions { get set }
}

extension OpenAIChatCompletionsModel {
  /// Pure-value options for `OpenAIChatCompletionsModel`.
  public struct Options: OpenAIModelOptions {
    /// Inference timeouts and retries.
    public var execution: ExecutionPolicy
    /// Local encoding for images when the model supports vision.
    public var imageEncoding: ImageEncoding
    /// Format and schema constraints for structured answers.
    public var structuredOutput: OpenAIStructuredOutput
    /// Function parameters, strictness, and parallelism.
    public var tools: OpenAIToolOptions
    /// Native audio output configuration (`modalities: ["text", "audio"]` + `audio`), or `nil` for text only.
    public var audio: AudioOutput?
    /// Replay policy for historical assistant audio entries (default `.transcriptOnly`).
    public var audioReplay: AudioReplay
    /// Chat Completions `web_search_options` for search-capable models, or `nil` to omit.
    public var webSearch: WebSearchOptions?

    /// Default Chat Completions options.
    public static let `default` = Options()

    /// Creates options for Chat Completions.
    public init(
      execution: ExecutionPolicy = .default,
      imageEncoding: ImageEncoding = .default,
      structuredOutput: OpenAIStructuredOutput = .default,
      tools: OpenAIToolOptions = .default,
      audio: AudioOutput? = nil,
      audioReplay: AudioReplay = .default,
      webSearch: WebSearchOptions? = nil,
    ) {
      self.execution = execution
      self.imageEncoding = imageEncoding
      self.structuredOutput = structuredOutput
      self.tools = tools
      self.audio = audio
      self.audioReplay = audioReplay
      self.webSearch = webSearch
    }
  }
}

extension OpenAIResponsesModel {
  /// Pure-value options for `OpenAIResponsesModel`.
  public struct Options: OpenAIModelOptions {
    /// Inference timeouts and retries.
    public var execution: ExecutionPolicy
    /// Local encoding for images when the model supports vision.
    public var imageEncoding: ImageEncoding
    /// Format and schema constraints for structured answers.
    public var structuredOutput: OpenAIStructuredOutput
    /// Function parameters, strictness, and parallelism.
    public var tools: OpenAIToolOptions
    /// Which same-origin encrypted reasoning items to replay.
    public var reasoningScope: ReasoningReplayScope
    /// Maximum total built-in tool calls processed in a single response (`max_tool_calls`), if specified.
    ///
    /// Must be at least `1` when set. Applies across all built-in tools rather than per tool.
    public var maxToolCalls: Int?

    /// Default Responses API options.
    public static let `default` = Options()

    /// Creates pure-value configuration options for `OpenAIResponsesModel`.
    public init(
      execution: ExecutionPolicy = .default,
      imageEncoding: ImageEncoding = .default,
      structuredOutput: OpenAIStructuredOutput = .default,
      tools: OpenAIToolOptions = .default,
      reasoningScope: ReasoningReplayScope = .currentTurn,
      maxToolCalls: Int? = nil,
    ) {
      self.execution = execution
      self.imageEncoding = imageEncoding
      self.structuredOutput = structuredOutput
      self.tools = tools
      self.reasoningScope = reasoningScope
      self.maxToolCalls = maxToolCalls
    }
  }
}
