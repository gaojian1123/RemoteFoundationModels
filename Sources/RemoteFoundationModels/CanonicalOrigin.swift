package import Foundation

/// Produces a normalized `endpoint|protocol|model` origin tag used to isolate opaque
/// provider reasoning/replay metadata across endpoint, protocol, and model switches.
package enum CanonicalOrigin {
    package static func make(
        endpointBaseURL: URL,
        protocolID: String,
        modelID: String
    ) -> String {
        let normalizedURL = normalizeBaseURL(endpointBaseURL)
        let normalizedProtocol = protocolID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(normalizedURL)|\(normalizedProtocol)|\(normalizedModel)"
    }

    private static func normalizeBaseURL(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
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
