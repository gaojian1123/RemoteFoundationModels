public import Foundation
public import FoundationModels
import os
#if canImport(FoundationModels, _version: 2.1.14)
  public import UniformTypeIdentifiers
#endif

/// Native Google Gemini Interactions API (`POST /{version}/interactions`) `LanguageModel` bridge.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
public struct GeminiInteractionsModel: LanguageModel, Sendable {
  /// Executor type responsible for streaming Gemini Interactions requests.
  public typealias Executor = GeminiInteractionsExecutor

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

  /// Target Gemini model identifier (for example `"gemini-3-flash"`).
  public let modelID: String
  /// Capabilities exposed to `FoundationModels` for this model instance.
  public let capabilities: LanguageModelCapabilities
  /// Pure-value executor configuration shared across requests.
  public let executorConfiguration: GeminiInteractionsExecutor.Configuration
  /// Authentication strategy used to authorize outbound Gemini requests.
  public let authentication: RemoteAuthentication
  /// HTTP transport used to execute streaming requests.
  public let transport: any HTTPTransport
  /// Additional HTTP headers sent with each outbound request (default: `[:]`).
  ///
  /// Supply custom authentication credentials via ``RemoteAuthentication`` rather than
  /// `extraHeaders` so ``OutboundRequestObserver`` strips them and ``URLSessionHTTPTransport``
  /// enforces redirect credential protection.
  public let extraHeaders: [String: String]
  /// Optional sanitized observer invoked immediately before dispatching each request.
  public let outboundRequestObserver: OutboundRequestObserver?
  /// Optional observer invoked whenever an inference attempt reports token usage.
  public let tokenUsageObserver: TokenUsageObserver?

  /// Creates a native Google Gemini Interactions `LanguageModel`.
  public init(
    modelID: String,
    baseURL: URL = GeminiInteractionsModel.defaultBaseURL,
    authentication: RemoteAuthentication,
    options: GeminiInteractionsOptions = GeminiInteractionsOptions(),
    capabilities: LanguageModelCapabilities = GeminiInteractionsModel.defaultCapabilities,
    transport: any HTTPTransport = URLSessionHTTPTransport.shared,
    extraHeaders: [String: String] = [:],
    outboundRequestObserver: OutboundRequestObserver? = nil,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) {
    self.modelID = modelID
    self.capabilities = capabilities
    self.executorConfiguration = GeminiInteractionsExecutor.Configuration(
      baseURL: baseURL,
      options: options,
    )
    self.authentication = authentication
    self.transport = transport
    self.extraHeaders = extraHeaders
    self.outboundRequestObserver = outboundRequestObserver
    self.tokenUsageObserver = tokenUsageObserver
  }

  /// Resolved `POST .../{version}/interactions` endpoint URL for this model.
  ///
  /// Returns ``GeminiInteractionsExecutor/Configuration/baseURL`` unchanged if the base URL is
  /// invalid; invalid base URLs throw
  /// ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` when initializing
  /// ``GeminiInteractionsExecutor`` or executing a turn.
  public var endpointURL: URL {
    EndpointURLResolver.resolve(
      baseURL: executorConfiguration.baseURL,
      target: .geminiInteractions(apiVersion: executorConfiguration.options.apiVersion.pathSegment),
    )
  }

  #if canImport(FoundationModels, _version: 2.1.14)
    /// Reports whether this model accepts data attachments conforming to `type`.
    ///
    /// Returns `true` for image types (`UTType.image`) when ``capabilities`` contains `.vision`,
    /// and for PDF types (`UTType.pdf`) when ``capabilities`` contains `.vision` and
    /// ``GeminiInteractionsOptions/pdfAttachments`` has a positive
    /// ``PDFAttachmentOptions/maxTotalBytes``.
    @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
    public nonisolated(nonsending) func supportsDataAttachmentType(_ type: UTType) async throws -> Bool {
      BridgedGenerationRequest.supportsDataAttachmentType(
        type,
        capabilities: capabilities,
        pdfAttachments: executorConfiguration.options.pdfAttachments,
      )
    }
  #endif
}

/// Stateless `LanguageModelExecutor` for `GeminiInteractionsModel`.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
public struct GeminiInteractionsExecutor: LanguageModelExecutor, Sendable {
  /// Concrete `LanguageModel` type served by this executor.
  public typealias Model = GeminiInteractionsModel

  /// Keyless, closure-free pure-value executor configuration.
  public struct Configuration: Sendable, Hashable, Codable {
    /// Base URL for the Gemini API endpoint.
    public var baseURL: URL
    /// Pure-value Gemini Interactions protocol options.
    public var options: GeminiInteractionsOptions

    /// Creates a keyless executor configuration for `GeminiInteractionsExecutor`.
    public init(
      baseURL: URL = GeminiInteractionsModel.defaultBaseURL,
      options: GeminiInteractionsOptions = GeminiInteractionsOptions(),
    ) {
      self.baseURL = baseURL
      self.options = options
    }
  }

  /// Pure-value configuration used by this executor instance.
  public let configuration: Configuration

  /// Creates an executor from a validated pure-value configuration.
  ///
  /// - Throws: ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` if
  ///   ``Configuration/baseURL`` is not an `http`/`https` URL with a non-empty host.
  public init(configuration: Configuration) throws {
    try EndpointURLResolver.validateBaseURL(configuration.baseURL)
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
      target: .geminiInteractions(apiVersion: options.apiVersion.pathSegment),
      modelID: model.modelID,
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
      extraHeaders: model.extraHeaders,
      requiredHeaders: [
        ("Content-Type", "application/json"),
        ("Accept", "text/event-stream"),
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
        modelID: model.modelID,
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
