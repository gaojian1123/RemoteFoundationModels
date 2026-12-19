public import Foundation
public import FoundationModels
public import UniformTypeIdentifiers
import os

/// Native Google Gemini Interactions API (`POST /{version}/interactions`) `LanguageModel` bridge.
public struct GeminiInteractionsModel: LanguageModel, Sendable {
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
      let baseURL: URL?
      let id: String
      let options: Options
    }

    /// Concrete `LanguageModel` type served by this executor.
    public typealias Model = GeminiInteractionsModel

    let configuration: Configuration

    /// Creates and validates an executor from a model's opaque configuration.
    ///
    /// - Throws: ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` if
    ///   the endpoint's ``RemoteEndpoint/baseURL`` is not an `http`/`https` URL with a non-empty
    ///   host or if ``GeminiInteractionsModel/id`` is empty or whitespace-only.
    public init(configuration: Configuration) throws {
      try EndpointURLResolver.validate(baseURL: configuration.baseURL, modelID: configuration.id)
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
        endpoint: model.endpoint,
        target: .geminiInteractions(apiVersion: options.apiVersion),
        modelID: configuration.id,
      )
      let bridged = try BridgedGenerationRequest(
        request,
        imageEncoding: options.imageEncoding,
        pdfAttachments: options.pdfAttachments,
        capabilities: model.capabilities,
        replaysPriorTurnReasoning: options.replaysPriorTurnReasoning,
      )
      let preparedSchemas = try PreparedTurnSchemas(
        schema: bridged.schema,
        tools: bridged.options.effectiveTools,
      )
      let authHeaders = try await model.endpoint.authentication.resolvedHeaders(style: .googleAPIKey)
      let requestHeaders = try authHeaders.mergedRequestHeaders(
        defaults: [
          ("Accept", "text/event-stream")
        ],
        extraHeaders: model.endpoint.extraHeaders,
        requiredHeaders: [
          ("Content-Type", "application/json")
        ],
      )
      let httpClient = RemoteHTTPClient(
        transport: model.endpoint.transport,
        retryPolicy: options.retryPolicy,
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

      do {
        // Report completed hops before tool delivery, including when a later hop fails.
        defer { translator.notifyUsageObserver(model.tokenUsageObserver) }
        while true {
          try Task.checkCancellation()

          let body = GeminiTranscriptEncoder.encode(
            bridged: bridged,
            schemas: preparedSchemas,
            modelID: configuration.id,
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

          let hopOutcome = try await httpClient.stream(
            httpRequest,
            mode: .sseWithJSONFallback,
            sseIdleTimeout: options.sseIdleTimeout,
            initiallyCommitted: translator.hasCommittedOutput,
          ) { delivery, attempt in
            try await translator.process(delivery, attempt: attempt)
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
      } catch let failure as RemoteHTTPFailure {
        throw failure.toFoundationModelsError()
      }

      try sink.checkCancellation()
      if finalStatus == "incomplete", preparedSchemas.output != nil {
        throw GeneratedContent.ParsingError(
          rawContent: translator.finalStructuredText ?? "",
          debugDescription:
            "Gemini interaction terminated with status 'incomplete' before completing structured output.",
        )
      }

      try await translator.finish(finalStatus: finalStatus)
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

  /// Model identifier at the remote endpoint.
  public let id: String
  /// Remote endpoint used for inference.
  public let endpoint: RemoteEndpoint
  /// Gemini Interactions protocol options.
  public let options: Options
  /// Capabilities exposed to `FoundationModels` for this model instance.
  public let capabilities: LanguageModelCapabilities
  private let tokenUsageObserver: TokenUsageObserver?

  /// Pure-value executor configuration required by `LanguageModel`.
  public var executorConfiguration: Executor.Configuration {
    Executor.Configuration(baseURL: endpoint.executorBaseURL, id: id, options: options)
  }

  /// Resolved `POST .../{version}/interactions` endpoint URL for this model.
  ///
  /// Returns ``RemoteEndpoint/baseURL`` unchanged if the base URL is invalid; invalid base URLs throw
  /// ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` when initializing
  /// ``Executor`` or executing a turn.
  public var endpointURL: URL {
    EndpointURLResolver.resolve(
      baseURL: endpoint.baseURL,
      target: .geminiInteractions(apiVersion: options.apiVersion),
    )
  }

  /// Creates a native Google Gemini Interactions `LanguageModel`.
  public init(
    id: String,
    endpoint: RemoteEndpoint,
    options: Options = .default,
    capabilities: LanguageModelCapabilities = Self.defaultCapabilities,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) {
    self.id = id
    self.endpoint = endpoint
    self.options = options
    self.capabilities = capabilities
    self.tokenUsageObserver = tokenUsageObserver
  }

  /// Reports whether this model accepts data attachments conforming to `type`.
  ///
  /// Returns `true` for image types (`UTType.image`) when ``capabilities`` contains `.vision`,
  /// and for PDF types (`UTType.pdf`) when ``capabilities`` contains `.vision` and
  /// ``Options/pdfAttachments`` has ``PDFAttachmentOptions/maxTotalBytes``
  /// of at least `5` bytes (the mandatory `%PDF-` header length).
  @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
  public nonisolated(nonsending) func supportsDataAttachmentType(_ type: UTType) async throws -> Bool {
    BridgedGenerationRequest.supportsDataAttachmentType(
      type,
      capabilities: capabilities,
      pdfAttachments: options.pdfAttachments,
    )
  }
}
