package import Foundation
package import FoundationModels
package import RemoteFoundationModelsWire

/// Outbound OpenAI HTTP request paired with feature flags used by adaptive compatibility downgrade rules.
package struct OpenAIBuiltRequest: Sendable {
    package var httpRequest: HTTPRequest
    package var features: OpenAISentRequestFeatures
    package var hasImageAttachments: Bool

    package init(
        httpRequest: HTTPRequest,
        features: OpenAISentRequestFeatures,
        hasImageAttachments: Bool
    ) {
        self.httpRequest = httpRequest
        self.features = features
        self.hasImageAttachments = hasImageAttachments
    }
}

/// Shared execution contract implemented by both `OpenAIChatCompletionsModel` and `OpenAIResponsesModel`
/// so the adaptive compatibility loop, pre-first-byte retry executor, HTTP/SSE dispatch, and non-2xx
/// error classifier live in a single canonical harness.
package protocol OpenAIExecutableModel: Sendable {
    var baseURL: URL { get }
    var modelID: String { get }
    var protocolEndpoint: OpenAIEndpointURL.ProtocolEndpoint { get }
    var roundPrefixTag: String { get }
    var retryPolicy: RetryPolicy { get }
    var compatibilityPolicy: CompatibilityPolicy { get }
    var allowsJSONObjectFallback: Bool { get }
    var allowsPortableSchemaFallback: Bool { get }
    var authentication: RemoteAuthentication { get }
    var transport: any HTTPTransport { get }
    var outboundRequestObserver: OutboundRequestObserver? { get }
    var compatibilityEventObserver: CompatibilityEventObserver? { get }
    var adaptiveState: OpenAIAdaptiveStateBox { get }

    func buildRequest(
        endpointURL: URL,
        origin: String,
        authHeaders: ResolvedAuthenticationHeaders,
        caps: OpenAICompatibilityCapabilities,
        structuredTier: OpenAIStructuredOutputTier?,
        request: LanguageModelExecutorGenerationRequest
    ) throws -> OpenAIBuiltRequest

    nonisolated(nonsending) func consumeSSEStream(
        streamResponse: HTTPStreamResponse,
        roundPrefix: String,
        origin: String,
        request: LanguageModelExecutorGenerationRequest,
        structuredTier: OpenAIStructuredOutputTier?,
        committedOutput: OpenAICommittedOutputFlag,
        channel: LanguageModelExecutorGenerationChannel
    ) async throws -> OpenAIAttemptOutcome

    nonisolated(nonsending) func processNonStreamingJSON(
        body: Data,
        roundPrefix: String,
        origin: String,
        request: LanguageModelExecutorGenerationRequest,
        structuredTier: OpenAIStructuredOutputTier?,
        committedOutput: OpenAICommittedOutputFlag,
        channel: LanguageModelExecutorGenerationChannel
    ) async throws -> OpenAIAttemptOutcome
}

extension OpenAIExecutableModel {
    private static var maxAdaptiveAttempts: Int { 8 }

