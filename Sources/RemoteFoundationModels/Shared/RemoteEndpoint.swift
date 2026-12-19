public import Foundation

/// Reusable access settings for model discovery and inference at a single destination.
///
/// Pass this value directly to a model if you already know its identifier. Credentials,
/// headers, and transport are runtime dependencies, not part of executor configurations.
public struct RemoteEndpoint: Sendable {
  /// Official base URL for OpenAI Responses, Chat Completions, and model discovery.
  public static let openAIBaseURL: URL = {
    guard let url = URL(string: "https://api.openai.com/v1") else {
      preconditionFailure("Invalid OpenAI base URL literal.")
    }
    return url
  }()

  /// Official base URL for Google Gemini Interactions and model discovery.
  public static let geminiBaseURL: URL = {
    guard let url = URL(string: "https://generativelanguage.googleapis.com") else {
      preconditionFailure("Invalid Gemini base URL literal.")
    }
    return url
  }()

  /// Address from which each protocol resolves its request URL.
  public let baseURL: URL
  let authentication: RemoteAuthentication
  let extraHeaders: [String: String]
  let transport: any HTTPTransport

  var executorBaseURL: URL? {
    EndpointURLResolver.credentialFreeComponents(baseURL)?.url
  }

  /// Creates an endpoint.
  ///
  /// Use `authentication` for credentials and `extraHeaders` for
  /// nonsecret metadata. Authentication and required protocol headers take precedence.
  public init(
    baseURL: URL,
    authentication: RemoteAuthentication,
    extraHeaders: [String: String] = [:],
    transport: any HTTPTransport = HTTPTransports.shared,
  ) {
    self.baseURL = baseURL
    self.authentication = authentication
    self.extraHeaders = extraHeaders
    self.transport = transport
  }

  /// Lists models advertised by an OpenAI-compatible or native Gemini directory.
  ///
  /// Reads up to `maxPages` pages (at least one), deduplicates identifiers, stops on
  /// repeated page URLs, resolves relative links, and ignores cross-origin links. The timeout and retry
  /// budget apply to each page independently of inference settings.
  ///
  /// - Throws: ``RemoteModelError``, underlying transport errors (such as `URLError`), or
  ///   `CancellationError`.
  public func listModels(
    for discoveryProtocol: ModelDiscoveryProtocol,
    requestTimeout: Duration = .seconds(30),
    retryPolicy: RetryPolicy = .default,
    maxPages: Int = 20,
  ) async throws -> [DiscoveredModel] {
    try Task.checkCancellation()
    try EndpointURLResolver.validateBaseURL(baseURL)
    let target: EndpointTarget
    let authStyle: ProtocolAuthHeaderStyle
    let pageTokenName: String
    switch discoveryProtocol {
    case .openAICompatible:
      target = .openAIModels
      authStyle = .bearer
      pageTokenName = "page_token"
    case .geminiNative(let apiVersion):
      target = .geminiModels(apiVersion: apiVersion)
      authStyle = .googleAPIKey
      pageTokenName = "pageToken"
    }
    let authHeaders = try await authentication.resolvedHeaders(style: authStyle)
    let requestHeaders = try authHeaders.mergedRequestHeaders(
      defaults: [("Accept", "application/json")],
      extraHeaders: extraHeaders,
    )
    let httpClient = RemoteHTTPClient(transport: transport, retryPolicy: retryPolicy)

    var collected: [DiscoveredModel] = []
    var seenModelIDs: Set<String> = []
    var seenPageURLs: Set<String> = []
    var currentURL: URL? = EndpointURLResolver.resolve(baseURL: baseURL, target: target)

    for _ in 0..<max(1, maxPages) {
      try Task.checkCancellation()
      guard let url = currentURL, seenPageURLs.insert(url.absoluteString).inserted else {
        break
      }
      let request = HTTPRequest(
        method: "GET",
        url: url,
        headers: requestHeaders,
        body: nil,
        timeout: requestTimeout,
        sensitiveHeaderNames: authHeaders.sensitiveHeaderNames,
      )

      let page: Page
      do {
        page = try await httpClient.stream(request, mode: .buffered) { delivery, attempt in
          guard case .buffered(let response) = delivery else {
            preconditionFailure("Buffered delivery mode must always yield `.buffered`.")
          }
          guard EndpointURLResolver.isSameOrigin(url, response.finalURL) else {
            throw RemoteModelError.incompatibleEndpoint(message: "The catalog response changed HTTP origin.")
          }
          return try Self.parsePage(from: response, for: discoveryProtocol, attempt: attempt)
        }
      } catch let failure as RemoteHTTPFailure {
        throw failure.toRemoteError()
      }

      if page.url != url, !seenPageURLs.insert(page.url.absoluteString).inserted { break }
      for model in page.models where seenModelIDs.insert(model.id).inserted {
        collected.append(model)
      }

      currentURL = nextPageURL(from: page, pageTokenName: pageTokenName)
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
    for discoveryProtocol: ModelDiscoveryProtocol,
    attempt: RemoteHTTPAttempt,
  ) throws -> Page {
    let root: JSONValue
    do {
      root = try JSONValue.parse(response.body)
    } catch {
      throw RemoteModelError.incompatibleEndpoint(
        message: "Model discovery endpoint returned non-JSON response: \(error.localizedDescription)"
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
        message: "Unexpected JSON root returned from model discovery endpoint."
      )
    }

    if rawItems.count == 1,
      let first = rawItems[0].objectValue,
      modelIdentity(in: first, for: discoveryProtocol) == nil,
      RemoteHTTPClient.hasCancellationStatus(in: first) || RemoteHTTPClient.hasFailureStatus(in: first)
        || RemoteHTTPClient.hasExplicitEmbeddedError(in: first) || RemoteHTTPClient.hasFlatErrorEnvelope(in: first)
    {
      throw attempt.decodeEmbeddedError(from: first)
    }
    let models = rawItems.compactMap { item -> DiscoveredModel? in
      guard let obj = item.objectValue else { return nil }
      return normalizeModel(from: obj, for: discoveryProtocol)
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
    for discoveryProtocol: ModelDiscoveryProtocol,
  ) -> (id: String, displayName: String?)? {
    let explicitID = nonEmptyString(obj["id"]) ?? nonEmptyString(obj["slug"]) ?? nonEmptyString(obj["model"])
    let name = nonEmptyString(obj["name"])
    guard var id = explicitID ?? name else { return nil }
    if explicitID == nil, case .geminiNative = discoveryProtocol, id.hasPrefix("models/") {
      id.removeFirst("models/".count)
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
    for discoveryProtocol: ModelDiscoveryProtocol,
  ) -> DiscoveredModel? {
    guard let identity = modelIdentity(in: obj, for: discoveryProtocol) else { return nil }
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
