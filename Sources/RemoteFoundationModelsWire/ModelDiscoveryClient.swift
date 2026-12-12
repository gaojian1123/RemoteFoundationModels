public import Foundation

/// Stateless, vendor-agnostic model discovery client supporting OpenAI-compatible `/models`,
/// Google Gemini native `/{version}/models`, and caller-injected custom discovery endpoints.
public struct ModelDiscoveryClient: Sendable {
    public let transport: any HTTPTransport
    public let retryPolicy: RetryPolicy
    public let timeout: Duration
    public let maxPages: Int
    public let outboundRequestObserver: OutboundRequestObserver?

    public init(
        transport: any HTTPTransport = URLSessionHTTPTransport.shared,
        retryPolicy: RetryPolicy = .default,
        timeout: Duration = .seconds(30),
        maxPages: Int = 20,
        outboundRequestObserver: OutboundRequestObserver? = nil
    ) {
        self.transport = transport
        self.retryPolicy = retryPolicy
        self.timeout = timeout
        self.maxPages = max(1, maxPages)
        self.outboundRequestObserver = outboundRequestObserver
    }

    public func listModels(
        baseURL: URL,
        protocol discoveryProtocol: ModelDiscoveryProtocol,
        authentication: RemoteAuthentication,
        extraHeaders: [String: String] = [:]
    ) async throws -> [DiscoveredModel] {
        switch discoveryProtocol {
        case .openAICompatible:
            let initialURL = Self.resolveOpenAIModelsURL(from: baseURL)
            return try await fetchAllPages(
                initialURL: initialURL,
                authStyle: .bearer,
                authentication: authentication,
                extraHeaders: extraHeaders,
                isGeminiNative: false,
                customParser: nil
            )

        case .geminiNative(let apiVersion):
            let initialURL = Self.resolveGeminiModelsURL(from: baseURL, apiVersion: apiVersion)
            return try await fetchAllPages(
                initialURL: initialURL,
                authStyle: .googleAPIKey,
                authentication: authentication,
                extraHeaders: extraHeaders,
                isGeminiNative: true,
                customParser: nil
            )
        }
    }

    public func listModels(
        endpoint: ModelDiscoveryCustomEndpoint,
        authentication: RemoteAuthentication
    ) async throws -> [DiscoveredModel] {
        try await fetchAllPages(
            initialURL: endpoint.requestURL,
            authStyle: endpoint.authHeaderStyle.wireStyle,
            authentication: authentication,
            extraHeaders: endpoint.extraHeaders,
            isGeminiNative: endpoint.authHeaderStyle == .googleAPIKey,
            customParser: endpoint.responseParser
        )
    }

    // MARK: - Smart URL Normalization

