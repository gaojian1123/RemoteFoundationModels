public import Foundation

/// Marker protocol for OpenAI-compatible endpoint API tags used with ``RemoteEndpoint``.
public protocol OpenAICompatibleAPI: Sendable {}

/// The official OpenAI protocol family tag, serving Chat Completions and Responses.
public enum OpenAICompatible: OpenAICompatibleAPI {}

/// The native Gemini protocol family tag, serving Interactions and versioned model discovery.
public enum GeminiNative: Sendable {}

package struct OpenAIInferenceRoutes: Sendable {
  package let chatCompletions: InferenceRoute
  package let responses: InferenceRoute

  package init(prefix: URL) throws {
    self.chatCompletions = try InferenceRoute(prefix: prefix, path: "chat/completions")
    self.responses = try InferenceRoute(prefix: prefix, path: "responses")
  }
}

package struct GeminiInferenceRoutes: Sendable {
  package let apiVersion: GeminiAPIVersion
  package let interactions: InferenceRoute

  package init(apiVersion: GeminiAPIVersion, interactions: InferenceRoute) {
    self.apiVersion = apiVersion
    self.interactions = interactions
  }
}

package struct RemoteEndpointCatalog: Sendable {
  package let url: URL
  package let pageTokenName: String
  package let resourcePrefix: String?

  package init(url: URL, pageTokenName: String = "page_token", resourcePrefix: String? = nil) {
    self.url = url
    self.pageTokenName = pageTokenName
    self.resourcePrefix = resourcePrefix
  }
}

private enum RemoteEndpointPayload: Sendable {
  case openAI(OpenAIInferenceRoutes)
  case gemini(GeminiInferenceRoutes)
  case custom(any Sendable)
}

/// An endpoint for official OpenAI (and generic OpenAI-compatible gateway) model discovery,
/// Chat Completions, and Responses.
public typealias OpenAIEndpoint = RemoteEndpoint<OpenAICompatible>

/// An endpoint for native Gemini model discovery and Interactions.
public typealias GeminiEndpoint = RemoteEndpoint<GeminiNative>

extension RemoteEndpoint where API: OpenAICompatibleAPI {
  package var openAIRoutes: OpenAIInferenceRoutes {
    guard case .openAI(let routes) = payload else {
      preconditionFailure("OpenAICompatibleAPI endpoints must carry OpenAI routes.")
    }
    return routes
  }

  package static func makeOpenAICompatible(
    baseURL: URL,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) throws -> Self {
    let prefix = try EndpointURLResolver.requestPrefix(baseURL)
    return Self(
      baseURL: baseURL,
      payload: .openAI(try OpenAIInferenceRoutes(prefix: prefix)),
      authentication: authentication,
      authStyle: .bearer,
      extraHeaders: extraHeaders,
      transport: transport,
      catalog: Catalog(
        url: prefix.appending(path: "models", directoryHint: .notDirectory),
        pageTokenName: "page_token",
        resourcePrefix: nil,
      ),
    )
  }

  package func openAIExecutionEndpoint() -> OpenAIEndpoint {
    OpenAIEndpoint(
      baseURL: baseURL,
      payload: payload,
      authentication: authentication,
      authStyle: authStyle,
      extraHeaders: extraHeaders,
      transport: transport,
      catalog: catalog,
    )
  }
}

extension RemoteEndpoint where API == OpenAICompatible {
  /// The complete official OpenAI API prefix, including `/v1`.
  public static let openAIBaseURL: URL = {
    guard let url = URL(string: "https://api.openai.com/v1") else {
      preconditionFailure("Invalid OpenAI base URL literal.")
    }
    return url
  }()

  /// Creates an endpoint at the official OpenAI API prefix, including `/v1`.
  public static func openAI(
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) -> Self {
    guard
      let endpoint = try? openAI(
        baseURL: openAIBaseURL, authentication: authentication, extraHeaders: extraHeaders, transport: transport,
      )
    else {
      preconditionFailure("Invalid built-in OpenAI endpoint.")
    }
    return endpoint
  }

