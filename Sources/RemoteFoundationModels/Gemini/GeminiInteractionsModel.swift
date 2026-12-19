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
      let executorURL: URL
      let apiVersion: GeminiAPIVersion
      let id: String
      let options: Options
    }

    /// Concrete `LanguageModel` type served by this executor.
    public typealias Model = GeminiInteractionsModel

    let configuration: Configuration

    /// Creates and validates an executor from a model's opaque configuration.
    ///
    /// - Throws: ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` if
    ///   the model ID is blank or the endpoint doesn't support the requested preview mode.
    public init(configuration: Configuration) throws {
      try EndpointURLResolver.validate(modelID: configuration.id)
      if configuration.options.functionCallArguments == .streamingPreview, configuration.apiVersion != .v1beta {
        throw RemoteModelError.incompatibleEndpoint(
          message: "The function argument streaming preview requires a v1beta Gemini endpoint."
        )
      }
      self.configuration = configuration
    }

    /// Streams a generation request to the Gemini Interactions endpoint and emits results into `channel`.
    ///
    /// Explicit `temperature` and `samplingMode` are unsupported and rejected before authentication.
    public nonisolated(nonsending) func respond(
      to request: LanguageModelExecutorGenerationRequest,
      model: GeminiInteractionsModel,
      streamingInto channel: LanguageModelExecutorGenerationChannel,
    ) async throws {
      try Task.checkCancellation()

      let options = configuration.options
      let resolvedEndpoint = try EndpointURLResolver.resolveInference(
        executorURL: configuration.executorURL,
        runtimeURL: model.endpointURL,
        protocolID: "gemini-interactions",
        modelID: configuration.id,
      )
      if request.generationOptions.temperature != nil || request.generationOptions.samplingMode != nil {
        throw RemoteModelError.incompatibleEndpoint(
          message: "Gemini Interactions doesn't support explicit temperature or samplingMode. Omit both options."
        )
      }
      let bridged = try BridgedGenerationRequest(
        request,
        attachments: options.attachments,
        capabilities: model.capabilities,
        reasoningScope: .allTurns,
      )
      let preparedSchemas = try PreparedTurnSchemas(
        schema: bridged.schema,
        tools: bridged.options.effectiveTools,
      )
      let authHeaders = try await model.endpoint.resolvedAuthenticationHeaders()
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
        retryPolicy: options.execution.retryPolicy,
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
            timeout: options.execution.requestTimeout,
            sensitiveHeaderNames: authHeaders.sensitiveHeaderNames,
          )

          let hopOutcome = try await httpClient.stream(
            httpRequest,
            mode: .sseWithJSONFallback,
            sseIdleTimeout: options.execution.sseIdleTimeout,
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
  public let endpoint: GeminiEndpoint
  /// Gemini Interactions protocol options.
  public let options: Options
  /// Capabilities exposed to `FoundationModels` for this model instance.
  public let capabilities: LanguageModelCapabilities
  private let tokenUsageObserver: TokenUsageObserver?

  /// Pure-value executor configuration required by `LanguageModel`.
  public var executorConfiguration: Executor.Configuration {
    Executor.Configuration(
      executorURL: endpoint.api.interactions.executorURL, apiVersion: endpoint.apiVersion, id: id, options: options,
    )
  }

  /// The supplied prefix with the endpoint's API version and `interactions` appended.
  public var endpointURL: URL {
    endpoint.api.interactions.url
  }

  /// Creates a native Google Gemini Interactions `LanguageModel`.
  public init(
    id: String,
    endpoint: GeminiEndpoint,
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
  /// ``AttachmentPolicy/pdfAttachments`` has ``PDFAttachmentOptions/maxTotalBytes``
  /// of at least `5` bytes (the mandatory `%PDF-` header length).
  @available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *)
  public nonisolated(nonsending) func supportsDataAttachmentType(_ type: UTType) async throws -> Bool {
    BridgedGenerationRequest.supportsDataAttachmentType(
      type,
      capabilities: capabilities,
      pdfAttachments: options.attachments.pdfAttachments,
    )
  }
}