    package nonisolated(nonsending) func executeRespond(
        to request: LanguageModelExecutorGenerationRequest,
        streamingInto channel: LanguageModelExecutorGenerationChannel
    ) async throws {
        try Task.checkCancellation()

        let endpointURL = try OpenAIEndpointURL.resolve(baseURL: baseURL, endpoint: protocolEndpoint)
        let origin = CanonicalOrigin.make(
            endpointBaseURL: baseURL,
            protocolID: protocolEndpoint.rawValue,
            modelID: modelID
        )

        let hasTools = !request.enabledToolDefinitions.isEmpty
        let isDisallowedTools = request.generationOptions.toolCallingMode == .disallowed

        // L3 pre-gate: zero HTTP calls when toolCalling is pre-configured or latched `.unsupported`.
        if hasTools && !isDisallowedTools && adaptiveState.snapshot().toolCalling == .unsupported {
            throw LanguageModelError.unsupportedCapability(
                .init(
                    capability: .toolCalling,
                    debugDescription: "Tool calling is marked unsupported for this endpoint."
                )
            )
        }

        let authHeaders = try await authentication.resolvedHeaders(style: .bearer)
        let retryExecutor = RetryExecutor(policy: retryPolicy)
        let maxAttempts: Int
        if compatibilityPolicy == .adaptive {
            maxAttempts = Self.maxAdaptiveAttempts
        } else {
            maxAttempts = 1 + (allowsPortableSchemaFallback ? 1 : 0) + (allowsJSONObjectFallback ? 1 : 0)
        }

        var usedPortableSchemaFallback = false

        for _ in 0..<maxAttempts {
            try Task.checkCancellation()

            let caps = adaptiveState.snapshot()
            let structuredTier: OpenAIStructuredOutputTier?
            if request.schema != nil {
                if caps.usesJSONObjectStructuredOutput {
                    structuredTier = .jsonObject
                } else if usedPortableSchemaFallback {
                    structuredTier = .portableSchema
                } else {
                    structuredTier = .strictSchema
                }
            } else {
                structuredTier = nil
            }

            let built = try buildRequest(
                endpointURL: endpointURL,
                origin: origin,
                authHeaders: authHeaders,
                caps: caps,
                structuredTier: structuredTier,
                request: request
            )

            let committedOutput = OpenAICommittedOutputFlag()
            let roundPrefix = "\(request.id.uuidString)_\(roundPrefixTag)\(request.transcript.count)_\(UUID().uuidString.prefix(8))"

            let outcome: OpenAIAttemptOutcome
            do {
                outcome = try await retryExecutor.execute(hasCommittedOutput: {
                    committedOutput.isCommitted
                }) {
                    try await performSingleHTTPAttempt(
                        httpRequest: built.httpRequest,
                        hasImageAttachments: built.hasImageAttachments,
                        useStreaming: built.features.streaming,
                        roundPrefix: roundPrefix,
                        origin: origin,
                        request: request,
                        structuredTier: structuredTier,
                        committedOutput: committedOutput,
                        channel: channel
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let carrier as WireRetryableError {
                throw carrier.classification.toFoundationModelsError()
            } catch {
                throw WireErrorDecoder.classify(transportError: error).toFoundationModelsError()
            }

            switch outcome {
            case .completed:
                return

            case .corruptedStreamingToolCall(let corrupted):
                if compatibilityPolicy == .adaptive,
                   built.features.streaming,
                   built.features.tools,
                   !committedOutput.isCommitted
                {
                    let changed = adaptiveState.update { state in
                        guard state.toolStreaming != .nonStreamingTools else { return false }
                        state.toolStreaming = .nonStreamingTools
                        return true
                    }
                    if changed {
                        compatibilityEventObserver?(.switchedToNonStreamingTools(reason: corrupted.reason))
                        continue
                    }
                }
                throw RemoteModelError.incompatibleEndpoint(statusCode: 200, message: corrupted.reason)

            case .httpFailure(let failure):
                guard !committedOutput.isCommitted else {
                    throw failure.classification.toFoundationModelsError()
                }
                let action = OpenAICompatibilityClassifier.evaluateHTTPFailure(
                    statusCode: failure.statusCode,
                    providerCode: failure.providerCode,
                    message: failure.message,
                    sent: built.features,
                    policy: compatibilityPolicy,
                    stateBox: adaptiveState
                )
                switch action {
                case .retryWithPortableSchema(let reason):
                    guard allowsPortableSchemaFallback, !usedPortableSchemaFallback else {
                        throw failure.classification.toFoundationModelsError()
                    }
                    usedPortableSchemaFallback = true
                    compatibilityEventObserver?(.downgradedStructuredOutputToPortableSchema(reason: reason))
                    continue

                case .retryWithAdaptiveMutation(let event):
                    compatibilityEventObserver?(event)
                    continue

                case .latchToolCallingUnsupported(let reason):
                    compatibilityEventObserver?(.latchedToolCallingUnsupported(reason: reason))
                    throw LanguageModelError.unsupportedCapability(
                        .init(
                            capability: .toolCalling,
                            debugDescription: "Endpoint does not support native tool calling: \(reason)"
                        )
                    )

                case .none:
                    throw failure.classification.toFoundationModelsError()
                }

            case .terminalError(let error):
                throw error
            }
        }

        throw RemoteModelError.incompatibleEndpoint(
            statusCode: nil,
            message: "Exceeded maximum adaptive compatibility attempts (\(Self.maxAdaptiveAttempts)) without achieving a compatible request."
        )
    }

    private nonisolated(nonsending) func performSingleHTTPAttempt(
        httpRequest: HTTPRequest,
        hasImageAttachments: Bool,
        useStreaming: Bool,
        roundPrefix: String,
        origin: String,
        request: LanguageModelExecutorGenerationRequest,
        structuredTier: OpenAIStructuredOutputTier?,
        committedOutput: OpenAICommittedOutputFlag,
        channel: LanguageModelExecutorGenerationChannel
    ) async throws -> OpenAIAttemptOutcome {
        if let observer = outboundRequestObserver {
            observer(OutboundRequestSnapshot.sanitized(from: httpRequest, hasImageAttachments: hasImageAttachments))
        }

        if !useStreaming {
            let response: HTTPResponse
            do {
                response = try await transport.data(for: httpRequest)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let classification = WireErrorDecoder.classify(transportError: error)
                if case .cancelled = classification { throw CancellationError() }
                throw WireRetryableError(classification: classification)
            }
            try Task.checkCancellation()

            guard (200...299).contains(response.statusCode) else {
                return try classifyNon2xxOutcome(statusCode: response.statusCode, headers: response.headers, body: response.body)
            }

            return try await processNonStreamingJSON(
                body: response.body,
                roundPrefix: roundPrefix,
                origin: origin,
                request: request,
                structuredTier: structuredTier,
                committedOutput: committedOutput,
                channel: channel
            )
        }

        let streamResponse: HTTPStreamResponse
        do {
            streamResponse = try await transport.stream(for: httpRequest)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let classification = WireErrorDecoder.classify(transportError: error)
            if case .cancelled = classification { throw CancellationError() }
            throw WireRetryableError(classification: classification)
        }
        try Task.checkCancellation()

        guard (200...299).contains(streamResponse.statusCode) else {
            let errorBody = try await streamResponse.collectBoundedBody(maxBytes: 65_536)
            return try classifyNon2xxOutcome(
                statusCode: streamResponse.statusCode,
                headers: streamResponse.headers,
                body: errorBody
            )
        }

        let contentType = (streamResponse.headers["content-type"] ?? "").lowercased()
        if contentType.contains("application/json") && !contentType.contains("event-stream") {
            let body = try await streamResponse.collectBoundedBody(maxBytes: 16 * 1024 * 1024)
            return try await processNonStreamingJSON(
                body: body,
                roundPrefix: roundPrefix,
                origin: origin,
                request: request,
                structuredTier: structuredTier,
                committedOutput: committedOutput,
                channel: channel
            )
        }

        return try await consumeSSEStream(
            streamResponse: streamResponse,
            roundPrefix: roundPrefix,
            origin: origin,
            request: request,
            structuredTier: structuredTier,
            committedOutput: committedOutput,
            channel: channel
        )
    }

    private func classifyNon2xxOutcome(
        statusCode: Int,
        headers: HTTPHeaders,
        body: Data
    ) throws -> OpenAIAttemptOutcome {
        let classification = WireErrorDecoder.decode(
            statusCode: statusCode,
            headers: headers,
            body: body
        )
        let shouldRetry = WireErrorDecoder.parseShouldRetryHeader(headers)
        if shouldRetry == true || (shouldRetry == nil && classification.isRetryable) {
            throw WireRetryableError(classification: classification, shouldRetryHeader: shouldRetry)
        }
        let message: String
        let providerCode: String?
        switch classification {
        case .remote(let remoteError):
            providerCode = remoteError.providerCode
            message = remoteError.errorDescription ?? "HTTP \(statusCode)"
        case .rateLimited(_, _, let code, let msg):
            providerCode = code
            message = msg
        case .guardrailViolation(let code, let msg):
            providerCode = code
            message = msg
        case .timeout(let msg),
             .contextSizeExceeded(_, _, let msg),
             .refusal(_, let msg),
             .unsupportedCapability(_, let msg),
             .unsupportedGenerationGuide(_, let msg),
             .parsingFailed(_, let msg):
            providerCode = nil
            message = msg
        case .cancelled:
            throw CancellationError()
        }
        return .httpFailure(OpenAIWireHTTPFailure(
            statusCode: statusCode,
            providerCode: providerCode,
            message: message,
            classification: classification
        ))
    }
}