    /// Resolves an OpenAI-compatible `/models` endpoint without duplicating version segments
    /// (`v1`, `v2`, `v3`, `v4`, `v1beta`, `openai`, `beta`, `compatible-mode`).
    public static func resolveOpenAIModelsURL(from baseURL: URL) -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
            return baseURL.appendingPathComponent("v1/models")
        }
        components.query = nil
        components.fragment = nil

        var segments = components.path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }

        // Strip known inference / models suffixes
        if segments.count >= 2,
           segments[segments.count - 2].lowercased() == "chat",
           segments[segments.count - 1].lowercased() == "completions"
        {
            segments.removeLast(2)
        } else if let last = segments.last?.lowercased(),
                  last == "responses" || last == "models"
        {
            segments.removeLast()
        }

        if let last = segments.last?.lowercased(), isOpenAIVersionOrStageSegment(last) {
            segments.append("models")
        } else {
            segments.append("v1")
            segments.append("models")
        }

        components.path = "/" + segments.joined(separator: "/")
        return components.url ?? baseURL
    }

    /// Resolves Google Gemini native `/{apiVersion}/models?pageSize=1000`, stripping any
    /// trailing `/openai`, `/interactions`, or `/models` suffix cleanly.
    public static func resolveGeminiModelsURL(
        from baseURL: URL,
        apiVersion: String = "v1beta",
        pageToken: String? = nil
    ) -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
            return baseURL
        }
        components.fragment = nil

        var segments = components.path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }

        while let last = segments.last?.lowercased(),
              last == "interactions" || last == "models" || last == "openai"
        {
            segments.removeLast()
        }

        if let last = segments.last?.lowercased(), isVersionSegment(last) {
            // Preserve caller's explicit version segment (e.g. v1, v1beta, v1alpha)
        } else {
            let cleanVersion = apiVersion.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            segments.append(cleanVersion.isEmpty ? "v1beta" : cleanVersion)
        }
        segments.append("models")
        components.path = "/" + segments.joined(separator: "/")

        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "pageSize", value: "1000"),
        ]
        if let pageToken, !pageToken.isEmpty {
            queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
        }
        components.queryItems = queryItems
        return components.url ?? baseURL
    }

    private static func isVersionSegment(_ segment: String) -> Bool {
        guard segment.hasPrefix("v"), segment.count >= 2 else { return false }
        let rest = segment.dropFirst()
        let digitsEnd = rest.firstIndex(where: { !$0.isASCII || !$0.isNumber }) ?? rest.endIndex
        guard digitsEnd > rest.startIndex else { return false }
        let suffix = rest[digitsEnd...]
        return suffix.isEmpty || suffix == "alpha" || suffix == "beta"
    }

    private static func isOpenAIVersionOrStageSegment(_ segment: String) -> Bool {
        if isVersionSegment(segment) { return true }
        return segment == "openai" || segment == "beta" || segment == "compatible-mode"
    }

    // MARK: - Pagination Loop

    private func fetchAllPages(
        initialURL: URL,
        authStyle: ProtocolAuthHeaderStyle,
        authentication: RemoteAuthentication,
        extraHeaders: [String: String],
        isGeminiNative: Bool,
        customParser: (@Sendable (Data) throws -> ModelDiscoveryPage)?
    ) async throws -> [DiscoveredModel] {
        let authHeaders = try await authentication.resolvedHeaders(style: authStyle)
        let retryExecutor = RetryExecutor(policy: retryPolicy)

        var collected: [DiscoveredModel] = []
        var seenModelIDs: Set<String> = []
        var seenPageURLs: Set<String> = []
        var currentURL: URL? = initialURL
        var pageCount = 0

        while let url = currentURL, pageCount < maxPages {
            try Task.checkCancellation()
            guard seenPageURLs.insert(url.absoluteString).inserted else {
                break
            }
            pageCount += 1

            var headers: [String: String] = ["Accept": "application/json"]
            for (k, v) in extraHeaders {
                headers[k] = v
            }
            for (k, v) in authHeaders.headers {
                headers[k] = v
            }

            let request = HTTPRequest(
                method: "GET",
                url: url,
                headers: headers,
                body: nil,
                timeout: timeout,
                sensitiveHeaderNames: authHeaders.sensitiveHeaderNames
            )

            let response: HTTPResponse
            do {
                response = try await retryExecutor.execute(hasCommittedOutput: { false }) {
                    if let observer = outboundRequestObserver {
                        observer(OutboundRequestSnapshot.sanitized(from: request, hasImageAttachments: false))
                    }
                    let httpResponse = try await transport.data(for: request)
                    guard (200...299).contains(httpResponse.statusCode) else {
                        let classification = WireErrorDecoder.decode(
                            statusCode: httpResponse.statusCode,
                            headers: httpResponse.headers,
                            body: httpResponse.body
                        )
                        let shouldRetry = WireErrorDecoder.parseShouldRetryHeader(httpResponse.headers)
                        throw WireRetryableError(classification: classification, shouldRetryHeader: shouldRetry)
                    }
                    return httpResponse
                }
            } catch let carrier as WireRetryableError {
                throw Self.unwrapDiscoveryError(carrier.classification)
            }

            let page: ModelDiscoveryPage
            if let customParser {
                page = try customParser(response.body)
            } else {
                page = try Self.parseLenientPage(from: response.body, isGeminiNative: isGeminiNative)
            }

            for model in page.models {
                if seenModelIDs.insert(model.id).inserted {
                    collected.append(model)
                }
            }

            currentURL = nextPageURL(
                from: page,
                currentURL: url,
                isGeminiNative: isGeminiNative
            )
        }

        return collected
    }

    private static func unwrapDiscoveryError(_ classification: WireErrorClassification) -> any Error {
        switch classification {
        case .remote(let error):
            return error
        case .cancelled:
            return CancellationError()
        case .rateLimited(_, let retryAfter, let code, let message):
            return RemoteModelError.httpError(
                statusCode: 429,
                providerCode: code,
                retryAfter: retryAfter,
                message: message
            )
        case .timeout:
            return URLError(.timedOut)
        case .contextSizeExceeded(_, _, let message),
             .guardrailViolation(_, let message),
             .refusal(_, let message),
             .unsupportedCapability(_, let message),
             .unsupportedGenerationGuide(_, let message),
             .parsingFailed(_, let message):
            return RemoteModelError.httpError(statusCode: 400, message: message)
        }
    }

    private func nextPageURL(
        from page: ModelDiscoveryPage,
        currentURL: URL,
        isGeminiNative: Bool
    ) -> URL? {
        if let explicitNext = page.nextPageURL {
            // Only follow same-origin pagination links.
            guard explicitNext.scheme?.lowercased() == currentURL.scheme?.lowercased(),
                  explicitNext.host?.lowercased() == currentURL.host?.lowercased(),
                  explicitNext.port == currentURL.port
            else {
                return nil
            }
            return explicitNext
        }

        if let token = page.nextPageToken, !token.isEmpty {
            let paramName = isGeminiNative ? "pageToken" : "page_token"
            return updatingQueryItem(url: currentURL, name: paramName, value: token)
        }

        if let cursor = page.nextCursorID, !cursor.isEmpty {
            return updatingQueryItem(url: currentURL, name: "after_id", value: cursor)
        }

        return nil
    }

    private func updatingQueryItem(url: URL, name: String, value: String) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        var items = (components.queryItems ?? []).filter { $0.name != name }
        items.append(URLQueryItem(name: name, value: value))
        components.queryItems = items
        return components.url
    }

    // MARK: - Lenient Multi-Envelope Decoding

    package static func parseLenientPage(
        from data: Data,
        isGeminiNative: Bool
    ) throws -> ModelDiscoveryPage {
        let root: JSONValue
        do {
            root = try JSONValue.parse(data)
        } catch {
            throw RemoteModelError.incompatibleEndpoint(
                message: "Model discovery endpoint returned non-JSON response: \(error.localizedDescription)"
            )
        }

        let rawItems: [JSONValue]
        var nextPageToken: String?
        var nextCursorID: String?
        var nextPageURL: URL?

        switch root {
        case .array(let array):
            rawItems = array

        case .object(let obj):
            if let dataArr = obj["data"]?.arrayValue {
                rawItems = dataArr
            } else if let modelsArr = obj["models"]?.arrayValue {
                rawItems = modelsArr
            } else if let outputModels = obj["output"]?["models"]?.arrayValue {
                rawItems = outputModels
            } else {
                rawItems = []
            }

            if let token = obj["nextPageToken"]?.stringValue ?? obj["next_page_token"]?.stringValue,
               !token.isEmpty
            {
                nextPageToken = token
            }
            if obj["has_more"]?.boolValue == true,
               let lastID = obj["last_id"]?.stringValue,
               !lastID.isEmpty
            {
                nextCursorID = lastID
            }
            if let nextLink = obj["links"]?["next"]?.stringValue,
               let parsedURL = URL(string: nextLink)
            {
                nextPageURL = parsedURL
            }

        default:
            throw RemoteModelError.incompatibleEndpoint(
                message: "Unexpected JSON root returned from model discovery endpoint."
            )
        }

        let models = rawItems.compactMap { item -> DiscoveredModel? in
            guard let obj = item.objectValue else { return nil }
            return normalizeModel(from: obj, isGeminiNative: isGeminiNative)
        }

        return ModelDiscoveryPage(
            models: models,
            nextPageURL: nextPageURL,
            nextPageToken: nextPageToken,
            nextCursorID: nextCursorID
        )
    }

    private static func normalizeModel(
        from obj: JSONObject,
        isGeminiNative: Bool
    ) -> DiscoveredModel? {
        // Resolve canonical ID: id -> slug -> model -> name (stripping leading "models/")
        let rawID: String?
        if let id = nonEmptyString(obj["id"]) {
            rawID = id
        } else if let slug = nonEmptyString(obj["slug"]) {
            rawID = slug
        } else if let model = nonEmptyString(obj["model"]) {
            rawID = model
        } else if let name = nonEmptyString(obj["name"]) {
            rawID = name
        } else {
            rawID = nil
        }

        guard let rawID else { return nil }
        let normalizedID = stripModelsPrefix(rawID)
        guard !normalizedID.isEmpty else { return nil }

        let displayName = nonEmptyString(obj["displayName"])
            ?? nonEmptyString(obj["display_name"])
            ?? (obj["id"] != nil || obj["slug"] != nil || obj["model"] != nil ? nonEmptyString(obj["name"]) : nil)

        let ownedBy = nonEmptyString(obj["owned_by"]) ?? nonEmptyString(obj["provider"])

        let contextWindow = obj["context_window"]?.intValue
            ?? obj["context_length"]?.intValue
            ?? obj["max_model_len"]?.intValue
            ?? obj["inputTokenLimit"]?.intValue
            ?? obj["token_limits"]?["context_window"]?.intValue
            ?? obj["model_info"]?["context_window"]?.intValue
            ?? obj["model_info"]?["max_input_tokens"]?.intValue

        let maxOutputTokens = obj["max_output_tokens"]?.intValue
            ?? obj["outputTokenLimit"]?.intValue
            ?? obj["top_provider"]?["max_completion_tokens"]?.intValue
            ?? obj["token_limits"]?["max_output_token_length"]?.intValue
            ?? obj["model_info"]?["max_output_tokens"]?.intValue

        let supportsVision = extractVisionCapability(from: obj)
        let supportsToolCalling = extractToolCallingCapability(from: obj)
        let supportsStructuredOutput = extractStructuredOutputCapability(from: obj)
        let supportsReasoning = extractReasoningCapability(from: obj)
        let lifecycleStatus = extractLifecycleStatus(from: obj)
        let isLikelyChat = evaluateLikelyChatModel(
            id: normalizedID,
            obj: obj,
            isGeminiNative: isGeminiNative
        )

        return DiscoveredModel(
            id: normalizedID,
            displayName: displayName,
            ownedBy: ownedBy,
            contextWindow: contextWindow,
            maxOutputTokens: maxOutputTokens,
            supportsVision: supportsVision,
            supportsToolCalling: supportsToolCalling,
            supportsStructuredOutput: supportsStructuredOutput,
            supportsReasoning: supportsReasoning,
            lifecycleStatus: lifecycleStatus,
            isLikelyChatModel: isLikelyChat,
            rawMetadata: obj
        )
    }

    private static func stripModelsPrefix(_ value: String) -> String {
        if value.hasPrefix("models/") {
            return String(value.dropFirst("models/".count))
        }
        return value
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
        let strings = arr.compactMap(\.stringValue)
        return strings.isEmpty ? nil : strings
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
        if let caps = stringArray(obj["capabilities"]) {
            let lowered = Set(caps.map { $0.lowercased() })
            if lowered.contains("vu") || lowered.contains("multimodal-omni") || lowered.contains("vision") {
                return true
            }
        }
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
        if let params = stringArray(obj["supported_parameters"]) {
            let lowered = Set(params.map { $0.lowercased() })
            return lowered.contains("tools") || lowered.contains("tool_choice")
        }
        if let features = stringArray(obj["features"]) {
            let lowered = Set(features.map { $0.lowercased() })
            if lowered.contains("function-calling") || lowered.contains("tool-calling") {
                return true
            }
        }
        return nil
    }

    private static func extractStructuredOutputCapability(from obj: JSONObject) -> Bool? {
        if let schemaFlag = obj["features"]?["structured_outputs"]?["json_schema"]?.boolValue {
            return schemaFlag
        }
        if let objFlag = obj["features"]?["structured_outputs"]?["json_object"]?.boolValue {
            return objFlag
        }
        if let explicit = obj["capabilities"]?["structured_output"]?.boolValue
            ?? obj["capabilities"]?["structured_outputs"]?.boolValue
        {
            return explicit
        }
        if let params = stringArray(obj["supported_parameters"]) {
            let lowered = Set(params.map { $0.lowercased() })
            return lowered.contains("structured_outputs") || lowered.contains("response_format")
        }
        if let features = stringArray(obj["features"]) {
            let lowered = Set(features.map { $0.lowercased() })
            if lowered.contains("structured-outputs") || lowered.contains("structured_outputs") {
                return true
            }
        }
        return nil
    }

    private static func extractReasoningCapability(from obj: JSONObject) -> Bool? {
        if let explicit = obj["thinking"]?.boolValue
            ?? obj["supports_reasoning"]?.boolValue
            ?? obj["capabilities"]?["reasoning"]?.boolValue
        {
            return explicit
        }
        if let params = stringArray(obj["supported_parameters"]) {
            let lowered = Set(params.map { $0.lowercased() })
            if lowered.contains("reasoning") || lowered.contains("include_reasoning") {
                return true
            }
        }
        if let caps = stringArray(obj["capabilities"]) {
            if caps.contains(where: { $0.lowercased() == "reasoning" }) {
                return true
            }
        }
        if let effort = obj["effort"], !effort.isNull {
            if let arr = effort.arrayValue, !arr.isEmpty { return true }
            if let s = effort.stringValue, !s.isEmpty { return true }
            if let b = effort.boolValue { return b }
        }
        return nil
    }

    private static func extractLifecycleStatus(from obj: JSONObject) -> DiscoveredModel.LifecycleStatus {
        let rawDate = nonEmptyString(obj["shutdown_date"])
            ?? nonEmptyString(obj["expiration_date"])
            ?? nonEmptyString(obj["inference_offline_info"]?["offline_time"])
        if let rawDate {
            return .deprecated(parseDate(rawDate))
        }
        if let status = nonEmptyString(obj["status"])?.lowercased() {
            switch status {
            case "retiring", "deprecated", "sunset", "offline":
                return .deprecated(nil)
            case "published", "active", "available":
                return .active
            default:
                break
            }
        }
        return .unknown
    }

    private static func parseDate(_ raw: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = iso.date(from: raw) { return parsed }
        iso.formatOptions = [.withInternetDateTime]
        if let parsed = iso.date(from: raw) { return parsed }

        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        dayFormatter.dateFormat = "yyyy-MM-dd"
        return dayFormatter.date(from: raw)
    }

    private static func evaluateLikelyChatModel(
        id: String,
        obj: JSONObject,
        isGeminiNative: Bool
    ) -> Bool {
        if let methods = stringArray(obj["supportedGenerationMethods"]) {
            if !methods.contains(where: { $0.caseInsensitiveCompare("generateContent") == .orderedSame }) {
                return false
            }
        }
        if let domain = nonEmptyString(obj["domain"])?.uppercased() {
            if domain != "LLM" && domain != "VLM" {
                return false
            }
        }
        let lower = id.lowercased()
        let nonChatSubstrings = [
            "embed", "whisper", "tts", "dall-e", "sora", "moderation",
            "realtime", "transcribe", "audio-preview", "lyria", "imagen",
            "veo", "nano-banana", "aqa", "babbage", "davinci", "rerank",
            "-image", "-live", "native-audio", "deep-research", "robotics",
            "computer-use", "decision-", "genie-", ":batch",
        ]
        if nonChatSubstrings.contains(where: { lower.contains($0) }) {
            return false
        }
        _ = isGeminiNative
        return true
    }
}
