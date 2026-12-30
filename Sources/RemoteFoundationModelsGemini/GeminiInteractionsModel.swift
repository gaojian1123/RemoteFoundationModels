public import Foundation
public import FoundationModels
public import RemoteFoundationModelsCore
public import UniformTypeIdentifiers
import os

/// Native Google Gemini Interactions API (`POST /{version}/interactions`) `LanguageModel` bridge.
///
/// Output and tool schemas preserve optional properties, numeric bounds, and array counts.
/// Guides such as regular expressions become description hints and are enforced locally.
public struct GeminiInteractionsModel: LanguageModel, Sendable {
  /// Stateless `LanguageModelExecutor` for `GeminiInteractionsModel`.
  public struct Executor: LanguageModelExecutor, Sendable {
    /// Opaque, keyless `Sendable & Hashable` executor configuration obtained from
    /// ``GeminiInteractionsModel/executorConfiguration``.
    public struct Configuration: Sendable, Hashable {
      let executorURL: URL
      let apiVersion: GeminiAPIVersion
      let id: String
      let support: ModelSupport
      let hostedTools: [HostedTool]
      let options: Options
    }

    /// Concrete `LanguageModel` type served by this executor.
    public typealias Model = GeminiInteractionsModel

    let configuration: Configuration

    /// Creates and validates an executor from a model's opaque configuration.
    ///
    /// - Throws: `RemoteModelError.invalidConfiguration(message:)` if the model ID or API version
    ///   is blank, `options.functionCallArguments == .streaming` is requested on a non-`v1beta`
    ///   endpoint, `options.imageResolution` or `options.responseFormats` carries a blank wire
    ///   value, or `hostedTools` contains duplicate kinds or invalid tool parameters.
    public init(configuration: Configuration) throws {
      try EndpointURLResolver.validate(modelID: configuration.id)
      let trimmedVersion = configuration.apiVersion.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmedVersion.isEmpty else {
        throw RemoteModelError.invalidConfiguration(message: "Gemini API version must not be empty.")
      }
      if configuration.options.functionCallArguments == .streaming,
        trimmedVersion != GeminiAPIVersion.v1beta.rawValue
      {
        throw RemoteModelError.invalidConfiguration(
          message: "Gemini function argument streaming requires a v1beta Gemini endpoint."
        )
      }
      if let resolution = configuration.options.imageResolution,
        resolution.rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        throw RemoteModelError.invalidConfiguration(
          message: "GeminiInteractionsModel.Options.imageResolution must not be empty."
        )
      }
      for format in configuration.options.responseFormats {
        try format.validateImageSize()
      }
      var seenHostedKinds: Set<HostedToolKind> = []
      for tool in configuration.hostedTools {
        guard seenHostedKinds.insert(tool.kind).inserted else {
          throw RemoteModelError.invalidConfiguration(
            message: "Duplicate hosted tool kind '\(tool.kind.rawValue)' in Gemini Interactions hostedTools."
          )
        }
        try tool.validate()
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
        throw RemoteModelError.invalidRequest(
          message: "Gemini Interactions doesn't support explicit temperature or samplingMode. Omit both options."
        )
      }
      let bridged = try BridgedGenerationRequest(
        request,
        imageEncoding: options.imageEncoding,
        supportsToolMedia: true,
        support: configuration.support,
        reasoningScope: .allTurns,
        audioPolicy: .geminiInteractions,
      )
      let preparedSchemas = try PreparedTurnSchemas(
        schema: bridged.schema,
        tools: bridged.options.effectiveTools,
        outputEncoding: .gemini,
        toolEncoding: .gemini,
        wrapsNonObjectRoots: false,
      )
      let encoded = try GeminiTranscriptEncoder.encode(
        bridged: bridged,
        schemas: preparedSchemas,
        configuration: configuration,
        expectedOrigin: resolvedEndpoint.canonicalOrigin,
      )
      var body = encoded.body
      let validationSchemas = preparedSchemas.restrictingValidation(to: encoded.allowedFunctionNames)
      let headers = try await model.endpoint.prepareHeaders(for: .inference)
      let httpClient = RemoteHTTPClient(
        transport: model.endpoint.transport,
        retryPolicy: options.execution.retryPolicy,
      )
      let sink = GenerationChannelSink(channel: channel)
      let translator = GeminiStreamTranslator(
        canonicalOrigin: resolvedEndpoint.canonicalOrigin,
        schemas: validationSchemas,
        sink: sink,
      )
      var continuationsUsed = 0
      var finalStatus = "completed"

