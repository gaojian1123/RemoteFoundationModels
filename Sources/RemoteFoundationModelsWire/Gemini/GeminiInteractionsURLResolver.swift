package import Foundation

/// Resolves Google Gemini Interactions endpoint URLs (`POST {baseURL}/{apiVersion}/interactions`)
/// without duplicating version segments (`v1`, `v1beta`, `v1alpha`, or custom versions) or
/// `/interactions`, and strips OpenAI-compatibility suffixes (`/openai`).
package enum GeminiInteractionsURLResolver {
    package static func resolve(baseURL: URL, apiVersion: String = "v1beta") -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
            return baseURL
        }
        components.query = nil
        components.fragment = nil

        var segments = components.path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }

        while let last = segments.last?.lowercased(),
              last == "interactions" || last == "openai" || last == "models"
        {
            segments.removeLast()
        }

        let cleanVersion = apiVersion
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\r\n"))
        let effectiveVersion = cleanVersion.isEmpty ? "v1beta" : cleanVersion

        if let last = segments.last?.lowercased(),
           isStandardVersionSegment(last) || last == effectiveVersion.lowercased()
        {
            // Preserve caller's explicit version segment without duplicating it.
        } else {
            segments.append(effectiveVersion)
        }

        segments.append("interactions")
        components.path = "/" + segments.joined(separator: "/")
        return components.url ?? baseURL
    }

    private static func isStandardVersionSegment(_ segment: String) -> Bool {
        guard segment.hasPrefix("v"), segment.count >= 2 else { return false }
        let rest = segment.dropFirst()
        let digitsEnd = rest.firstIndex(where: { !$0.isASCII || !$0.isNumber }) ?? rest.endIndex
        guard digitsEnd > rest.startIndex else { return false }
        let suffix = rest[digitsEnd...]
        return suffix.isEmpty || suffix == "alpha" || suffix == "beta"
    }
}