  /// Creates an OpenAI-compatible endpoint at a caller-supplied API prefix.
  ///
  /// Supply the complete API prefix for a custom server, including any version segment.
  /// The endpoint only appends `models`, `chat/completions` or `responses`.
  ///
  /// - Throws: ``RemoteModelError/invalidConfiguration(message:)`` for an invalid HTTP(S) address.
  public static func openAI(
    baseURL: URL,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) throws -> Self {
    try makeOpenAICompatible(
      baseURL: baseURL,
      authentication: authentication,
      extraHeaders: extraHeaders,
      transport: transport,
    )
  }
}

extension RemoteEndpoint where API == GeminiNative {
  /// The official Gemini service root, without a version or operation suffix.
  public static let geminiBaseURL: URL = {
    guard let url = URL(string: "https://generativelanguage.googleapis.com") else {
      preconditionFailure("Invalid Gemini base URL literal.")
    }
    return url
  }()

  package var geminiRoutes: GeminiInferenceRoutes {
    guard case .gemini(let routes) = payload else {
      preconditionFailure("GeminiNative endpoints must carry Gemini routes.")
    }
    return routes
  }

  /// The API version shared by discovery and inference.
  public var apiVersion: GeminiAPIVersion { geminiRoutes.apiVersion }

  /// Creates an endpoint at the official Gemini service root for discovery and inference.
  public static func gemini(
    apiVersion: GeminiAPIVersion = .v1beta,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) -> Self {
    guard
      let endpoint = try? gemini(
        baseURL: geminiBaseURL, apiVersion: apiVersion, authentication: authentication,
        extraHeaders: extraHeaders, transport: transport,
      )
    else {
      preconditionFailure("Invalid built-in Gemini endpoint.")
    }
    return endpoint
  }

  /// Creates a native Gemini endpoint at a caller-supplied service root or proxy prefix.
  ///
  /// Supply a service root or proxy prefix. The endpoint always appends the version,
  /// then `models` or `interactions`, even if the prefix already contains these segments.
  ///
  /// - Throws: ``RemoteModelError/invalidConfiguration(message:)`` for an invalid HTTP(S) address.
  public static func gemini(
    baseURL: URL,
    apiVersion: GeminiAPIVersion = .v1beta,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) throws -> Self {
    let prefix = try EndpointURLResolver.requestPrefix(baseURL)
      .appending(path: apiVersion.rawValue, directoryHint: .notDirectory)
    let models = prefix.appending(path: "models", directoryHint: .notDirectory)
    guard var components = URLComponents(url: models, resolvingAgainstBaseURL: true) else {
      throw RemoteModelError.invalidConfiguration(message: "Invalid Gemini catalog address.")
    }
    EndpointURLResolver.setPaginationItem(
      URLQueryItem(name: "pageSize", value: "1000"), in: &components, removing: ["pageToken"],
    )
    guard let catalogURL = components.url else {
      throw RemoteModelError.invalidConfiguration(message: "Unable to construct the Gemini catalog address.")
    }
    return try Self(
      baseURL: baseURL,
      payload: .gemini(
        GeminiInferenceRoutes(
          apiVersion: apiVersion,
          interactions: InferenceRoute(prefix: prefix, path: "interactions"),
        )
      ),
      authentication: authentication,
      authStyle: .googleAPIKey,
      extraHeaders: extraHeaders,
      transport: transport,
      catalog: Catalog(url: catalogURL, pageTokenName: "pageToken", resourcePrefix: "models/"),
    )
  }
}

