import Foundation

/// Resolved inference endpoint paired with its normalized `endpoint|protocol|model` origin tag.
struct ResolvedInferenceEndpoint: Sendable, Equatable {
  let url: URL
  let canonicalOrigin: String
}

/// Supported inference endpoint protocols for validated resolution and origin derivation.
enum InferenceEndpointTarget: Sendable, Equatable {
  case openAIChatCompletions
  case openAIResponses
  case geminiInteractions(apiVersion: GeminiAPIVersion)

  var protocolID: String {
    switch self {
    case .openAIChatCompletions:
      "chat_completions"
    case .openAIResponses:
      "responses"
    case .geminiInteractions:
      "gemini-interactions"
    }
  }

  var endpointTarget: EndpointTarget {
    switch self {
    case .openAIChatCompletions:
      .openAIChatCompletions
    case .openAIResponses:
      .openAIResponses
    case .geminiInteractions(let apiVersion):
      .geminiInteractions(apiVersion: apiVersion)
    }
  }
}

/// Supported remote inference and model-discovery endpoint targets.
enum EndpointTarget: Sendable, Equatable {
  case openAIChatCompletions
  case openAIResponses
  case openAIModels
  case geminiInteractions(apiVersion: GeminiAPIVersion)
  case geminiModels(apiVersion: GeminiAPIVersion)
}

