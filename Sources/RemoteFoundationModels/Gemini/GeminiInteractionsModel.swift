public import Foundation
public import FoundationModels
public import RemoteFoundationModelsWire
import os
#if canImport(FoundationModels, _version: 2.1.14)
public import UniformTypeIdentifiers
#endif

/// Native Google Gemini Interactions API (`POST /{version}/interactions`) `LanguageModel` bridge.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
public struct GeminiInteractionsModel: LanguageModel, Sendable {
    public typealias Executor = GeminiInteractionsExecutor

    public static let defaultBaseURL = URL(string: "https://generativelanguage.googleapis.com")!

    public static let defaultCapabilities = LanguageModelCapabilities([
        .vision,
        .guidedGeneration,
        .reasoning,
        .toolCalling,
    ])

    public let modelID: String
    public let capabilities: LanguageModelCapabilities
    public let executorConfiguration: GeminiInteractionsExecutor.Configuration
    public let authentication: RemoteAuthentication
    public let transport: any HTTPTransport
    public let extraHeaders: [String: String]
    public let outboundRequestObserver: OutboundRequestObserver?
    public let tokenUsageObserver: TokenUsageObserver?

    public init(
        modelID: String,
        baseURL: URL = GeminiInteractionsModel.defaultBaseURL,
        authentication: RemoteAuthentication,
        options: GeminiInteractionsOptions = GeminiInteractionsOptions(),
        capabilities: LanguageModelCapabilities = GeminiInteractionsModel.defaultCapabilities,
        transport: any HTTPTransport = URLSessionHTTPTransport.shared,
        extraHeaders: [String: String] = [:],
        outboundRequestObserver: OutboundRequestObserver? = nil,
        tokenUsageObserver: TokenUsageObserver? = nil
    ) {
        self.modelID = modelID
        self.capabilities = capabilities
        self.executorConfiguration = GeminiInteractionsExecutor.Configuration(
            baseURL: baseURL,
            options: options
        )
        self.authentication = authentication
        self.transport = transport
        self.extraHeaders = extraHeaders
        self.outboundRequestObserver = outboundRequestObserver
        self.tokenUsageObserver = tokenUsageObserver
    }

    /// Resolved `POST .../{version}/interactions` endpoint URL for this model.
    public var endpointURL: URL {
        GeminiInteractionsURLResolver.resolve(
            baseURL: executorConfiguration.baseURL,
            apiVersion: executorConfiguration.options.apiVersion.pathSegment
        )
    }

    #if canImport(FoundationModels, _version: 2.1.14)
    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    public nonisolated(nonsending) func supportsDataAttachmentType(_ type: UTType) async throws -> Bool {
        capabilities.contains(.vision) && type.conforms(to: .image)
    }
    #endif
}

/// Stateless `LanguageModelExecutor` for `GeminiInteractionsModel`.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
public struct GeminiInteractionsExecutor: LanguageModelExecutor, Sendable {
    public typealias Model = GeminiInteractionsModel

    /// Keyless, closure-free pure-value executor configuration.
    public struct Configuration: Sendable, Hashable, Codable {
        public var baseURL: URL
        public var options: GeminiInteractionsOptions

        public init(
            baseURL: URL = GeminiInteractionsModel.defaultBaseURL,
            options: GeminiInteractionsOptions = GeminiInteractionsOptions()
        ) {
            self.baseURL = baseURL
            self.options = options
        }
    }

    public let configuration: Configuration

    public init(configuration: Configuration) throws {
        self.configuration = configuration
    }

