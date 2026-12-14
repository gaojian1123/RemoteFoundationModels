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
  case anthropicMessages
  case geminiInteractions(apiVersion: String)

  var protocolID: String {
    switch self {
    case .openAIChatCompletions:
      "chat_completions"
    case .openAIResponses:
      "responses"
    case .anthropicMessages:
      "anthropic-messages"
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
    case .anthropicMessages:
      .anthropicMessages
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
  case anthropicMessages
  case anthropicModels
  case geminiInteractions(apiVersion: String)
  case geminiModels(apiVersion: String, pageToken: String?)
}

/// Canonical URL validator, endpoint normalizer, and origin builder shared across protocols.
enum EndpointURLResolver {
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
  static func validate(baseURL: URL, modelID: String) throws {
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
    baseURL: URL,
    target: InferenceEndpointTarget,
    modelID: String,
  ) throws -> ResolvedInferenceEndpoint {
    try validate(baseURL: baseURL, modelID: modelID)
    guard let resolvedURL = resolveComponents(baseURL: baseURL, target: target.endpointTarget) else {
      throw RemoteModelError.incompatibleEndpoint(
        statusCode: nil,
        message: "Unable to construct endpoint URL from '\(redactedURLDescription(baseURL))'.",
      )
    }
    let origin = makeCanonicalOrigin(
      endpointURL: resolvedURL,
      protocolID: target.protocolID,
      modelID: modelID,
    )
    return ResolvedInferenceEndpoint(url: resolvedURL, canonicalOrigin: origin)
  }

  // MARK: - Internal & Private Resolution Helpers

  static func redactedURLDescription(_ url: URL) -> String {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
      return "<invalid URL>"
    }
    components.user = nil
    components.password = nil
    components.query = nil
    components.fragment = nil
    return components.string ?? "<invalid URL>"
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

    var segments = components.path
      .split(separator: "/")
      .map(String.init)
      .filter { !$0.isEmpty }

    switch target {
    case .openAIChatCompletions:
      resolveOpenAISegments(&segments, targetSuffix: ["chat", "completions"])

    case .openAIResponses:
      resolveOpenAISegments(&segments, targetSuffix: ["responses"])

    case .openAIModels:
      resolveOpenAISegments(&segments, targetSuffix: ["models"])

    case .anthropicMessages, .anthropicModels:
      if hasTrailingSuffix(segments, ["messages"]) || hasTrailingSuffix(segments, ["models"]) {
        segments.removeLast()
      }
      if !hasTrailingSuffix(segments, ["v1"]) {
        segments.append("v1")
      }
      segments.append(target == .anthropicMessages ? "messages" : "models")
      if target == .anthropicModels {
        var items = (components.queryItems ?? []).filter { $0.name != "limit" }
        items.append(URLQueryItem(name: "limit", value: "1000"))
        components.queryItems = items
      }

    case .geminiInteractions(let apiVersion):
      resolveGeminiSegments(&segments, apiVersion: apiVersion, endpointSegment: "interactions")
      components.query = nil

    case .geminiModels(let apiVersion, let pageToken):
      resolveGeminiSegments(&segments, apiVersion: apiVersion, endpointSegment: "models")
      var queryItems: [URLQueryItem] = [
        URLQueryItem(name: "pageSize", value: "1000")
      ]
      if let trimmedToken = pageToken?.trimmingCharacters(in: .whitespacesAndNewlines),
        !trimmedToken.isEmpty
      {
        queryItems.append(URLQueryItem(name: "pageToken", value: trimmedToken))
      }
      components.queryItems = queryItems
    }

    components.path = "/" + segments.joined(separator: "/")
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
    apiVersion: String,
    endpointSegment: String,
  ) {
    while let last = segments.last?.lowercased(),
      last == "interactions" || last == "openai" || last == "models"
    {
      segments.removeLast()
    }

    let cleanVersion = apiVersion.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\r\n"))
    let effectiveVersion = cleanVersion.isEmpty ? "v1beta" : cleanVersion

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
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
      return url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
    }
    components.scheme = components.scheme?.lowercased()
    components.host = components.host?.lowercased()
    components.user = nil
    components.password = nil
    components.query = nil
    components.fragment = nil
    var path = components.path
    while path.count > 1 && path.hasSuffix("/") {
      path.removeLast()
    }
    if path == "/" {
      path = ""
    }
    components.path = path
    return components.string ?? url.absoluteString
  }
}