/// Reusable access settings and model factory for one protocol family or vendor dialect at a single destination.
///
/// Use typed factories such as `RemoteEndpoint.openAI(...)` or `RemoteEndpoint.gemini(...)` to select
/// the protocol family, then construct concrete models directly from the endpoint.
/// Omit `baseURL` for a nonthrowing factory. Supplying a URL requires `try`.
/// Authentication overrides extra headers. Keep credentials in `authentication`, not in
/// `extraHeaders`. Neither headers nor transport are part of executor identity.
public struct RemoteEndpoint<API: Sendable>: Sendable {
  /// The caller-provided, opaque path prefix, including any routing query.
  public let baseURL: URL
  private let payload: RemoteEndpointPayload
  private let authentication: RemoteAuthentication
  private let authStyle: ProtocolAuthHeaderStyle
  private let extraHeaders: [String: String]
  package let transport: any HTTPTransport
  private let catalog: Catalog

  package typealias Catalog = RemoteEndpointCatalog

  private init(
    baseURL: URL,
    payload: RemoteEndpointPayload,
    authentication: RemoteAuthentication,
    authStyle: ProtocolAuthHeaderStyle,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
    catalog: Catalog,
  ) {
    self.baseURL = baseURL
    self.payload = payload
    self.authentication = authentication
    self.authStyle = authStyle
    self.extraHeaders = extraHeaders
    self.transport = transport
    self.catalog = catalog
  }

  package init<Payload: Sendable>(
    baseURL: URL,
    customPayload: Payload,
    authentication: RemoteAuthentication,
    authStyle: ProtocolAuthHeaderStyle,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
    catalog: Catalog,
  ) {
    self.init(
      baseURL: baseURL,
      payload: .custom(customPayload),
      authentication: authentication,
      authStyle: authStyle,
      extraHeaders: extraHeaders,
      transport: transport,
      catalog: catalog,
    )
  }

  package func customPayload<Payload: Sendable>(as _: Payload.Type) -> Payload {
    guard case .custom(let value) = payload, let typed = value as? Payload else {
      preconditionFailure("Unexpected endpoint payload type for \(API.self).")
    }
    return typed
  }