      do {
        // Report completed hops before tool delivery, including when a later hop fails.
        defer { translator.notifyUsageObserver(model.tokenUsageObserver) }
        while true {
          try Task.checkCancellation()

          let httpRequest = headers.makeRequest(
            method: "POST", url: resolvedEndpoint.url, body: body.encodedData(),
            timeout: options.execution.requestTimeout,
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
              body["continuation_token"] = .string(token)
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
        try outputSchema.validateOutput(finalText)
      }
    }

    private static let logger = Logger(
      subsystem: "RemoteFoundationModels",
      category: "GeminiInteractions",
    )
  }

  /// Model identifier at the remote endpoint.
  public let id: String
  let endpoint: GeminiEndpoint
  /// Features and file inputs, defaulting to `ModelSupport.geminiInteractions`.
  public let support: ModelSupport
  /// Server-executed hosted tools authorized for this model.
  public let hostedTools: [HostedTool]
  /// Gemini Interactions protocol options.
  public let options: Options
  /// Capabilities declared to `FoundationModels` by `ModelSupport`.
  public let capabilities: LanguageModelCapabilities
  private let tokenUsageObserver: TokenUsageObserver?

  /// Pure-value executor configuration required by `LanguageModel`.
  public var executorConfiguration: Executor.Configuration {
    Executor.Configuration(
      executorURL: endpoint.geminiRoutes.interactions.executorURL, apiVersion: endpoint.apiVersion, id: id,
      support: support, hostedTools: hostedTools, options: options,
    )
  }

  /// The caller-provided, opaque service root or proxy prefix configured on the originating endpoint.
  public var baseURL: URL {
    endpoint.baseURL
  }

  /// The Gemini API version shared by discovery and inference on the originating endpoint.
  public var apiVersion: GeminiAPIVersion {
    endpoint.apiVersion
  }

  /// The supplied prefix with the endpoint's API version and `interactions` appended.
  public var endpointURL: URL {
    endpoint.geminiRoutes.interactions.url
  }

  init(
    id: String,
    endpoint: GeminiEndpoint,
    support: ModelSupport = .geminiInteractions,
    hostedTools: [HostedTool] = [],
    options: Options = .default,
    tokenUsageObserver: TokenUsageObserver? = nil,
  ) {
    self.id = id
    self.endpoint = endpoint
    self.support = support
    self.hostedTools = hostedTools
    self.options = options
    self.capabilities = support.declaredCapabilities
    self.tokenUsageObserver = tokenUsageObserver
  }

  /// Reports whether this type can be encoded in a Gemini Interactions prompt or tool result.
  ///
  /// Images require `.vision`. Declare UTF-8 text files, documents, and audio in `ModelSupport.fileInputs`.
  /// This doesn't check server support.
  @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
  public nonisolated(nonsending) func supportsDataAttachmentType(_ type: UTType) async throws -> Bool {
    BridgedGenerationRequest.supportsDataAttachmentType(
      type, support: support, audioPolicy: .geminiInteractions,
    )
  }

  /// Reports whether this model accepts emitting a `Transcript.DataEntry` of `type`.
  @available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *)
  public nonisolated(nonsending) func supportsDataEntryType(_ type: UTType) async throws -> Bool {
    support.supportsDataEntryType(type)
  }
}

extension RemoteEndpoint where API == GeminiAPI {
  /// Creates a native Google Gemini Interactions `LanguageModel` targeting this endpoint.
  ///
  /// The `configure` closure receives a `RemoteModelConfiguration` seeded with
  /// ``GeminiInteractionsModel/Options/default`` and forwards ``GeminiInteractionsModel/Options``
  /// properties via `@dynamicMemberLookup`.
  public func interactionsModel(
    id: String,
    support: ModelSupport = .geminiInteractions,
    hostedTools: [GeminiInteractionsModel.HostedTool] = [],
    configure: (inout RemoteModelConfiguration<GeminiInteractionsModel.Options>) -> Void = { _ in },
  ) -> GeminiInteractionsModel {
    var configuration = RemoteModelConfiguration(options: GeminiInteractionsModel.Options.default)
    configure(&configuration)
    return GeminiInteractionsModel(
      id: id,
      endpoint: self,
      support: support,
      hostedTools: hostedTools,
      options: configuration.options,
      tokenUsageObserver: configuration.tokenUsageObserver,
    )
  }
}
