public import Foundation
public import FoundationModels
import os
#if canImport(FoundationModels, _version: 2.1.14)
  public import UniformTypeIdentifiers
#endif

/// Native Google Gemini Interactions API (`POST /{version}/interactions`) `LanguageModel` bridge.
public struct GeminiInteractionsModel: LanguageModel, Sendable {
  /// Default Google Gemini API base URL (`https://generativelanguage.googleapis.com`).
  public static let defaultBaseURL: URL = {
    guard let url = URL(string: "https://generativelanguage.googleapis.com") else {
      preconditionFailure("Invalid default Gemini base URL literal.")
    }
    return url
  }()

  /// Default capability set advertised by `GeminiInteractionsModel`.
  public static let defaultCapabilities = LanguageModelCapabilities([
    .vision,
    .guidedGeneration,
    .reasoning,
    .toolCalling,
  ])

  /// Stateless `LanguageModelExecutor` for `GeminiInteractionsModel`.
  public struct Executor: LanguageModelExecutor, Sendable {
    /// Opaque, keyless `Sendable & Hashable` executor configuration obtained from
    /// ``GeminiInteractionsModel/executorConfiguration``.
    public struct Configuration: Sendable, Hashable {
      let baseURL: URL
      let modelID: String
      let options: GeminiInteractionsOptions
    }

    /// Concrete `LanguageModel` type served by this executor.
    public typealias Model = GeminiInteractionsModel

    let configuration: Configuration

    /// Creates and validates an executor from a model's opaque configuration.
    ///
    /// - Throws: ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` if
    ///   the originating model's ``GeminiInteractionsModel/baseURL`` is not an `http`/`https` URL
    ///   with a non-empty host or if ``GeminiInteractionsModel/modelID`` is empty or whitespace-only.
    public init(configuration: Configuration) throws {
      try EndpointURLResolver.validate(baseURL: configuration.baseURL, modelID: configuration.modelID)
      self.configuration = configuration
    }