  package func prepareHeaders(
    for purpose: PreparedRequestHeaders.Purpose,
    defaultHeaders: [String: String] = [:],
  ) async throws -> PreparedRequestHeaders {
    let effectiveExtraHeaders: [String: String]
    if !defaultHeaders.isEmpty {
      var merged = extraHeaders
      let existing = Set(merged.keys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
      for (name, value) in defaultHeaders
      where !existing.contains(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
        merged[name] = value
      }
      effectiveExtraHeaders = merged
    } else {
      effectiveExtraHeaders = extraHeaders
    }
    return try await PreparedRequestHeaders(
      for: purpose, authentication: authentication, style: authStyle, extraHeaders: effectiveExtraHeaders,
    )
  }

  /// Lists models advertised by an OpenAI-compatible or native Gemini directory.
  ///
  /// Reads up to `maxPages` pages (at least one), keeping the first model for each identifier.
  /// The timeout and retry budget apply per page, independently of inference settings.
  /// Retries don't count toward the page limit.
  ///
  /// Even if a page adds no new models, pagination uses the first available hint in this order:
  /// a nonblank `links.next`, a page token (`nextPageToken` or `next_page_token`), then a cursor
  /// (`last_id` when `has_more` is true). Relative links resolve against the final URL after redirects.
  ///
  /// An unresolvable or cross-origin link stops pagination without falling back to a token or cursor.
  /// In that case, or when a requested or final URL repeats or the page limit is reached, the method
  /// returns the models collected so far. The list may be incomplete.
  ///
  /// - Throws: The original error from a credential provider, ``RemoteModelError``,
  ///   underlying transport errors (such as `URLError`), or `CancellationError`.
  public func listModels(
    requestTimeout: Duration = .seconds(30),
    retryPolicy: RetryPolicy = .default,
    maxPages: Int = 20,
  ) async throws -> [DiscoveredModel] {
    try Task.checkCancellation()
    let headers = try await prepareHeaders(for: .modelDiscovery)
    let httpClient = RemoteHTTPClient(transport: transport, retryPolicy: retryPolicy)

    var collected: [DiscoveredModel] = []
    var seenModelIDs: Set<String> = []
    var seenPageURLs: Set<String> = []
    var currentURL: URL? = catalog.url

    for _ in 0..<max(1, maxPages) {
      try Task.checkCancellation()
      guard let url = currentURL, seenPageURLs.insert(url.absoluteString).inserted else {
        break
      }
      let request = headers.makeRequest(method: "GET", url: url, timeout: requestTimeout)

      let page: Page
      do {
        page = try await httpClient.stream(request, mode: .buffered) { delivery, attempt in
          guard case .buffered(let response) = delivery else {
            preconditionFailure("Buffered delivery mode must always yield `.buffered`.")
          }
          guard EndpointURLResolver.isSameOrigin(url, response.finalURL) else {
            throw RemoteModelError.incompatibleEndpoint(
              statusCode: response.statusCode,
              message: "The catalog response changed HTTP origin.",
            )
          }
          return try Self.parsePage(from: response, resourcePrefix: catalog.resourcePrefix, attempt: attempt)
        }
      } catch let failure as RemoteHTTPFailure {
        throw failure.toRemoteError()
      }

      if page.url != url, !seenPageURLs.insert(page.url.absoluteString).inserted { break }
      for model in page.models where seenModelIDs.insert(model.id).inserted {
        collected.append(model)
      }

      currentURL = nextPageURL(from: page, pageTokenName: catalog.pageTokenName)
    }

    return collected
  }

  private struct Page {
    let url: URL
    let models: [DiscoveredModel]
    let nextLink: String?
    let nextPageToken: String?
    let nextCursorID: String?
  }

  private func nextPageURL(from page: Page, pageTokenName: String) -> URL? {
    let currentURL = page.url
    if let link = page.nextLink {
      guard let next = URL(string: link, relativeTo: currentURL)?.absoluteURL,
        EndpointURLResolver.isSameOrigin(currentURL, next),
        var destination = URLComponents(url: next, resolvingAgainstBaseURL: true)
      else { return nil }
      destination.fragment = nil
      if EndpointURLResolver.isSamePath(currentURL, next),
        let configured = URLComponents(url: baseURL, resolvingAgainstBaseURL: true)?.percentEncodedQueryItems
      {
        let supplied = Set((destination.queryItems ?? []).map(\.name)).union([pageTokenName, "pageSize", "after_id"])
        let route = configured.filter { !supplied.contains($0.name.removingPercentEncoding ?? $0.name) }
        if !route.isEmpty {
          destination.percentEncodedQueryItems = route + (destination.percentEncodedQueryItems ?? [])
        }
      }
      return destination.url
    }

    if let token = page.nextPageToken, !token.isEmpty {
      return updatingQueryItem(url: currentURL, name: pageTokenName, value: token)
    }

    if let cursor = page.nextCursorID, !cursor.isEmpty {
      return updatingQueryItem(url: currentURL, name: "after_id", value: cursor)
    }

    return nil
  }

  private func updatingQueryItem(url: URL, name: String, value: String) -> URL? {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
    EndpointURLResolver.setPaginationItem(URLQueryItem(name: name, value: value), in: &components)
    return components.url
  }

  // MARK: - Lenient Multi-Envelope Decoding

  private static func parsePage(
    from response: BufferedHTTPResponse,
    resourcePrefix: String?,
    attempt: RemoteHTTPAttempt,
  ) throws -> Page {
    let root: JSONValue
    do {
      root = try JSONValue.parse(response.body)
    } catch {
      throw RemoteModelError.incompatibleEndpoint(
        statusCode: response.statusCode,
        message: "Model discovery endpoint returned non-JSON response: \(error.localizedDescription)",
      )
    }

    let rawItems: [JSONValue]
    var nextPageToken: String?
    var nextCursorID: String?
    var nextLink: String?

    switch root {
    case .array(let array):
      rawItems = array

    case .object(let obj):
      if RemoteHTTPClient.hasCancellationStatus(in: obj) || RemoteHTTPClient.hasFailureStatus(in: obj)
        || RemoteHTTPClient.hasExplicitEmbeddedError(in: obj)
      {
        throw attempt.decodeEmbeddedError(from: obj)
      }
      if let dataArr = obj["data"]?.arrayValue {
        rawItems = dataArr
      } else if let modelsArr = obj["models"]?.arrayValue {
        rawItems = modelsArr
      } else if let outputModels = obj["output"]?["models"]?.arrayValue {
        rawItems = outputModels
      } else if RemoteHTTPClient.hasFlatErrorEnvelope(in: obj) {
        throw attempt.decodeEmbeddedError(from: obj)
      } else {
        rawItems = []
      }

      nextPageToken = nonEmptyString(obj["nextPageToken"]) ?? nonEmptyString(obj["next_page_token"])
      if obj["has_more"]?.boolValue == true,
        let lastID = obj["last_id"]?.stringValue,
        !lastID.isEmpty
      {
        nextCursorID = lastID
      }
      nextLink = nonEmptyString(obj["links"]?["next"])

    default:
      throw RemoteModelError.incompatibleEndpoint(
        statusCode: response.statusCode,
        message: "Unexpected JSON root returned from model discovery endpoint.",
      )
    }

    if rawItems.count == 1,
      let first = rawItems[0].objectValue,
      modelIdentity(in: first, resourcePrefix: resourcePrefix) == nil,
      RemoteHTTPClient.hasCancellationStatus(in: first) || RemoteHTTPClient.hasFailureStatus(in: first)
        || RemoteHTTPClient.hasExplicitEmbeddedError(in: first) || RemoteHTTPClient.hasFlatErrorEnvelope(in: first)
    {
      throw attempt.decodeEmbeddedError(from: first)
    }
    let models = rawItems.compactMap { item -> DiscoveredModel? in
      guard let obj = item.objectValue else { return nil }
      return normalizeModel(from: obj, resourcePrefix: resourcePrefix)
    }

    return Page(
      url: response.finalURL,
      models: models,
      nextLink: nextLink,
      nextPageToken: nextPageToken,
      nextCursorID: nextCursorID,
    )
  }

  private static func modelIdentity(
    in obj: JSONObject,
    resourcePrefix: String?,
  ) -> (id: String, displayName: String?)? {
    let explicitID = nonEmptyString(obj["id"]) ?? nonEmptyString(obj["slug"]) ?? nonEmptyString(obj["model"])
    let name = nonEmptyString(obj["name"])
    guard var id = explicitID ?? name else { return nil }
    if explicitID == nil, let resourcePrefix, id.hasPrefix(resourcePrefix) {
      id.removeFirst(resourcePrefix.count)
      guard !id.isEmpty else { return nil }
    }
    let displayName =
      nonEmptyString(obj["displayName"])
      ?? nonEmptyString(obj["display_name"])
      ?? (explicitID == nil ? nil : name)
    return (id, displayName)
  }

  private static func normalizeModel(
    from obj: JSONObject,
    resourcePrefix: String?,
  ) -> DiscoveredModel? {
    guard let identity = modelIdentity(in: obj, resourcePrefix: resourcePrefix) else { return nil }
    let ownedBy = nonEmptyString(obj["owned_by"]) ?? nonEmptyString(obj["provider"])

    let contextWindow =
      obj["context_window"]?.intValue
      ?? obj["context_length"]?.intValue
      ?? obj["max_model_len"]?.intValue
      ?? obj["inputTokenLimit"]?.intValue
      ?? obj["token_limits"]?["context_window"]?.intValue
      ?? obj["model_info"]?["context_window"]?.intValue
      ?? obj["model_info"]?["max_input_tokens"]?.intValue

    let maxOutputTokens =
      obj["max_output_tokens"]?.intValue
      ?? obj["outputTokenLimit"]?.intValue
      ?? obj["top_provider"]?["max_completion_tokens"]?.intValue
      ?? obj["token_limits"]?["max_output_token_length"]?.intValue
      ?? obj["model_info"]?["max_output_tokens"]?.intValue

    return DiscoveredModel(
      id: identity.id,
      displayName: identity.displayName,
      ownedBy: ownedBy,
      contextWindow: contextWindow,
      maxOutputTokens: maxOutputTokens,
      supportsVision: extractVisionCapability(from: obj),
      supportsToolCalling: extractToolCallingCapability(from: obj),
      supportsStructuredOutput: extractStructuredOutputCapability(from: obj),
      supportsReasoning: extractReasoningCapability(from: obj),
    )
  }

  private static func nonEmptyString(_ value: JSONValue?) -> String? {
    guard let str = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
      !str.isEmpty
    else {
      return nil
    }
    return str
  }

  private static func stringArray(_ value: JSONValue?) -> [String]? {
    guard let arr = value?.arrayValue else { return nil }
    let strings = arr.compactMap { nonEmptyString($0) }
    return strings.isEmpty ? nil : strings
  }

  private static func advertises(_ value: JSONValue?, anyOf names: Set<String>) -> Bool {
    stringArray(value)?.contains { names.contains($0.lowercased()) } == true
  }

  private static func extractVisionCapability(from obj: JSONObject) -> Bool? {
    if let explicit = obj["supports_image_in"]?.boolValue {
      return explicit
    }
    if let explicit = obj["capabilities"]?["vision"]?.boolValue {
      return explicit
    }
    if let modalities = stringArray(obj["input_modalities"])
      ?? stringArray(obj["modalities"]?["input_modalities"])
      ?? stringArray(obj["architecture"]?["input_modalities"])
      ?? stringArray(obj["inference_metadata"]?["request_modality"])
    {
      return modalities.contains { $0.lowercased() == "image" || $0.lowercased() == "vision" }
    }
    if advertises(obj["capabilities"], anyOf: ["vu", "multimodal-omni", "vision"]) { return true }
    if let domain = nonEmptyString(obj["domain"])?.uppercased(), domain == "VLM" {
      return true
    }
    return nil
  }

  private static func extractToolCallingCapability(from obj: JSONObject) -> Bool? {
    if let explicit = obj["features"]?["tools"]?["function_calling"]?.boolValue {
      return explicit
    }
    if let explicit = obj["capabilities"]?["tool_calling"]?.boolValue
      ?? obj["capabilities"]?["function_calling"]?.boolValue
    {
      return explicit
    }
    if advertises(obj["features"], anyOf: ["function-calling", "tool-calling"])
      || advertises(obj["supported_parameters"], anyOf: ["tools", "tool_choice"])
    {
      return true
    }
    return nil
  }

  private static func extractStructuredOutputCapability(from obj: JSONObject) -> Bool? {
    if let explicit = obj["capabilities"]?["structured_output"]?.boolValue
      ?? obj["capabilities"]?["structured_outputs"]?.boolValue
    {
      return explicit
    }
    if let formats = obj["features"]?["structured_outputs"]?.objectValue {
      let schema = formats["json_schema"]?.boolValue
      let object = formats["json_object"]?.boolValue
      if schema == true || object == true { return true }
      if schema == false && object == false { return false }
    }
    if advertises(obj["features"], anyOf: ["structured-outputs", "structured_outputs"])
      || advertises(obj["supported_parameters"], anyOf: ["structured_outputs", "response_format"])
    {
      return true
    }
    return nil
  }

  private static func extractReasoningCapability(from obj: JSONObject) -> Bool? {
    if let explicit = obj["thinking"]?.boolValue
      ?? obj["supports_reasoning"]?.boolValue
      ?? obj["capabilities"]?["reasoning"]?.boolValue
      ?? obj["effort"]?.boolValue
    {
      return explicit
    }
    if advertises(obj["supported_parameters"], anyOf: ["reasoning", "include_reasoning"])
      || advertises(obj["capabilities"], anyOf: ["reasoning"])
    {
      return true
    }
    if stringArray(obj["effort"]) != nil || nonEmptyString(obj["effort"]) != nil { return true }
    return nil
  }
}