/// Canonical URL validator, endpoint normalizer, and origin builder shared across protocols.
enum EndpointURLResolver {
  static func isSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
    guard let scheme = lhs.scheme?.lowercased(), scheme == "http" || scheme == "https",
      rhs.scheme?.lowercased() == scheme,
      let host = lhs.host?.lowercased(), !host.isEmpty, rhs.host?.lowercased() == host
    else { return false }
    let defaultPort = scheme == "https" ? 443 : 80
    return (lhs.port ?? defaultPort) == (rhs.port ?? defaultPort)
  }

  static func isSamePath(_ lhs: URL, _ rhs: URL) -> Bool {
    normalizedEscapes(lhs.path(percentEncoded: true)) == normalizedEscapes(rhs.path(percentEncoded: true))
  }

  private static func normalizedEscapes(_ path: String) -> String {
    guard path.contains("%") else { return path }
    // Only RFC 3986 unreserved bytes are interchangeable with their literal characters.
    return path.replacing(/%[0-9a-fA-F]{2}/) { match in
      let escape = String(match.0)
      guard let decoded = escape.removingPercentEncoding, decoded.wholeMatch(of: /[A-Za-z0-9._~-]/) != nil else {
        return escape.uppercased()
      }
      return decoded
    }
  }

  // Re-encoding an existing query can turn %2B into a form-encoded space.
  static func setPaginationItem(
    _ item: URLQueryItem, in components: inout URLComponents, removing otherNames: Set<String> = [],
  ) {
    let existing = (components.percentEncodedQueryItems ?? []).filter {
      let name = $0.name.removingPercentEncoding ?? $0.name
      return name != item.name && !otherNames.contains(name)
    }
    components.queryItems = [item]
    components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    components.percentEncodedQueryItems = existing + (components.percentEncodedQueryItems ?? [])
  }

  /// Validates that `baseURL` uses `http` or `https` and includes a non-empty host.
  static func validateBaseURL(_ baseURL: URL) throws {
    guard validatedComponents(for: baseURL) != nil else {
      throw RemoteModelError.incompatibleEndpoint(
        statusCode: nil,
        message: "Invalid base URL '\(redactedURLDescription(baseURL))': expected http or https URL with host.",
      )
    }
  }

  /// Validates both `baseURL` and a non-blank `modelID`.
  static func validate(baseURL: URL?, modelID: String) throws {
    guard let baseURL else {
      throw RemoteModelError.incompatibleEndpoint(message: "Invalid base URL.")
    }
    try validateBaseURL(baseURL)
    guard !modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw RemoteModelError.incompatibleEndpoint(
        statusCode: nil,
        message: "Model ID must not be empty.",
      )
    }
  }

  /// Resolves `target` from `baseURL` without throwing, returning `baseURL` unchanged if invalid.
  static func resolve(baseURL: URL, target: EndpointTarget) -> URL {
    resolveComponents(baseURL: baseURL, target: target) ?? baseURL
  }

  /// Validates inputs, resolves the inference endpoint URL, and derives its canonical origin.
  static func resolveInference(
    baseURL: URL?,
    endpoint: RemoteEndpoint,
    target: InferenceEndpointTarget,
    modelID: String,
  ) throws -> ResolvedInferenceEndpoint {
    try validate(baseURL: baseURL, modelID: modelID)
    guard let baseURL, isSameOrigin(baseURL, endpoint.baseURL) else {
      throw RemoteModelError.incompatibleEndpoint(message: "The model and executor must use the same HTTP origin.")
    }
    guard let configured = resolveComponents(baseURL: baseURL, target: target.endpointTarget),
      let runtime = resolveComponents(baseURL: endpoint.baseURL, target: target.endpointTarget)
    else {
      throw RemoteModelError.incompatibleEndpoint(
        statusCode: nil,
        message: "Unable to construct endpoint URL from '\(redactedURLDescription(baseURL))'.",
      )
    }
    // Both a base address and a full operation URL may select the same route.
    let resolvedURL = isSamePath(configured, runtime) ? runtime : configured
    let origin = makeCanonicalOrigin(
      endpointURL: resolvedURL,
      protocolID: target.protocolID,
      modelID: modelID,
    )
    return ResolvedInferenceEndpoint(url: resolvedURL, canonicalOrigin: origin)
  }

  // MARK: - Internal & Private Resolution Helpers

  static func credentialFreeComponents(_ url: URL) -> URLComponents? {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
      return nil
    }
    components.user = nil
    components.password = nil
    components.query = nil
    components.fragment = nil
    return components
  }

  static func redactedURLDescription(_ url: URL) -> String {
    credentialFreeComponents(url)?.string ?? "<invalid URL>"
  }

  static func redactingURLs(in message: String) -> String {
    guard message.contains("://") else { return message }
    return message.replacing(#/(?i:https?)://[^\s<>"`]+/#) { match in
      guard let url = URL(string: String(match.0)) else { return "<invalid URL>" }
      return redactedURLDescription(url)
    }
  }

  static func redactedTransportError(_ error: URLError) -> URLError {
    // Foundation can repeat the failing URL in the localized message and nested errors.
    guard let original = error.failingURL, let url = credentialFreeComponents(original)?.url else {
      return URLError(error.code)
    }
    return URLError(error.code, userInfo: [NSURLErrorFailingURLErrorKey: url])
  }

  private static func validatedComponents(for baseURL: URL) -> URLComponents? {
    guard let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true),
      let scheme = components.scheme?.lowercased(),
      scheme == "https" || scheme == "http",
      let host = components.host, !host.isEmpty
    else {
      return nil
    }
    return components
  }

  private static func resolveComponents(baseURL: URL, target: EndpointTarget) -> URL? {
    guard var components = validatedComponents(for: baseURL) else {
      return nil
    }
    components.fragment = nil

    // An escaped slash belongs to its segment and must not change the destination.
    var segments = normalizedEscapes(components.percentEncodedPath)
      .split(separator: "/")
      .map(String.init)

    switch target {
    case .openAIChatCompletions:
      resolveOpenAISegments(&segments, targetSuffix: ["chat", "completions"])

    case .openAIResponses:
      resolveOpenAISegments(&segments, targetSuffix: ["responses"])

    case .openAIModels:
      resolveOpenAISegments(&segments, targetSuffix: ["models"])

    case .geminiInteractions(let apiVersion):
      resolveGeminiSegments(&segments, apiVersion: apiVersion, endpointSegment: "interactions")

    case .geminiModels(let apiVersion):
      resolveGeminiSegments(&segments, apiVersion: apiVersion, endpointSegment: "models")
      setPaginationItem(URLQueryItem(name: "pageSize", value: "1000"), in: &components, removing: ["pageToken"])
    }

    components.percentEncodedPath = "/" + segments.joined(separator: "/")
    return components.url
  }

  private static func resolveOpenAISegments(_ segments: inout [String], targetSuffix: [String]) {
    if hasTrailingSuffix(segments, targetSuffix) {
      return
    }
    stripTrailingOpenAISuffixes(&segments)
    if let last = segments.last, isOpenAIVersionOrStageSegment(last) {
      segments.append(contentsOf: targetSuffix)
    } else {
      segments.append("v1")
      segments.append(contentsOf: targetSuffix)
    }
  }

  private static func stripTrailingOpenAISuffixes(_ segments: inout [String]) {
    while true {
      if hasTrailingSuffix(segments, ["chat", "completions"]) {
        segments.removeLast(2)
      } else if hasTrailingSuffix(segments, ["responses"]) || hasTrailingSuffix(segments, ["models"]) {
        segments.removeLast()
      } else {
        break
      }
    }
  }

  private static func resolveGeminiSegments(
    _ segments: inout [String],
    apiVersion: GeminiAPIVersion,
    endpointSegment: String,
  ) {
    while let last = segments.last?.lowercased(),
      last == "interactions" || last == "openai" || last == "models"
    {
      segments.removeLast()
    }

    var version = URLComponents()
    version.path = apiVersion.pathSegment
    let effectiveVersion = version.percentEncodedPath

    let hasMatchingVersionOrStage =
      segments.last.map {
        isStrictVersionSegment($0) || $0.lowercased() == effectiveVersion.lowercased()
      } ?? false
    if !hasMatchingVersionOrStage {
      segments.append(effectiveVersion)
    }

    segments.append(endpointSegment)
  }

  private static func hasTrailingSuffix(_ segments: [String], _ suffix: [String]) -> Bool {
    guard segments.count >= suffix.count else { return false }
    let offset = segments.count - suffix.count
    for index in suffix.indices where segments[offset + index].lowercased() != suffix[index] {
      return false
    }
    return true
  }

  private static func isOpenAIVersionOrStageSegment(_ segment: String) -> Bool {
    let lower = segment.lowercased()
    if lower == "openai" || lower == "beta" || lower == "compatible-mode" {
      return true
    }
    return isStrictVersionSegment(lower)
  }

  private static func isStrictVersionSegment(_ segment: String) -> Bool {
    let lower = segment.lowercased()
    guard lower.hasPrefix("v") else { return false }

    var index = lower.index(after: lower.startIndex)
    let majorStart = index
    while index < lower.endIndex, isASCIIDigit(lower[index]) {
      lower.formIndex(after: &index)
    }
    guard index > majorStart else { return false }

    while index < lower.endIndex, lower[index] == "." {
      lower.formIndex(after: &index)
      let partStart = index
      while index < lower.endIndex, isASCIIDigit(lower[index]) {
        lower.formIndex(after: &index)
      }
      guard index > partStart else { return false }
    }

    let suffix = lower[index...]
    return suffix.isEmpty || suffix == "alpha" || suffix == "beta"
  }

  private static func isASCIIDigit(_ character: Character) -> Bool {
    character.isASCII && character.isNumber
  }

  // MARK: - Canonical Origin

  private static func makeCanonicalOrigin(
    endpointURL: URL,
    protocolID: String,
    modelID: String,
  ) -> String {
    let normalizedEndpoint = normalizeEndpointForOrigin(endpointURL)
    let normalizedProtocol = protocolID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let normalizedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
    return "\(normalizedEndpoint)|\(normalizedProtocol)|\(normalizedModel)"
  }

  private static func normalizeEndpointForOrigin(_ url: URL) -> String {
    guard var components = credentialFreeComponents(url) else { return "<invalid URL>" }
    components.scheme = components.scheme?.lowercased()
    components.host = components.host?.lowercased()
    if (components.scheme == "https" && components.port == 443)
      || (components.scheme == "http" && components.port == 80)
    {
      components.port = nil
    }
    var path = normalizedEscapes(components.percentEncodedPath)
    while path.count > 1 && path.hasSuffix("/") {
      path.removeLast()
    }
    if path == "/" {
      path = ""
    }
    components.percentEncodedPath = path
    return components.string ?? redactedURLDescription(url)
  }
}