    /// Streams a generation request to the Gemini Interactions endpoint and emits results into `channel`.
    public nonisolated(nonsending) func respond(
      to request: LanguageModelExecutorGenerationRequest,
      model: GeminiInteractionsModel,
      streamingInto channel: LanguageModelExecutorGenerationChannel,
    ) async throws {
      try Task.checkCancellation()

      let options = configuration.options
      let resolvedEndpoint = try EndpointURLResolver.resolveInference(
        baseURL: configuration.baseURL,
        target: .geminiInteractions(apiVersion: options.apiVersion),
        modelID: configuration.modelID,
      )
      let bridged = try BridgedGenerationRequest(
        request,
        imageEncoding: options.imageEncoding,
        pdfAttachments: options.pdfAttachments,
        capabilities: model.capabilities,
        replaysPriorTurnReasoning: options.replaysPriorTurnReasoning,
        defaultReasoningEffort: options.thinkingLevel?.wireValue,
      )
      let preparedSchemas = try PreparedTurnSchemas(
        schema: bridged.schema,
        tools: bridged.options.effectiveTools,
      )
      let authHeaders = try await model.authentication.resolvedHeaders(style: .googleAPIKey)
      let requestHeaders = try authHeaders.mergedRequestHeaders(
        defaults: [
          ("Accept", "text/event-stream")
        ],
        extraHeaders: options.extraHeaders,
        requiredHeaders: [
          ("Content-Type", "application/json")
        ],
      )
      let httpClient = RemoteHTTPClient(
        transport: model.transport,
        retryPolicy: options.retryPolicy,
        outboundRequestObserver: model.outboundRequestObserver,
      )
      let sink = GenerationChannelSink(channel: channel)
      let translator = GeminiStreamTranslator(
        canonicalOrigin: resolvedEndpoint.canonicalOrigin,
        schemas: preparedSchemas,
        sink: sink,
      )

      var continuationToken: String? = nil
      var continuationsUsed = 0
      var finalStatus = "completed"

      while true {
        try Task.checkCancellation()

        let body = GeminiTranscriptEncoder.encode(
          bridged: bridged,
          schemas: preparedSchemas,
          modelID: configuration.modelID,
          options: options,
          expectedOrigin: resolvedEndpoint.canonicalOrigin,
          continuationToken: continuationToken,
        )

        let httpRequest = HTTPRequest(
          method: "POST",
          url: resolvedEndpoint.url,
          headers: requestHeaders,
          body: body.encodedData(),
          timeout: options.requestTimeout,
          sensitiveHeaderNames: authHeaders.sensitiveHeaderNames,
        )

        let hopOutcome: GeminiStreamTranslator.HopOutcome
        do {
          hopOutcome = try await httpClient.stream(
            httpRequest,
            mode: .sseWithJSONFallback,
            sseIdleTimeout: options.sseIdleTimeout,
            hasImageAttachments: bridged.hasImageAttachments,
            hasPDFAttachments: bridged.hasPDFAttachments,
            initiallyCommitted: translator.hasCommittedOutput,
          ) { delivery, attempt in
            try await translator.process(delivery, attempt: attempt)
          }
        } catch let failure as RemoteHTTPFailure {
          throw failure.toFoundationModelsError()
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

          if preparedSchemas.output != nil {
            translator.notifyUsageObserver(model.tokenUsageObserver)
            throw GeneratedContent.ParsingError(
              rawContent: translator.finalStructuredText ?? "",
              debugDescription:
                "Gemini interaction required continuation beyond maxContinuations (\(options.maxContinuations)).",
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
      translator.notifyUsageObserver(model.tokenUsageObserver)

      if finalStatus == "incomplete", preparedSchemas.output != nil {
        throw GeneratedContent.ParsingError(
          rawContent: translator.finalStructuredText ?? "",
          debugDescription:
            "Gemini interaction terminated with status 'incomplete' before completing structured output.",
        )
      }

      if let outputSchema = preparedSchemas.output,
        finalStatus != "requires_action",
        !translator.didEmitToolCalls
      {
        let finalText = translator.finalStructuredText ?? ""
        _ = try outputSchema.validateOutput(finalText, for: options.schemaEncoding.preparedEncoding)
      }
    }

    private static let logger = Logger(
      subsystem: "RemoteFoundationModels",
      category: "GeminiInteractions",
    )
  }

  /// Pure-value executor configuration required by `LanguageModel`.
  public let executorConfiguration: Executor.Configuration
  /// Capabilities exposed to `FoundationModels` for this model instance.
  public let capabilities: LanguageModelCapabilities
  /// Authentication strategy used to authorize outbound Gemini requests.
  public let authentication: RemoteAuthentication
  /// HTTP transport used to execute streaming requests.
  public let transport: any HTTPTransport
  /// Optional sanitized observer invoked immediately before dispatching each request.
  public let outboundRequestObserver: OutboundRequestObserver?
  /// Optional observer invoked whenever an inference attempt reports token usage.
  public let tokenUsageObserver: TokenUsageObserver?

  /// Base URL configured for this model instance.
  public var baseURL: URL { executorConfiguration.baseURL }
  /// Target Gemini model identifier configured for this model instance.
  public var modelID: String { executorConfiguration.modelID }
  /// Pure-value Gemini Interactions protocol options configured for this model instance.
  public var options: GeminiInteractionsOptions { executorConfiguration.options }

  /// Resolved `POST .../{version}/interactions` endpoint URL for this model.
  ///
  /// Returns ``baseURL`` unchanged if the base URL is invalid; invalid base URLs throw
  /// ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` when initializing
  /// ``Executor`` or executing a turn.
  public var endpointURL: URL {
    EndpointURLResolver.resolve(
      baseURL: baseURL,
      target: .geminiInteractions(apiVersion: options.apiVersion),
    )
  }

  /// Creates a native Google Gemini Interactions `LanguageModel`.
  public init(
    baseURL: URL,
    modelID: String,
    authentication: RemoteAuthentication,
    options: GeminiInteractionsOptions = .default,
    capabilities: LanguageModelCapabilities = Self.defaultCapabilities,
    transport: any HTTPTransport = URLSessionHTTPTransport.shared,
    outboundRequestObserver: OutboundRequestObserver? = nil,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) {
    self.executorConfiguration = Executor.Configuration(
      baseURL: baseURL,
      modelID: modelID,
      options: options,
    )
    self.capabilities = capabilities
    self.authentication = authentication
    self.transport = transport
    self.outboundRequestObserver = outboundRequestObserver
    self.tokenUsageObserver = tokenUsageObserver
  }

  #if canImport(FoundationModels, _version: 2.1.14)
    /// Reports whether this model accepts data attachments conforming to `type`.
    ///
    /// Returns `true` for image types (`UTType.image`) when ``capabilities`` contains `.vision`,
    /// and for PDF types (`UTType.pdf`) when ``capabilities`` contains `.vision` and
    /// ``GeminiInteractionsOptions/pdfAttachments`` has ``PDFAttachmentOptions/maxTotalBytes``
    /// of at least `5` bytes (the mandatory `%PDF-` header length).
    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    public nonisolated(nonsending) func supportsDataAttachmentType(_ type: UTType) async throws -> Bool {
      BridgedGenerationRequest.supportsDataAttachmentType(
        type,
        capabilities: capabilities,
        pdfAttachments: options.pdfAttachments,
      )
    }
  #endif
}