    public nonisolated(nonsending) func respond(
        to request: LanguageModelExecutorGenerationRequest,
        model: GeminiInteractionsModel,
        streamingInto channel: LanguageModelExecutorGenerationChannel
    ) async throws {
        try Task.checkCancellation()

        let options = configuration.options
        let endpointURL = GeminiInteractionsURLResolver.resolve(
            baseURL: configuration.baseURL,
            apiVersion: options.apiVersion.pathSegment
        )
        let expectedOrigin = CanonicalOrigin.make(
            endpointBaseURL: endpointURL,
            protocolID: "gemini-interactions",
            modelID: model.modelID
        )
        let authHeaders = try await model.authentication.resolvedHeaders(style: .googleAPIKey)
        let translator = GeminiStreamTranslator(
            canonicalOrigin: expectedOrigin,
            isStructuredOutput: request.schema != nil,
            channel: channel
        )
        let retryExecutor = RetryExecutor(policy: options.retryPolicy)

        var usePortableSchema = false
        var continuationToken: String? = nil
        var continuationsUsed = 0
        var finalStatus = "completed"

        while true {
            try Task.checkCancellation()

            let encoded = try GeminiTranscriptEncoder.encode(
                request: request,
                modelID: model.modelID,
                options: options,
                expectedOrigin: expectedOrigin,
                usePortableSchema: usePortableSchema,
                continuationToken: continuationToken
            )

            var headers = model.extraHeaders
            headers["Content-Type"] = "application/json"
            headers["Accept"] = "text/event-stream"
            for (name, value) in authHeaders.headers {
                headers[name] = value
            }

            let httpRequest = HTTPRequest(
                method: "POST",
                url: endpointURL,
                headers: headers,
                body: encoded.body.encodedData(),
                timeout: options.requestTimeout,
                sseIdleTimeout: options.sseIdleTimeout,
                sensitiveHeaderNames: authHeaders.sensitiveHeaderNames
            )

            let hopOutcome: GeminiStreamTranslator.HopOutcome
            do {
                let canFallbackToPortable = options.allowsPortableSchemaFallback
                    && request.schema != nil
                    && !usePortableSchema
                let hasImageAttachments = encoded.hasImageAttachments

                hopOutcome = try await retryExecutor.execute(
                    hasCommittedOutput: { translator.hasCommittedOutput },
                    operation: {
                        if let observer = model.outboundRequestObserver {
                            observer(
                                OutboundRequestSnapshot.sanitized(
                                    from: httpRequest,
                                    hasImageAttachments: hasImageAttachments
                                )
                            )
                        }

                        let streamResponse = try await model.transport.stream(for: httpRequest)
                        guard (200...299).contains(streamResponse.statusCode) else {
                            let errorBody = try await streamResponse.collectBoundedBody(maxBytes: 65_536)
                            let classification = WireErrorDecoder.decode(
                                statusCode: streamResponse.statusCode,
                                headers: streamResponse.headers,
                                body: errorBody
                            )
                            if canFallbackToPortable,
                               !translator.hasCommittedOutput,
                               Self.isPortableSchemaRejection(
                                   statusCode: streamResponse.statusCode,
                                   classification: classification,
                                   rawBody: errorBody
                               )
                            {
                                throw PortableSchemaFallbackSignal()
                            }
                            let shouldRetry = WireErrorDecoder.parseShouldRetryHeader(streamResponse.headers)
                            throw WireRetryableError(
                                classification: classification,
                                shouldRetryHeader: shouldRetry
                            )
                        }

                        let contentType = streamResponse.headers["content-type"]?.lowercased() ?? ""
                        if contentType.contains("application/json")
                            && !contentType.contains("text/event-stream")
                        {
                            let body = try await streamResponse.collectBoundedBody(maxBytes: 16 * 1024 * 1024)
                            return try await translator.processUnaryJSON(body)
                        }
                        return try await translator.processSSEStream(chunks: streamResponse.chunks)
                    }
                )
            } catch is PortableSchemaFallbackSignal {
                usePortableSchema = true
                continue
            } catch is CancellationError {
                throw CancellationError()
            } catch let retryable as WireRetryableError {
                throw retryable.classification.toFoundationModelsError()
            } catch let error as LanguageModelError {
                throw error
            } catch let error as GeneratedContent.ParsingError {
                throw error
            } catch let error as RemoteModelError {
                throw error
            } catch {
                throw WireErrorDecoder.classify(transportError: error).toFoundationModelsError()
            }

            switch hopOutcome {
            case .completed(let status):
                finalStatus = status
                break
            case .requiresContinuation(let token):
                if continuationsUsed < options.maxContinuations,
                   let token,
                   !token.isEmpty
                {
                    continuationsUsed += 1
                    continuationToken = token
                    continue
                }

                if request.schema != nil {
                    if let observedUsage = translator.observedTokenUsage {
                        model.tokenUsageObserver?(observedUsage)
                    }
                    throw GeneratedContent.ParsingError(
                        rawContent: translator.finalStructuredText ?? "",
                        debugDescription: "Gemini interaction required continuation beyond maxContinuations (\(options.maxContinuations))."
                    )
                }

                Self.logger.warning(
                    "Gemini interaction returned requires_continuation after reaching maxContinuations=\(options.maxContinuations); completing free-text stream with accumulated output."
                )
                finalStatus = "incomplete"
                break
            }
            break
        }

        await translator.emitAccumulatedUsage(finalStatus: finalStatus)
        if let observedUsage = translator.observedTokenUsage {
            model.tokenUsageObserver?(observedUsage)
        }

        if let schema = request.schema,
           finalStatus != "requires_action",
           !translator.didEmitToolCalls
        {
            let finalText = translator.finalStructuredText ?? ""
            try GenerationSchemaBridge.validate(jsonString: finalText, against: schema)
        }
    }

    private struct PortableSchemaFallbackSignal: Error, Sendable {}

    private static let logger = Logger(
        subsystem: "RemoteFoundationModels",
        category: "GeminiInteractions"
    )

    private static func isPortableSchemaRejection(
        statusCode: Int,
        classification: WireErrorClassification,
        rawBody: Data
    ) -> Bool {
        guard statusCode == 400 else { return false }
        let message: String
        let providerCode: String?
        switch classification {
        case .remote(let remoteError):
            message = remoteError.errorDescription ?? String(decoding: rawBody, as: UTF8.self)
            providerCode = remoteError.providerCode
        default:
            message = String(decoding: rawBody, as: UTF8.self)
            providerCode = nil
        }
        return SchemaNormalizer.isSchemaConstraintRejectionError(
            statusCode: statusCode,
            message: message,
            providerCode: providerCode
        )
    }
}
