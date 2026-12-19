import Foundation

/// Resolved inference endpoint paired with its normalized `endpoint|protocol|model` origin tag.
struct ResolvedInferenceEndpoint: Sendable, Equatable {
  let url: URL
  let canonicalOrigin: String
}

/// An operation URL and the address safe to include in executor identity.
struct InferenceRoute: Sendable {
  let url: URL
  let executorURL: URL

  init(prefix: URL, path: String) throws {
    url = prefix.appending(path: path, directoryHint: .notDirectory)
    guard let address = EndpointURLResolver.credentialFreeComponents(url)?.url else {
      throw RemoteModelError.incompatibleEndpoint(message: "Unable to construct the inference address.")
    }
    executorURL = address
  }
}

/// URL validation, opaque path composition and origin comparison shared across protocols.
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

  /// Prepare the separator for appending paths without interpreting or decoding the prefix.
  static func requestPrefix(_ baseURL: URL) throws -> URL {
    guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true),
      let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
      let host = components.host, !host.isEmpty
    else {
      throw RemoteModelError.incompatibleEndpoint(
        statusCode: nil,
        message: "Invalid base URL '\(redactedURLDescription(baseURL))': expected http or https URL with host.",
      )
    }
    components.fragment = nil
    var path = components.percentEncodedPath
    while path.last == "/" { path.removeLast() }
    components.percentEncodedPath = path
    guard let prefix = components.url else {
      throw RemoteModelError.incompatibleEndpoint(message: "Unable to construct the request prefix.")
    }
    return prefix
  }

  static func validate(modelID: String) throws {
    guard !modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw RemoteModelError.incompatibleEndpoint(
        statusCode: nil,
        message: "Model ID must not be empty.",
      )
    }
  }

  /// Use runtime routing parameters only for the executor's original operation.
  static func resolveInference(
    executorURL: URL,
    runtimeURL: URL,
    protocolID: String,
    modelID: String,
  ) throws -> ResolvedInferenceEndpoint {
    guard isSameOrigin(executorURL, runtimeURL) else {
      throw RemoteModelError.incompatibleEndpoint(message: "The model and executor must use the same HTTP origin.")
    }
    let resolvedURL = isSamePath(executorURL, runtimeURL) ? runtimeURL : executorURL
    let origin = makeCanonicalOrigin(
      endpointURL: resolvedURL,
      protocolID: protocolID,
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

  /// Sanitize structured references in provider metadata, never the model's text or inline data.
  static func redactingReplayURLs(in value: JSONValue) -> JSONValue {
    switch value {
    case .array(let parts):
      return .array(parts.map(redactingReplayURLs))
    case .object(let object):
      var result = JSONObject()
      for (key, field) in object {
        if (key == "url" || key == "uri"), let address = field.stringValue {
          guard let url = URL(string: address) else {
            result[key] = "<invalid URL>"
            continue
          }
          let safe = redactedURLDescription(url)
          result[key] = safe == url.absoluteString ? field : .string(safe)
        } else {
          result[key] = redactingReplayURLs(in: field)
        }
      }
      return .object(result)
    default:
      return value
    }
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
